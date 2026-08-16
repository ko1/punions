# frozen_string_literal: true

module Punions
  module WebSocket
    # Frame serialization (server -> client) and payload unmasking.
    #
    # Serialization is server-side only, so frames are never masked (RFC 6455
    # requires masking only client -> server). Unmasking is the hot loop of the
    # read path -- every client byte passes through it -- so it works in 4-byte
    # words via unpack("N*") rather than per byte; ~len/4 Integer XORs instead
    # of len. If profiles ever show this loop, the answer is a small
    # rb_ext_ractor_safe C extension, same as puma_http11.
    module Frame
      OPCODE_CONTINUATION = 0x0
      OPCODE_TEXT         = 0x1
      OPCODE_BINARY       = 0x2
      OPCODE_CLOSE        = 0x8
      OPCODE_PING         = 0x9
      OPCODE_PONG         = 0xa

      # Longest payload a control frame may carry (RFC 6455 5.5).
      MAX_CONTROL_PAYLOAD = 125

      # The unmask loop is 61% of the whole per-message server path in pure
      # Ruby, which has no bulk byte-XOR: the best version boxes an Integer per
      # four bytes and tops out near 40 MB/s. The ws_mask extension does the
      # same work at ~3 GB/s (58x on a 143-byte Cable message) and declares
      # rb_ext_ractor_safe, so connections call it from their own Ractors.
      #
      # It lives in the sibling pumany checkout (ext/ws_mask, built by
      # tools/build_ws_mask.sh into build/<abi>/), because both servers share
      # this WebSocket layer and pumany is already where the per-ABI native
      # build lives -- the $LOAD_PATH entry added for Puma finds it too.
      #
      # Absent the extension everything still works, just slower, so neither
      # server needs a build step unless you want the speed.
      # PUNICORN_NO_NATIVE_WS=1 forces the Ruby path so the fallback stays
      # testable on a machine where the extension is built.
      NATIVE =
        if ENV['PUNICORN_NO_NATIVE_WS']
          false
        else
          begin
            require 'ws_mask'
            true
          rescue LoadError
            false
          end
        end

      module_function

      # One complete unmasked server frame. FIN is always set: the server never
      # fragments -- Cable messages are small, and not fragmenting keeps the
      # write path a single locked write, which is what makes frames atomic
      # between the two threads that share the socket.
      def serialize(opcode, payload = ''.b)
        payload = payload.b unless payload.encoding == Encoding::BINARY
        len = payload.bytesize
        head =
          if len <= 125
            [0x80 | opcode, len].pack('C2')
          elsif len <= 0xffff
            [0x80 | opcode, 126, len].pack('C2n')
          else
            [0x80 | opcode, 127, len].pack('C2Q>')
          end
        head << payload
      end

      def close(code = CLOSE_NORMAL, reason = '')
        serialize(OPCODE_CLOSE, [code].pack('n') + reason.b)
      end

      def unmask(payload, key)
        return WSMask.unmask(payload, key) if NATIVE

        len = payload.bytesize
        return payload if len.zero?

        if len >= 4
          words = len / 4
          kword = key.unpack1('N')
          data = payload.unpack("N#{words}")
          i = 0
          while i < words
            data[i] ^= kword
            i += 1
          end
          out = data.pack("N#{words}")
          rem = len - words * 4
          if rem.positive?
            kb = key.bytes
            payload.byteslice(words * 4, rem).bytes.each_with_index do |b, j|
              out << (b ^ kb[j]).chr
            end
          end
          out
        else
          kb = key.bytes
          payload.bytes.each_with_index.map { |b, j| b ^ kb[j & 3] }.pack('C*')
        end
      end
    end
  end
end
