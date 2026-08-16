# frozen_string_literal: true

# Generic WebSocket (RFC 6455) support, independent of the Cable protocol layered
# on top of it. Everything here runs inside a connection Ractor, so the same
# rules apply as to the rest of Punicorn: no shared mutable state, and anything
# reachable from a constant is frozen.
require_relative 'websocket/frame'
require_relative 'websocket/parser'
require_relative 'websocket/handshake'

module Punions
  module WebSocket
    # A frame or handshake that violates RFC 6455. The connection answers with a
    # close frame carrying `code` and goes away; the peer is misbehaving, so no
    # effort is spent keeping the connection alive.
    class ProtocolError < StandardError
      attr_reader :code

      def initialize(message, code = 1002)
        super(message)
        @code = code
      end
    end

    # Close codes used by this implementation (RFC 6455 7.4.1).
    CLOSE_NORMAL         = 1000
    CLOSE_GOING_AWAY     = 1001
    CLOSE_PROTOCOL_ERROR = 1002
    CLOSE_BAD_DATA       = 1007 # non-UTF-8 in a text message
    CLOSE_TOO_BIG        = 1009
  end
end
