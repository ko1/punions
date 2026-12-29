# frozen_string_literal: true

require 'puma/thread_pool'

module PuMaNy
  # A `Puma::ThreadPool`-compatible object that pools nothing.
  #
  # `Puma::Server` reaches its thread pool through only a handful of methods, so
  # replacing the pool is enough to turn Puma into a thread-per-connection
  # server: every client handed to `#<<` gets its own Ruby Thread, and the
  # multiplexing onto native threads is left to Ruby's M:N thread scheduler.
  #
  # What the real pool does that this one deliberately does not:
  #
  # * cap the number of in-flight requests (see +:pumany_max_concurrent+ for an
  #   opt-in limiter used to measure whether the cap is needed at all)
  # * grow, trim and reap a set of long-lived worker threads
  # * apply backpressure to the accept loop
  #
  # What it still has to do, because `Puma::Server` relies on it:
  #
  # * mark the region in which `ThreadPool::ForceShutdown` may be raised
  # * keep a registry of live connections so shutdown can reach them
  class NullPool
    # Handed to the server block in place of `ThreadPool::ProcessorThread`.
    # `Puma::Response#handle_request` exposes `#mark_as_io_thread!` to the app as
    # `env["puma.mark_as_io_bound"]`; here every connection already has its own
    # thread and no ceiling to escape, so the hint has nothing to do.
    class Processor
      def mark_as_io_thread!; nil; end
      def marked_as_io_thread?; false; end
    end

    # Raised into connection threads by #shutdown. Must be the very class
    # `Puma::Server#with_force_shutdown` and `Puma::Response#handle_request`
    # rescue, so alias rather than define.
    ForceShutdown = Puma::ThreadPool::ForceShutdown

    SHUTDOWN_GRACE_TIME = Puma::ThreadPool::SHUTDOWN_GRACE_TIME

    attr_accessor :min, :max

    def initialize(name, options = {}, server: nil, &block)
      @name    = name
      @server  = server
      @block   = block
      @options = options

      @mutex   = Mutex.new
      @threads = {}   # Thread => Puma::Client
      @idle    = {}   # Puma::Client => true, connections parked between requests

      @connections_total = 0
      @connections_max   = 0

      @shutdown       = false
      @shutdown_mutex = Mutex.new
      @force_shutdown = false
      @shutdown_grace_time =
        Float(options[:pool_shutdown_grace_time] || SHUTDOWN_GRACE_TIME)

      # Opt-in admission control. nil means "as many concurrent requests as
      # there are connections", which is the whole point of the experiment --
      # the knob exists to measure whether removing the ceiling actually costs
      # anything. Puma's config DSL has no place to put an unknown key, so an
      # env var stands in.
      @max_concurrent = options[:pumany_max_concurrent] ||
                        ENV['PUMANY_MAX_CONCURRENT']&.to_i
      if @max_concurrent
        @permits    = Integer(@max_concurrent)
        @permit_cv  = ConditionVariable.new
      end
      @running = 0    # requests currently inside the server block

      # Naming every connection thread costs an allocation per connection and
      # they would all share one name anyway; useful under a debugger, off by
      # default.
      @name_threads = options[:pumany_name_threads] || ENV['PUMANY_NAME_THREADS']

      # Only meaningful to `Server#update_thread_pool_min_max` and #stats.
      @min = Integer(options[:min_threads] || 0)
      @max = Integer(options[:max_threads] || 0)
    end

    # --- the parts Puma::Server actually calls -------------------------------

    # Give +client+ a thread of its own.
    def <<(client)
      @mutex.synchronize do
        raise "Unable to add work while shutting down" if @shutdown

        # Spawned under the mutex so the thread cannot unregister itself before
        # it has been registered; its ensure block needs the same mutex.
        thread = Thread.new { run_client(client) }
        @threads[thread] = client

        @connections_total += 1
        n = @threads.size
        @connections_max = n if n > @connections_max
      end
      self
    end

    # Wrap the caller in a region where #shutdown is allowed to raise
    # ForceShutdown. Same contract as ThreadPool#with_force_shutdown.
    def with_force_shutdown
      t = Thread.current
      @shutdown_mutex.synchronize do
        raise ForceShutdown if @force_shutdown
        t[:with_force_shutdown] = true
      end
      yield
    ensure
      t[:with_force_shutdown] = false
    end

    # Run +block+ as one in-flight request, honouring :pumany_max_concurrent.
    #
    # The permit covers `app.call` *and* the response write, i.e. exactly what
    # occupies a Puma pool thread. It must not cover the whole connection: a
    # keep-alive connection spends most of its life idle, and holding a permit
    # across that idle time would make the limit a connection limit and
    # deadlock every client past the Nth.
    def with_permit
      return yield unless @max_concurrent

      acquire_permit
      begin
        yield
      ensure
        release_permit
      end
    end

    # Run +block+ while +client+ is parked waiting for its next keep-alive
    # request. Returns false without yielding once shutdown has begun, so a
    # connection never enters an idle wait that #disconnect_idle_clients has
    # already walked past.
    def idle(client)
      @mutex.synchronize do
        return false if @shutdown
        @idle[client] = true
      end
      begin
        yield
      ensure
        @mutex.synchronize { @idle.delete client }
      end
    end

    # Called from the Reactor stub at the top of Puma's shutdown sequence, in
    # the same position where `Reactor#shutdown` wakes its registered clients.
    # Shutting down reads is what unblocks a thread sitting in `wait_readable`.
    def disconnect_idle_clients
      @mutex.synchronize do
        @shutdown = true
        @permit_cv&.broadcast
        @idle.each_key do |client|
          begin
            client.to_io.shutdown(Socket::SHUT_RD)
          rescue IOError, SystemCallError
          end
        end
      end
    end

    # Mirrors ThreadPool#shutdown: join, then raise ForceShutdown into threads
    # that opted in, then kill whatever is left.
    def shutdown(timeout)
      threads = @mutex.synchronize do
        @shutdown = true
        @permit_cv&.broadcast
        @threads.keys
      end

      if timeout == -1
        threads.each(&:join)
      else
        join = lambda do |inner_timeout|
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          threads.reject! do |t|
            remaining = inner_timeout -
              (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start)
            remaining > 0 && t.join(remaining)
          end
        end

        join.call(timeout)

        @shutdown_mutex.synchronize do
          @force_shutdown = true
          threads.each { |t| t.raise ForceShutdown if t[:with_force_shutdown] }
        end
        join.call(@shutdown_grace_time)

        threads.each(&:kill)
        join.call(1)
      end

      @mutex.synchronize { @threads.clear; @idle.clear }
    end

    # --- reporting -----------------------------------------------------------

    def spawned;  @mutex.synchronize { @threads.size } end
    def waiting;  @mutex.synchronize { @idle.size    } end
    def backlog;  0 end
    def backlog_max; 0 end
    def out_of_band_running; false end

    def busy_threads
      @mutex.synchronize { @threads.size - @idle.size }
    end

    # Unbounded unless :pumany_max_concurrent was set; -1 says so without
    # putting a Float::INFINITY into the JSON that the control app serves.
    def pool_capacity
      return -1 unless @max_concurrent
      @mutex.synchronize { [@max_concurrent - @running, 0].max }
    end

    def stats
      @mutex.synchronize do
        { backlog:        0,
          running:        @threads.size,
          pool_capacity:  @max_concurrent ? [@max_concurrent - @running, 0].max : -1,
          busy_threads:   @threads.size - @idle.size,
          io_threads:     0,
          backlog_max:    0,
          # PuMaNy additions -- the numbers the experiment is about.
          connections:       @threads.size,
          connections_idle:  @idle.size,
          connections_max:   @connections_max,
          connections_total: @connections_total,
          ruby_threads:      Thread.list.size,
          native_threads:    PuMaNy.native_thread_count }
      end
    end

    def reset_max
      @mutex.synchronize { @connections_max = @threads.size }
    end

    # --- no-ops kept so Puma::Server does not have to special-case us --------

    def auto_trim!(*); nil; end
    def auto_reap!(*); nil; end
    def spawn_thread_if_needed; nil; end
    def wait_while_out_of_band_running; nil; end
    def trim(*); nil; end
    def reap; nil; end

    # Only reached when queue_requests is off, which PuMaNy never does.
    def wait_until_not_full; nil; end

    def with_mutex(&block)
      @mutex.owned? ? yield : @mutex.synchronize(&block)
    end

    private

    def run_client(client)
      Thread.current.puma_server = @server
      Puma.set_thread_name "#{@name} conn" if @name_threads

      @block.call(Processor.new, client)
    rescue Exception => e
      # Same last line of defence as ThreadPool's processor loop.
      STDERR.puts "Error reached top of connection thread: #{e.message} (#{e.class})"
    ensure
      @mutex.synchronize { @threads.delete Thread.current }
    end

    def acquire_permit
      @mutex.synchronize do
        # Stop waiting once shutdown starts: the request is about to be torn
        # down anyway, and nothing would signal this thread again.
        @permit_cv.wait(@mutex) while @permits.zero? && !@shutdown
        @permits -= 1
        @running += 1
      end
    end

    def release_permit
      @mutex.synchronize do
        @permits += 1
        @running -= 1
        @permit_cv.signal
      end
    end
  end

  # Stands in for `Puma::Reactor` so `Puma::Server#handle_servers` and #stats
  # can keep calling it unconditionally. PuMaNy never registers anything here --
  # each connection waits on its own thread -- but the shutdown callback lands
  # in exactly the right place in Puma's sequence, so it is reused to release
  # the idle keep-alive connections.
  class ReactorStub
    attr_accessor :reactor_max
    attr_reader :reactor_size

    def initialize(pool)
      @pool = pool
      @reactor_max = 0
      @reactor_size = 0
    end

    def add(_client); false; end
    def run(background = true); nil; end
    def shutdown; @pool.disconnect_idle_clients; end
  end
end
