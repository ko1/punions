# frozen_string_literal: true
require 'socket'

require 'puma/client'
require 'puma/response'
require_relative 'logger'
require 'punions/websocket'
require 'punions/cable'

module Punicorn
  # Everything that happens inside a connection's Ractor.
  #
  # A Ractor cannot see the accepting server's objects, so this class carries
  # the whole per-connection world: the socket, a `Puma::Client` to parse the
  # request, and the handful of pieces of state `Puma::Response` reads out of
  # what would be the server. In PuMaNy those pieces live once on the shared
  # `Puma::Server`; here every connection builds its own, which is the price of
  # isolation and the reason each connection can then run on its own core.
  class Connection
    include Puma::Response

    # Handed to `Puma::Response#handle_request` where Puma would pass a pool
    # thread. `env["puma.mark_as_io_bound"]` calls into it; there is no pool to
    # inform, and no ceiling to escape.
    class Processor
      def mark_as_io_thread!; nil; end
      def marked_as_io_thread?; false; end
    end

    # Stands in for the thread pool's force-shutdown region. A Ractor is torn
    # down as a unit, so there is nothing to mark.
    class NoForceShutdown
      def with_force_shutdown
        yield
      end
    end

    # Both stand-ins are stateless, so one frozen instance serves every Ractor.
    # Frozen and ivar-free makes them shareable, which is what lets a constant
    # hold them at all -- and it removes an allocation per request in the case of
    # PROCESSOR, which Puma satisfies with the pool thread it already had.
    PROCESSOR = Processor.new.freeze
    NO_FORCE_SHUTDOWN = NoForceShutdown.new.freeze

    # @param fd [Integer] accepted socket, handed over as a plain file
    #   descriptor because IO objects are not shareable between Ractors
    # @param app [Proc] the Rack application; must already be shareable
    # @param proto_env [Hash] frozen Rack env template from the binder
    # @param opts [Hash] frozen configuration
    # @param logger [Ractor] the process's logger Ractor; a Ractor handle is
    #   shareable, so this is the one live object a connection may hold
    # @param shutdown_flag [Ractor::TVar] the one value every connection shares
    #   with the server: whether it is stopping
    # @param exit_port [Ractor::Port] where this connection hands the descriptor
    #   back when it is finished with it. The server owns the socket and does the
    #   closing; see Server#initialize for why.
    def initialize(fd, app, proto_env, opts, logger = nil, shutdown_flag = nil, exit_port = nil)
      @fd = fd
      @shutdown_flag = shutdown_flag
      @exit_port = exit_port
      @app = app
      @proto_env = proto_env

      @cable = opts[:cable] # nil, or the frozen {path:, ping:, broker:, channels:}
      @first_data_timeout = opts[:first_data_timeout]
      @persistent_timeout = opts[:persistent_timeout]
      @max_keep_alive     = opts[:max_keep_alive]
      @enable_keep_alives = opts[:enable_keep_alives]
      @supported_http_methods = opts[:supported_http_methods]
      @http_content_length_limit = opts[:http_content_length_limit]
      @leak_stack_on_error = opts[:leak_stack_on_error]

      # Read by Puma::Response. Keep-alive is gated on queue_requests there, and
      # a connection that owns its own Ractor can afford to wait for the next
      # request, so it is always on.
      @queue_requests = true
      @early_hints = nil

      # Puma builds one LogWriter per worker; without a sink each connection
      # would build its own, which is both an allocation per connection and the
      # path that masks exceptions. See Punicorn::Logger.
      @log_writer = logger ? RactorLogWriter.new(logger) : Puma::LogWriter.stdio
      @thread_pool = NO_FORCE_SHUTDOWN
    end

    def run
      # TCPSocket rather than IO: Puma::Client needs a BasicSocket (it checks,
      # and it asks for peeraddr when building REMOTE_ADDR).
      io = TCPSocket.for_fd(@fd)
      io.sync = true
      # The server holds this socket and closes it. Borrowing it means the server
      # keeps a valid descriptor to wake this connection with, and means the
      # number cannot be recycled while the server still associates it with us.
      io.autoclose = false
      client = new_client(io)
      close_socket = true
      requests = 0

      begin
        client.finish(@first_data_timeout)

        loop do
          # A WebSocket upgrade to the cable path takes over this connection --
          # same Ractor, same socket, no hijack -- and ends it when the socket
          # does. Checked before Rack ever sees the request.
          if @cable && cable_upgrade?(client)
            run_cable(io, client)
            break
          end

          case handle_request(PROCESSOR, client, requests + 1)
          when :close
            break
          when :async  # hijacked; the app owns the socket now
            close_socket = false
            break
          when :keep_alive
            requests += 1
            client.reset

            # `Client#try_to_finish` reads the socket before it looks at its own
            # buffer, so a pipelined request already sitting in that buffer has
            # to be parsed from there -- `finish` would block on a peer with
            # nothing left to send.
            next if client.has_back_to_back_requests? && client.process_back_to_back_requests

            break unless wait_for_next_request(client)

            client.finish(@first_data_timeout)
          end
        end
      rescue StandardError => e
        client_error(e, client, requests)
      ensure
        client.io_buffer.reset
        # Half-close so the peer sees the connection end now, but leave the
        # descriptor for the server to close -- it is the only holder until this
        # Ractor hands the number back, which is what keeps it from being reused.
        begin
          io.shutdown(Socket::SHUT_RDWR) if close_socket
        rescue IOError, SystemCallError
          nil
        end
        @exit_port&.send(@fd)
      end

      requests
    end

    private

    def cable_upgrade?(client)
      env = client.env
      path = env['REQUEST_PATH'] || env['REQUEST_URI'].to_s.split('?', 2).first
      path == @cable[:path] && Punions::WebSocket::Handshake.websocket_upgrade?(env)
    end

    def run_cable(io, client)
      hs = Punions::WebSocket::Handshake.new(client.env)
      unless hs.valid?
        io.write(Punions::WebSocket::Handshake::BAD_REQUEST)
        return
      end

      protocol = hs.protocols.include?(Punions::Cable::SUBPROTOCOL) ? Punions::Cable::SUBPROTOCOL : nil
      io.write(hs.response(protocol))
      Punions::Cable::Connection.new(io, client.env, @cable, @log_writer, @shutdown_flag).run
    rescue IOError, SystemCallError
      nil # peer went away mid-handshake; nothing to answer
    end

    def new_client(io)
      client = Puma::Client.new(io, @proto_env)
      client.supported_http_methods = @supported_http_methods
      client.http_content_length_limit = @http_content_length_limit
      client.allow_underscore_headers = true
      client.env_set_http_version = false
      client
    end

    # Park until the peer sends the next request. This is where a keep-alive
    # connection spends most of its life, so what it costs while parked is what
    # decides whether one Ractor per connection is viable at all.
    #
    # It must be IO#wait_readable and not IO.select. They look interchangeable
    # and are not: with 100 Ractors each parked on one descriptor, wait_readable
    # uses 18 native threads and IO.select uses 106 -- one per parked Ractor.
    # IO.select does not ride the M:N scheduler, so a server that waits with it
    # has given up the thing that makes this design work.
    #
    # Shutdown therefore cannot be watched for here, and is not: the server calls
    # shutdown(2) on this socket, which makes it readable, and the wait returns
    # like any other wakeup. The two rejected alternatives both had a price --
    # selecting on a second descriptor costs a native thread per idle connection,
    # and waking periodically to re-read the flag costs 12% of a core at 1024
    # idle connections, because each re-arm is an O(n) insert into the timer's
    # waiter list.
    def wait_for_next_request(client)
      !!client.to_io.wait_readable(@persistent_timeout)
    rescue IOError, SystemCallError
      false
    end

    # A shared-memory read, ~0.6 us, memoised once true -- the flag never goes
    # back. This runs once per request and once per parked wait.
    def shutting_down_now?
      return true if @shutting_down
      return false unless @shutdown_flag

      @shutting_down = Ractor.atomically { @shutdown_flag.value }
    end

    # --- the parts Puma::Response expects its host to provide -----------------

    def closed_socket?(_socket)
      false
    end

    def cork_socket(_socket); end
    def uncork_socket(_socket); end

    # Puma::Response asks this to decide whether the response may be keep-alive.
    # Answering truthfully during shutdown makes the current response the last
    # one and marks it `Connection: close`, so the peer is told rather than
    # simply disconnected.
    def shutting_down?
      shutting_down_now?
    end

    def lowlevel_error(e, _env, status = 500)
      if @leak_stack_on_error
        backtrace = e.backtrace ? e.backtrace.join("\n") : '<no backtrace available>'
        [status, {}, ["Punicorn caught this error: #{e.message} (#{e.class})\n#{backtrace}"]]
      else
        [status, {}, ['']]
      end
    end

    def client_error(e, client, requests = 1)
      return if e.is_a?(Puma::ConnectionError) || e.is_a?(EOFError)

      status =
        case e
        when Puma::HttpParserError    then client.error_status_code || 400
        when Puma::HttpParserError501 then 501
        else 500
        end
      status, headers, body = lowlevel_error(e, client.env, status)
      prepare_response(status, headers, body, requests, client)
    rescue StandardError
      # the peer is gone; nothing left to report to
    end
  end
end
