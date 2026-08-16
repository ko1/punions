# frozen_string_literal: true

module Punions
  module WebSocket
    # Incremental frame parser for the client -> server direction.
    #
    # feed(data) consumes whatever arrived on the socket -- a fraction of a
    # frame, several frames, anything -- and yields one event per *complete
    # message*:
    #
    #   [:text, String]           reassembled from fragments, UTF-8 validated
    #   [:binary, String]
    #   [:ping, String]           control frames are never fragmented
    #   [:pong, String]
    #   [:close, Integer, String] code (1005 if absent) and reason
    #
    # Anything the RFC forbids raises ProtocolError; the caller answers with a
    # close frame and drops the connection. Client frames must be masked -- an
    # unmasked frame here is a broken or hostile client, not an option.
    class Parser
      # Cap on a reassembled message, against a client that streams fragments
      # forever. Cable messages are small JSON; 1 MiB is generous.
      MAX_MESSAGE = 1024 * 1024

      def initialize(max_message: MAX_MESSAGE)
        @buf = +''.b
        @max = max_message
        @fragments = nil     # partial message being reassembled
        @fragment_op = nil   # its original opcode (text/binary)
      end

      def feed(data)
        @buf << data
        while (event = next_event)
          yield event
        end
        nil
      end

      private

      # Returns one event, or nil if the buffer does not yet hold a full frame.
      def next_event
        return nil if @buf.bytesize < 2

        b0 = @buf.getbyte(0)
        b1 = @buf.getbyte(1)
        fin    = b0.anybits?(0x80)
        rsv    = b0 & 0x70
        opcode = b0 & 0x0f
        masked = b1.anybits?(0x80)
        len    = b1 & 0x7f

        # No extension is negotiated, so RSV bits must be clear (RFC 6455 5.2).
        raise ProtocolError, 'nonzero RSV bits' unless rsv.zero?
        raise ProtocolError, 'client frame not masked' unless masked

        offset = 2
        if len == 126
          return nil if @buf.bytesize < offset + 2

          len = @buf.byteslice(offset, 2).unpack1('n')
          offset += 2
        elsif len == 127
          return nil if @buf.bytesize < offset + 8

          len = @buf.byteslice(offset, 8).unpack1('Q>')
          offset += 8
        end
        raise ProtocolError.new('message too large', CLOSE_TOO_BIG) if len > @max

        return nil if @buf.bytesize < offset + 4 + len

        key = @buf.byteslice(offset, 4)
        payload = Frame.unmask(@buf.byteslice(offset + 4, len), key)
        @buf = @buf.byteslice(offset + 4 + len, @buf.bytesize) || +''.b

        if opcode >= Frame::OPCODE_CLOSE
          control_event(opcode, fin, payload)
        else
          data_event(opcode, fin, payload)
        end
      end

      def control_event(opcode, fin, payload)
        raise ProtocolError, 'fragmented control frame' unless fin
        raise ProtocolError, 'oversized control frame' if payload.bytesize > Frame::MAX_CONTROL_PAYLOAD

        case opcode
        when Frame::OPCODE_PING then [:ping, payload]
        when Frame::OPCODE_PONG then [:pong, payload]
        when Frame::OPCODE_CLOSE
          if payload.bytesize >= 2
            [:close, payload.unpack1('n'), payload.byteslice(2, payload.bytesize)]
          elsif payload.bytesize == 1
            raise ProtocolError, 'close frame with 1-byte payload'
          else
            [:close, 1005, ''] # 1005 = "no status present" (RFC 6455 7.4.1)
          end
        else
          raise ProtocolError, format('unknown control opcode %#x', opcode)
        end
      end

      def data_event(opcode, fin, payload)
        if opcode == Frame::OPCODE_CONTINUATION
          raise ProtocolError, 'continuation with nothing to continue' unless @fragments
        else
          raise ProtocolError, 'new data frame inside a fragmented message' if @fragments
          raise ProtocolError, format('unknown data opcode %#x', opcode) if opcode > Frame::OPCODE_BINARY
        end

        if fin && !@fragments
          finish_message(opcode, payload) # unfragmented fast path
        else
          @fragments ||= +''.b
          @fragment_op ||= opcode
          @fragments << payload
          raise ProtocolError.new('message too large', CLOSE_TOO_BIG) if @fragments.bytesize > @max
          return nil unless fin

          op = @fragment_op
          msg = @fragments
          @fragments = @fragment_op = nil
          finish_message(op, msg)
        end
      end

      def finish_message(opcode, payload)
        if opcode == Frame::OPCODE_TEXT
          payload.force_encoding(Encoding::UTF_8)
          raise ProtocolError.new('invalid UTF-8 in text message', CLOSE_BAD_DATA) unless payload.valid_encoding?

          [:text, payload]
        else
          [:binary, payload]
        end
      end
    end
  end
end
