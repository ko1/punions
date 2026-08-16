# frozen_string_literal: true

module Punions
  module Cable
    # Base class for user channels.
    #
    #   class ChatChannel < Punions::Cable::Channel
    #     def subscribed
    #       stream_from "chat"
    #     end
    #
    #     def speak(data)
    #       broadcast "chat", { "body" => data["body"] }
    #     end
    #   end
    #
    # An instance lives its whole life inside one connection Ractor and is never
    # passed to another -- `broadcast` sends plain data to the broker, not the
    # channel. Public methods you define (and nothing inherited from here or
    # from Object) are what the client may invoke via perform().
    #
    # One contract follows from Ractors, and it is checked at boot rather than
    # discovered as an IsolationError under load: a channel class must not carry
    # mutable class-level state (@@vars, class ivars, constants holding mutable
    # objects). Per-connection state goes in instance variables; cross-connection
    # state goes through streams.
    class Channel
      def self.inherited(subclass)
        super
        Cable.register(subclass)
      end

      attr_reader :params, :identifier

      def initialize(connection, identifier, params)
        @connection = connection
        @identifier = identifier
        @params = params
        @rejected = false
      end

      # --- lifecycle, overridden by subclasses --------------------------------

      def subscribed; end
      def unsubscribed; end

      # --- API available inside handlers --------------------------------------

      # Refuse this subscription. Only meaningful inside #subscribed.
      def reject
        @rejected = true
      end

      def rejected?
        @rejected
      end

      # Send a message to this subscription's own client.
      def transmit(message)
        @connection.transmit(@identifier, message)
      end

      # Receive everything broadcast to `stream` for as long as this
      # subscription lives.
      def stream_from(stream)
        @connection.stream_from(stream, @identifier)
      end

      # Broadcast to every subscriber of `stream`, on any connection.
      def broadcast(stream, data)
        @connection.broadcast(stream, data)
      end
    end
  end
end
