# frozen_string_literal: true

module Punions
  module Cable
    # The one place connections meet: a Ractor holding stream -> subscriber
    # routing. Connections register their own receive Port under stream names;
    # a broadcast is serialized to JSON once, frozen, and the same String is
    # sent to every subscriber port -- frozen means shareable means the fan-out
    # passes references, not copies, which is what makes 1 -> N broadcasts not
    # scale their cost with payload size.
    #
    # Commands arrive on the broker Ractor's *default* port (Broker.start
    # returns the Ractor; senders use Ractor#send), because an explicit
    # Ractor::Port can only be received by the Ractor that created it -- the
    # same reason the logger is addressed as a Ractor. The subscriber ports in
    # the registry are the opposite case: each is created by its connection
    # Ractor, and anyone -- including this broker -- may send to it.
    #
    # Nothing but plain data crosses into or out of here. Channel objects,
    # sockets and connection state stay in their connection Ractors; the broker
    # knows only names and ports. A send to a dead connection's closed port
    # raises, and the registration is dropped on the spot -- the broker is
    # self-healing and connections do not have to unsubscribe to die safely.
    module Broker
      module_function

      # Starts the broker and returns its Ractor (shareable, so it can be handed
      # to every connection through the frozen options hash).
      def start
        Ractor.new(name: 'cable-broker') do
          streams = Hash.new { |h, k| h[k] = {} } # stream name -> { port => true }

          loop do
            msg = Ractor.receive
            case msg[0]
            when :broadcast
              _, stream, payload = msg
              if (subs = streams.fetch(stream, nil))
                subs.each_key do |port|
                  port.send([:stream, stream, payload])
                rescue Ractor::Error, Ractor::ClosedError
                  subs.delete(port)
                end
                streams.delete(stream) if subs.empty?
              end
            when :subscribe
              _, stream, port = msg
              streams[stream][port] = true
            when :unsubscribe
              _, stream, port = msg
              if (subs = streams.fetch(stream, nil))
                subs.delete(port)
                streams.delete(stream) if subs.empty?
              end
            when :unsubscribe_all
              _, port = msg
              streams.each_value { |subs| subs.delete(port) }
              streams.delete_if { |_, subs| subs.empty? }
            when :stop
              break
            end
          end
        end
      end

      # -- senders (called from connection Ractors and from Cable.broadcast) ---

      def broadcast(broker, stream, data)
        payload = data.is_a?(String) ? data : JSON.generate(data)
        broker.send([:broadcast, stream, payload.freeze])
        nil
      end

      def subscribe(broker, stream, port)
        broker.send([:subscribe, stream, port])
      end

      def unsubscribe(broker, stream, port)
        broker.send([:unsubscribe, stream, port])
      end

      def unsubscribe_all(broker, port)
        broker.send([:unsubscribe_all, port])
      rescue Ractor::Error, Ractor::ClosedError
        nil # broker already stopped; shutdown ordering does not matter
      end

      def stop(broker)
        broker.send([:stop])
      rescue Ractor::Error, Ractor::ClosedError
        nil
      end
    end
  end
end
