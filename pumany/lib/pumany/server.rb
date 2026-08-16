# frozen_string_literal: true

require 'puma/server'
require_relative 'null_pool'

module PuMaNy
  # A `Puma::Server` with no worker thread pool and no Reactor.
  #
  # Puma runs a fixed pool of processor threads and parks connections that are
  # not ready in a Reactor (one nio4r selector thread), because a Ruby Thread is
  # too expensive to spend on waiting. PuMaNy assumes it is not: every connection
  # gets a Ruby Thread that blocks on its own socket, and the M:N thread
  # scheduler decides how few native threads that costs.
  #
  # Everything else -- the HTTP parser, `Puma::Client`, Rack env generation,
  # response writing, the binder, the CLI and cluster mode -- is Puma's.
  class Server < Puma::Server
    def initialize(app, events = nil, options = {})
      super

      # `queue_requests` picks the Reactor, and PuMaNy never builds one. But the
      # same flag also gates keep-alive (Puma::Server#initialize and
      # Puma::Response#str_headers both `&&=` against it), and keep-alive is
      # exactly what a per-connection thread can hold cheaply. So keep the flag
      # on and simply skip constructing the Reactor in #run.
      @queue_requests = true
      @enable_keep_alives = @options[:enable_keep_alives]

      # Delays the accept loop in proportion to `pool.busy_threads / max_threads`
      # to steer work towards less busy workers. Neither term means anything
      # without a bounded pool, so switch it off (max_delay 0 => #on? is false).
      @cluster_accept_loop_delay =
        Puma::ClusterAcceptLoopDelay.new(workers: @options[:workers], max_delay: 0)
    end

    # Same as `Puma::Server#run` minus the Reactor and the pool maintenance
    # threads (auto_trim/auto_reap have nothing to trim or reap).
    def run(background = true, thread_name: 'srv')
      BasicSocket.do_not_reverse_lookup = true

      @events.fire :state, :booting

      @status = :run

      @thread_pool = NullPool.new(thread_name, options, server: self) do |processor, client|
        process_client(processor, client)
      end
      @reactor = ReactorStub.new(@thread_pool)

      @check, @notify = Puma::Util.pipe unless @notify

      @events.fire :state, :running

      if background
        @thread = Thread.new do
          Puma.set_thread_name thread_name
          handle_servers
        end
        return @thread
      else
        handle_servers
      end
    end

    # Serve one connection, start to finish, on this thread.
    #
    # Puma's version of this method has to decide, at three separate points,
    # whether to keep the connection or hand it back (to the Reactor when it
    # would have to wait, to the ThreadPool when other clients are queued behind
    # it). None of those decisions exist here: nothing is queued behind this
    # connection, and waiting costs this thread and nothing else.
    def process_client(processor, client)
      close_socket = true
      requests = 0

      begin
        with_force_shutdown(client) { client.finish(@first_data_timeout) }

        loop do
          @requests_count += 1

          # with_permit is a plain yield unless PUMANY_MAX_CONCURRENT is set;
          # it exists so the experiment can ask whether removing the pool's
          # ceiling costs anything, without reinstating the pool.
          case @thread_pool.with_permit { handle_request(processor, client, requests + 1) }
          when :close
            break
          when :async   # full or partial hijack; the app owns the socket now
            close_socket = false
            break
          when :keep_alive
            requests += 1
            client.reset

            # `Client#try_to_finish` reads the socket before it looks at its own
            # buffer, so a pipelined request that is already buffered has to be
            # parsed from there. Going straight to #finish would block on a peer
            # that has nothing left to send.
            next if client.has_back_to_back_requests? &&
                    with_force_shutdown(client) { client.process_back_to_back_requests }

            break unless wait_for_next_request(client)

            with_force_shutdown(client) { client.finish(@first_data_timeout) }
          end
        end
        true
      rescue StandardError => e
        client_error(e, client, requests)
        requests > 0
      ensure
        client.io_buffer.reset
        close_client_safely(client) if close_socket
      end
    end

    # Park until the peer sends the first byte of its next request.
    #
    # This is the whole of what Puma needs a Reactor for. Under the M:N
    # scheduler (with ruby/ruby#18328, which lets fd waits *with a timeout* ride
    # the scheduler) this parks the Ruby Thread without holding a native thread.
    #
    # `persistent_timeout` bounds the idle wait; once bytes start arriving the
    # caller switches to `first_data_timeout`, matching what Puma's Reactor does
    # when it re-arms a client on each wakeup.
    #
    # @return [Boolean] false if the connection should be closed
    def wait_for_next_request(client)
      !!@thread_pool.idle(client) do
        with_force_shutdown(client) { client.to_io.wait_readable(@persistent_timeout) }
      end
    end
    private :wait_for_next_request
  end
end
