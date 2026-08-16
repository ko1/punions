# frozen_string_literal: true

module Punions
  module Cable
    # One Cable session, running entirely inside the connection Ractor that
    # accepted the TCP connection. Takes over after Punions::Connection has
    # seen the upgrade request; returns when the WebSocket ends, and never
    # closes the socket -- the fd bookkeeping stays with Punions::Connection.
    #
    # ## The two threads
    #
    # A Cable connection waits on two event sources at once: the socket (client
    # frames) and its Port (broadcasts from the broker). Ruby has no single wait
    # covering both, so this is the two-thread idiom:
    #
    #   main thread   socket loop: frames, protocol, handler dispatch, heartbeat
    #   push thread   port loop:   broker messages -> subscribed identifiers
    #
    # Port#receive may be called from any thread of the owning Ractor, which is
    # what makes the split legal. Both threads write to the socket, so writes
    # take @wlock -- and the server never fragments frames, so one locked write
    # is one atomic frame. Subscription state is written only by the main
    # thread; @streams is additionally read by the push thread, under @state.
    #
    # ## Heartbeat
    #
    # The Action Cable client expects an application-level {"type":"ping"}
    # every few seconds. The read timeout doubles as the ping timer: the wait
    # for client data simply never lasts longer than the ping interval. No
    # timer infrastructure, no extra thread.
    class Connection
      READ_SIZE = 16 * 1024

      WELCOME = '{"type":"welcome"}'

      def initialize(io, env, opts, log_writer, shutdown_flag = nil)
        @io = io
        @env = env
        @channels = opts[:channels]    # frozen name -> [class, actions]
        @broker = opts[:broker]        # broker Ractor, or nil if cable-only setup lacks one
        @ping_interval = opts[:ping] || DEFAULT_PING_INTERVAL
        @log_writer = log_writer
        @shutdown_flag = shutdown_flag

        @parser = WebSocket::Parser.new
        @wlock = Mutex.new
        @state = Mutex.new
        @subscriptions = {}            # identifier string -> Channel instance
        @streams = Hash.new { |h, k| h[k] = [] } # stream name -> [identifier, ...]
        @closing = false
      end

      def run
        @port = Ractor::Port.new
        pusher = Thread.new { push_loop }

        write_raw(WebSocket::Frame.serialize(WebSocket::Frame::OPCODE_TEXT, WELCOME))
        read_loop
      ensure
        # Order matters: stop the broker sending first, then close the port so
        # the push thread unblocks, then run user cleanup.
        Broker.unsubscribe_all(@broker, @port) if @broker && @port
        @port&.close rescue nil
        pusher&.join(1)
        cleanup_subscriptions
      end

      private

      # ---- socket side (main thread) ----------------------------------------

      def read_loop
        deadline = next_ping_deadline

        loop do
          return if @closing

          data = @io.read_nonblock(READ_SIZE, exception: false)
          case data
          when :wait_readable
            if shutting_down?
              send_close(WebSocket::CLOSE_GOING_AWAY)
              return
            end
            remaining = deadline - now
            if remaining <= 0
              send_ping
              deadline = next_ping_deadline
            else
              @io.wait_readable(remaining)
            end
          when nil # EOF: the peer, or the server's drain via shutdown(2)
            return
          else
            @parser.feed(data) { |event| handle_event(event) }
          end
        end
      rescue WebSocket::ProtocolError => e
        send_close(e.code)
      rescue IOError, SystemCallError
        nil # connection is gone; cleanup happens in ensure
      end

      def handle_event(event)
        case event[0]
        when :text        then handle_message(event[1])
        when :ping        then write_frame(WebSocket::Frame::OPCODE_PONG, event[1])
        when :pong        then nil
        when :close
          send_close(WebSocket::CLOSE_NORMAL)
          @closing = true
        when :binary      then nil # the Cable protocol is JSON text only
        end
      end

      def handle_message(json)
        msg = JSON.parse(json)
        identifier = msg['identifier']
        case msg['command']
        when 'subscribe'   then subscribe(identifier)
        when 'unsubscribe' then unsubscribe(identifier)
        when 'message'     then perform(identifier, msg['data'])
        end
      rescue JSON::ParserError
        nil # AC ignores unparseable client messages
      end

      # ---- Cable protocol ----------------------------------------------------

      def subscribe(identifier)
        return if identifier.nil?
        return transmit_type(identifier, 'confirm_subscription') if @subscriptions.key?(identifier)

        params = JSON.parse(identifier) rescue nil
        entry = params.is_a?(Hash) && @channels[params['channel']]
        return transmit_type(identifier, 'reject_subscription') unless entry

        klass, = entry
        channel = klass.new(self, identifier, params)
        safely(channel, :subscribed)

        if channel.rejected?
          drop_streams(identifier)
          transmit_type(identifier, 'reject_subscription')
        else
          @state.synchronize { @subscriptions[identifier] = channel }
          transmit_type(identifier, 'confirm_subscription')
        end
      end

      def unsubscribe(identifier)
        channel = @state.synchronize { @subscriptions.delete(identifier) }
        return unless channel

        drop_streams(identifier)
        safely(channel, :unsubscribed)
      end

      def perform(identifier, data_json)
        channel = @state.synchronize { @subscriptions[identifier] }
        return unless channel

        data = JSON.parse(data_json) rescue nil
        return unless data.is_a?(Hash)

        action = data['action']
        entry = @channels[channel.class.name]
        return unless entry && entry[1].include?(action.to_s.to_sym)

        safely(channel, action.to_sym, data)
      end

      # A handler exception ends neither the connection nor the server; it is
      # reported and the subscription lives on, same as Action Cable.
      def safely(channel, meth, *args)
        channel.public_send(meth, *args)
      rescue StandardError => e
        @log_writer.unknown_error(e, nil, "Cable #{channel.class.name}##{meth}")
      end

      def cleanup_subscriptions
        subs = @state.synchronize { @subscriptions.values.tap { @subscriptions.clear } }
        subs.each { |ch| safely(ch, :unsubscribed) }
        @state.synchronize { @streams.clear }
      end

      # ---- API used by Channel (public: called from channel instances) ------
      public

      def transmit(identifier, message)
        payload = message.is_a?(String) ? message : JSON.generate(message)
        send_text(%({"identifier":#{JSON.generate(identifier)},"message":#{payload}}))
      end

      def stream_from(stream, identifier)
        first = @state.synchronize do
          ids = @streams[stream]
          ids << identifier unless ids.include?(identifier)
          ids.length == 1
        end
        Broker.subscribe(@broker, stream, @port) if first && @broker
      end

      def broadcast(stream, data)
        Broker.broadcast(@broker, stream, data) if @broker
      end

      # ---- broker side (push thread) ----------------------------------------
      private

      def push_loop
        loop do
          msg = @port.receive
          next unless msg[0] == :stream

          _, stream, payload = msg
          ids = @state.synchronize { @streams.fetch(stream, []).dup }
          ids.each do |id|
            send_text(%({"identifier":#{JSON.generate(id)},"message":#{payload}}))
          end
        end
      rescue Ractor::Error, IOError, SystemCallError
        nil # port closed at teardown, or the socket died under a write
      end

      def drop_streams(identifier)
        emptied = []
        @state.synchronize do
          @streams.each do |stream, ids|
            ids.delete(identifier)
            emptied << stream if ids.empty?
          end
          emptied.each { |s| @streams.delete(s) }
        end
        emptied.each { |s| Broker.unsubscribe(@broker, s, @port) } if @broker
      end

      # ---- wire --------------------------------------------------------------

      def send_ping
        # Epoch seconds, matching Action Cable: the client compares this against
        # its own clock to detect a stale connection.
        epoch = Process.clock_gettime(Process::CLOCK_REALTIME).to_i
        send_text(%({"type":"ping","message":#{epoch}}))
      end

      def send_close(code)
        write_raw(WebSocket::Frame.close(code))
      rescue IOError, SystemCallError
        nil
      end

      def transmit_type(identifier, type)
        send_text(%({"identifier":#{JSON.generate(identifier)},"type":"#{type}"}))
      end

      def send_text(str)
        write_frame(WebSocket::Frame::OPCODE_TEXT, str)
      end

      def write_frame(opcode, payload)
        write_raw(WebSocket::Frame.serialize(opcode, payload))
      end

      def write_raw(bytes)
        @wlock.synchronize { @io.write(bytes) }
      end

      def shutting_down?
        return false unless @shutdown_flag

        Ractor.atomically { @shutdown_flag.value }
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def next_ping_deadline
        now + @ping_interval
      end
    end
  end
end
