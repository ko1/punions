# frozen_string_literal: true

require 'socket'
require_relative 'connection'

# Ractor::TVar is the one piece of shared mutable state this server needs: a flag
# every connection reads to know the server is stopping. Ruby has no other way to
# share a value that changes, and the alternatives are worse -- a pipe answers the
# same question at 7.8 us against 0.6 us, on a path that runs once per request.
require 'ractor/tvar'

module Punicorn
  # Accepts connections and gives each one a Ractor.
  #
  # PuMaNy gives a connection a Thread; those threads share one GVL, so a single
  # process serves about one core's worth of Ruby whatever the concurrency. A
  # Ractor has its own GVL, so the same shape scales across cores -- measured at
  # 6.9x on eight of them. What it costs is isolation: nothing may be shared with
  # a connection except frozen objects, which is why the app has to be shareable
  # and why every connection rebuilds its own request-handling state.
  class Server
    DEFAULTS = {
      first_data_timeout: 30,
      persistent_timeout: 65,
      max_keep_alive: 999,
      enable_keep_alives: true,
      http_content_length_limit: nil,
      leak_stack_on_error: true,
      backlog: 1024,
      # How long shutdown waits for connections that are mid-request. Idle ones
      # leave as soon as they are told, so this is only ever spent on real work.
      shutdown_timeout: 15,
      # Ceiling on concurrent connections, or nil for none. The previous campaign
      # found that what separates a design that degrades from one that collapses
      # is having a ceiling at all -- an unbounded server past its limit loses
      # throughput and grows without bound, where a bounded one queues. Ractors
      # make this cheap rather than hard: only the main Ractor accepts, and it
      # already counts live connections for shutdown, so the cap needs no shared
      # state. Refusing to accept leaves the peer in the kernel's backlog, which
      # is the backpressure a full thread pool provides in Puma.
      max_connections: nil,
      # nil, or {path: String, ping: Numeric} to enable Action Cable support.
      cable: nil
    }.freeze

    SUPPORTED_HTTP_METHODS = %w[HEAD GET POST PUT DELETE OPTIONS PATCH TRACE QUERY].freeze

    attr_reader :options

    def initialize(app, options = {})
      @options = DEFAULTS.merge(options)
      @app = shareable_app(app)
      @listeners = []
      @running = false
      @connections = 0

      # Graceful shutdown needs two things a Ractor makes awkward: knowing when a
      # connection has finished, and telling one that is waiting to stop waiting.
      #
      # The first is Ractor#monitor, which posts :exited or :aborted to a port
      # when the Ractor ends. A reaper thread drains that port and keeps a count,
      # so shutdown can wait for in-flight requests without holding a reference
      # to every Ractor -- holding them would keep dead ones from being reclaimed.
      #
      # The second is shutdown(2) on the connection's own socket, which makes it
      # readable and wakes the wait at once. That needs the server to still hold a
      # valid descriptor for a connection it has handed away, so ownership is
      # inverted from the obvious arrangement: the server keeps every accepted
      # socket and closes it, and the connection Ractor borrows the descriptor and
      # never closes it. A connection announces its own exit on @exit_port with
      # the descriptor number, and until that arrives the server is the only
      # holder, so the number cannot be recycled underneath it.
      #
      # The alternative -- parking on the socket and a shutdown pipe together --
      # costs one native thread per idle connection, and polling the flag costs
      # 12% of a core at 1024 idle connections. See Connection#wait_for_next_request.
      @monitor_port = Ractor::Port.new
      @exit_port = Ractor::Port.new
      @sockets = {}
      @live = 0
      @live_lock = Mutex.new
      # Signalled by the reaper when the last connection finishes, so drain waits
      # on the event rather than asking for it 50 times a second.
      @drained = ConditionVariable.new
      # The shared @status Puma keeps as an ivar on its one Server object.
      @shutdown_flag = Ractor::TVar.new(false)
    end

    # Connections still running. Drops to zero when the last one finishes.
    def live_connections
      @live_lock.synchronize { @live }
    end

    def add_tcp_listener(host, port)
      s = TCPServer.new(host, port)
      s.listen(@options[:backlog])
      s.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
      @listeners << s
      s
    end

    def connected_port
      @listeners.first&.addr&.[](1)
    end

    def run
      raise 'no listeners' if @listeners.empty?

      @running = true
      @logger ||= Logger.start
      @reaper ||= start_reaper
      @closer ||= start_closer
      start_cable if @options[:cable]
      opts = ractor_options
      proto = proto_env
      app = @app

      max = @options[:max_connections]

      while @running
        # At capacity, stop selecting on the listeners entirely. Selecting and
        # then declining would spin, because a pending connection keeps the
        # listener readable.
        if max && live_connections >= max
          sleep 0.001
          next
        end

        ready = IO.select(@listeners, nil, nil, 0.5)
        next unless ready

        ready[0].each do |listener|
          begin
            sock = listener.accept_nonblock
          rescue IO::WaitReadable, Errno::EINTR
            next
          end

          spawn_connection(sock, app, proto, opts)
        end
      end
    ensure
      drain
    end

    def stop
      @running = false
    end

    # Stop accepting, tell parked connections to stop parking, and give the ones
    # still serving a request time to answer it. A connection only notices the
    # shutdown between requests, which is the point -- an in-flight response is
    # finished rather than cut off.
    def drain(timeout = @options[:shutdown_timeout])
      @listeners.each { |s| s.close rescue nil }
      @listeners.clear
      Ractor.atomically { @shutdown_flag.value = true }

      # Wake every parked connection at once. shutdown(2) leaves the descriptor
      # valid -- the connection sees EOF, finds the flag set, and closes.
      @live_lock.synchronize { @sockets.values }.each do |sock|
        sock.shutdown(Socket::SHUT_RD)
      rescue IOError, SystemCallError
        nil
      end

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      remaining = @live_lock.synchronize do
        while @live.positive?
          left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break if left <= 0

          @drained.wait(@live_lock, left)
        end
        @live
      end

      Punions::Cable::Broker.stop(@cable_broker) if @cable_broker
      @logger&.send(Logger::STOP) rescue nil
      @live_lock.synchronize do
        @sockets.each_value { |s| s.close rescue nil }
        @sockets.clear
      end
      [@monitor_port, @exit_port].each { |p| p.close rescue nil }
      remaining
    end

    private

    # Closes each connection's socket once its Ractor says it is finished with it.
    # The connection cannot close it itself: the server has to remain the only
    # holder of the descriptor until then, or the number could be recycled while
    # the server still believes it identifies that connection.
    def start_closer
      Thread.new do
        loop do
          fd = @exit_port.receive
          sock = @live_lock.synchronize { @sockets.delete(fd) }
          sock&.close rescue nil
        end
      rescue Ractor::ClosedError, ClosedQueueError, IOError
        nil
      end
    end

    # One thread, blocking on the monitor port for the life of the server. Ractor
    # termination is the only event it handles, so a blocking receive is right;
    # polling would mean asking every Ractor whether it had finished.
    def start_reaper
      Thread.new do
        loop do
          @monitor_port.receive # :exited or :aborted; both mean "done"
          @live_lock.synchronize do
            @live -= 1
            @drained.broadcast if @live.zero?
          end
        end
      rescue Ractor::ClosedError, ClosedQueueError, IOError
        nil
      end
    end

    # Hand the connection over as a bare file descriptor: IO objects are not
    # shareable, but an Integer is. The socket object stays here, because the
    # server needs a valid descriptor to wake the connection with, and because
    # something has to close it -- see the note in #initialize.
    def spawn_connection(sock, app, proto, opts)
      fd = sock.fileno
      @connections += 1

      # Registered and counted before the Ractor starts, so a connection that
      # finishes immediately cannot be reaped before it has been recorded.
      @live_lock.synchronize do
        @live += 1
        @sockets[fd] = sock
      end
      r = Ractor.new(fd, app, proto, opts, @logger, @shutdown_flag, @exit_port,
                     name: "conn-#{@connections}") do |fd, app, proto, opts, logger, flag, port|
        Punicorn::Connection.new(fd, app, proto, opts, logger, flag, port).run
      end
      # The handle is registered and then dropped: monitor keeps what it needs,
      # and keeping the Ractor ourselves would pin every dead one's resources.
      r.monitor(@monitor_port)
    rescue StandardError => e
      # The count was incremented before the spawn, so a spawn that fails has to
      # give it back or shutdown waits for a connection that never existed.
      @live_lock.synchronize { @live -= 1; @sockets.delete(fd) }
      warn "punicorn: could not start connection: #{e.class}: #{e.message}"
      sock.close rescue nil
    end

    # Everything crossing into a Ractor has to be frozen, including the options
    # hash and the method table Puma::Client validates against.
    def ractor_options
      Ractor.make_shareable(
        @options.slice(:first_data_timeout, :persistent_timeout, :max_keep_alive,
                       :enable_keep_alives, :http_content_length_limit,
                       :leak_stack_on_error)
                .merge(supported_http_methods: SUPPORTED_HTTP_METHODS.sort.product([nil]).to_h,
                       cable: @cable_opts)
      )
    end

    # Boots the broker Ractor and freezes the channel table. Must run after the
    # rackup file is loaded (channel classes are defined there) and before the
    # first connection (a Ractor's copy of the options never updates).
    def start_cable
      cable = @options[:cable]
      @cable_broker ||= Punions::Cable::Broker.start
      Punions::Cable.broker_port = @cable_broker
      @cable_opts = Ractor.make_shareable({
        path: cable[:path] || Punions::Cable::DEFAULT_PATH,
        ping: cable[:ping] || Punions::Cable::DEFAULT_PING_INTERVAL,
        broker: @cable_broker,
        channels: Punions::Cable.finalize!
      })
    end

    def proto_env
      port = connected_port
      Ractor.make_shareable({
        'rack.url_scheme' => 'http',
        'rack.multithread' => false,
        'rack.multiprocess' => false,
        'rack.run_once' => false,
        'SCRIPT_NAME' => ENV.fetch('SCRIPT_NAME', ''),
        'SERVER_SOFTWARE' => "punicorn #{Punicorn::VERSION}",
        'GATEWAY_INTERFACE' => 'CGI/1.2',
        'SERVER_PORT' => port.to_s
      })
    end

    # The Rack app is the one object every connection needs and the one Ractors
    # make hardest to provide. It has to be deeply immutable. A lambda over
    # frozen data qualifies; a Rails application does not, and no amount of
    # arranging on this side changes that -- see README.
    def shareable_app(app)
      return app if Ractor.shareable?(app)

      Ractor.make_shareable(app)
    rescue Ractor::Error, Ractor::IsolationError => e
      raise ArgumentError, <<~MSG
        punicorn: the Rack application is not shareable, so connection Ractors cannot call it.
          #{e.class}: #{e.message}
        Build the app with Ractor.shareable_lambda, or freeze everything it closes over.
      MSG
    end
  end
end
