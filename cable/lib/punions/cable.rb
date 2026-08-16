# frozen_string_literal: true

require 'json'
require_relative 'websocket'
require_relative 'cable/channel'
require_relative 'cable/broker'
require_relative 'cable/connection'

module Punions
  # Action Cable wire-protocol support (actioncable-v1-json), one WebSocket
  # connection per Ractor -- the same ownership model as everything else in this
  # server, extended to the connection's whole lifetime.
  #
  # Rails is not involved: the compatibility target is the Action Cable
  # JavaScript client, and handlers are plain Ruby Channel subclasses.
  module Cable
    DEFAULT_PATH = '/cable'
    DEFAULT_PING_INTERVAL = 3 # seconds; what the AC client expects

    SUBPROTOCOL = 'actioncable-v1-json'

    @registry = {} # channel name -> class; mutable only until finalize!

    class << self
      # Called by Channel.inherited as user code is loaded, in the main Ractor.
      def register(klass)
        raise 'Cable channels cannot be defined after the server started' if @finalized

        @registry[klass.name] = klass
      end

      # Freezes the channel table into the shareable form connection Ractors
      # read. Runs once at server boot; a class defined later is a bug, not a
      # feature -- the table a Ractor holds could never see it.
      #
      # The per-class action list is computed here rather than per dispatch:
      # every public method *defined below Channel* in the class hierarchy,
      # minus the lifecycle pair. Collecting definitions (instance_methods(false)
      # up the ancestry) rather than subtracting Channel's method list matters
      # for one subtle case: an action named like an Object method -- a channel
      # defining `tap` as an action would otherwise have it silently subtracted
      # as "inherited" and every perform("tap") dropped. Found the hard way, by
      # a game whose one verb was tap.
      def finalize!
        @finalized = true
        table = @registry.to_h do |name, klass|
          own = klass.ancestors
                     .take_while { |mod| mod != Channel }
                     .flat_map { |mod| mod.public_instance_methods(false) }
          actions = (own.uniq - %i[subscribed unsubscribed]).sort
          [name.dup.freeze, [klass, actions.freeze].freeze]
        end
        Ractor.make_shareable(table)
      end

      # Broadcast from the main Ractor (boot scripts, signal handlers, the
      # process's own periodic jobs). Inside a handler use Channel#broadcast,
      # which reaches the broker through the connection's injected port.
      def broadcast(stream, data)
        raise 'Cable broker is not running' unless @broker_port

        Broker.broadcast(@broker_port, stream, data)
      end

      attr_accessor :broker_port
    end
  end
end
