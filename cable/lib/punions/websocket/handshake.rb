# frozen_string_literal: true

require 'digest/sha1'

module Punions
  module WebSocket
    # The HTTP Upgrade handshake, working from the Rack-style env that
    # Puma::Client has already parsed -- by the time the connection Ractor sees
    # an upgrade request it is an ordinary parsed request, so no bytes are
    # re-read here.
    class Handshake
      # RFC 6455 1.3: fixed GUID appended to the client key before hashing.
      GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

      attr_reader :env

      def initialize(env)
        @env = env
      end

      def self.websocket_upgrade?(env)
        env['HTTP_UPGRADE'].to_s.downcase == 'websocket' &&
          env['HTTP_CONNECTION'].to_s.downcase.include?('upgrade')
      end

      def valid?
        self.class.websocket_upgrade?(@env) &&
          @env['REQUEST_METHOD'] == 'GET' &&
          @env['HTTP_SEC_WEBSOCKET_VERSION'] == '13' &&
          !@env['HTTP_SEC_WEBSOCKET_KEY'].to_s.empty?
      end

      # Subprotocols the client offered, in its order of preference.
      def protocols
        @env['HTTP_SEC_WEBSOCKET_PROTOCOL'].to_s.split(',').map(&:strip)
      end

      # The raw 101 response. Written straight to the socket -- the upgrade
      # never passes through Rack, so there is no hijack machinery involved.
      # pack("m0") is strict base64; the base64 gem is not a default gem and is
      # not needed for one encode.
      def response(protocol = nil)
        key = @env['HTTP_SEC_WEBSOCKET_KEY']
        accept = [Digest::SHA1.digest(key + GUID)].pack('m0')
        r = +"HTTP/1.1 101 Switching Protocols\r\n" \
             "Upgrade: websocket\r\n" \
             "Connection: Upgrade\r\n" \
             "Sec-WebSocket-Accept: #{accept}\r\n"
        r << "Sec-WebSocket-Protocol: #{protocol}\r\n" if protocol
        r << "\r\n"
      end

      BAD_REQUEST = "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    end
  end
end
