# frozen_string_literal: true

# Punicorn's Cable layer on PuMaNy's thread-per-connection backend.
#
# Nothing of the cable layer or the games is copied or edited: the Ractor shim
# is installed first, then the very same files load from punicorn/. The only
# PuMaNy-side code is the upgrade hook (a prepend on #handle_request, mirroring
# where Punicorn::Connection checks) and the boot glue.
#
# Enable with PUMANY_CABLE=1 (plus PUMANY_CABLE_PATH / PUMANY_CABLE_PING):
#
#   PUMANY_CABLE=1 bin/pumany -b tcp://0.0.0.0:9294 ../punicorn/examples/demos.ru
shim_lib = File.expand_path('../../../shim/lib', __dir__)
$LOAD_PATH.unshift(shim_lib) unless $LOAD_PATH.include?(shim_lib)
require 'punions/ractor_shim'
Punions::RactorShim.install!

# The protocol layer is shared, not borrowed from the other server.
cable_lib = File.expand_path('../../../cable/lib', __dir__)
$LOAD_PATH.unshift(cable_lib) unless $LOAD_PATH.include?(cable_lib)
require 'punions/websocket'
require 'punions/cable'

module PuMaNy
  module Cable
    class << self
      attr_reader :opts

      # After the rackup file has loaded (channel classes exist), before the
      # first connection. The broker "Ractor" is a shim actor -- a thread.
      def setup!
        return @opts if @opts

        broker = Punions::Cable::Broker.start
        Punions::Cable.broker_port = broker
        @opts = {
          path: ENV['PUMANY_CABLE_PATH'] || Punions::Cable::DEFAULT_PATH,
          ping: (ENV['PUMANY_CABLE_PING'] || Punions::Cable::DEFAULT_PING_INTERVAL).to_f,
          broker: broker,
          channels: Punions::Cable.finalize!
        }
      end
    end

    module ServerHooks
      def run(...)
        PuMaNy::Cable.setup!
        super
      end

      # The same check Punicorn::Connection#run makes, at the same point: the
      # request is parsed, Rack has not seen it. Returning :close makes
      # process_client fall out of its loop and close the socket after the
      # cable session ends.
      def handle_request(processor, client, requests)
        env = client.env
        opts = PuMaNy::Cable.opts
        path = env['REQUEST_PATH'] || env['REQUEST_URI'].to_s.split('?', 2).first
        if opts && path == opts[:path] && Punions::WebSocket::Handshake.websocket_upgrade?(env)
          io = client.io
          hs = Punions::WebSocket::Handshake.new(env)
          if hs.valid?
            protocol = hs.protocols.include?(Punions::Cable::SUBPROTOCOL) ? Punions::Cable::SUBPROTOCOL : nil
            io.write(hs.response(protocol))
            Punions::Cable::Connection.new(io, env, opts, @log_writer, nil).run
          else
            io.write(Punions::WebSocket::Handshake::BAD_REQUEST)
          end
          return :close
        end
        super
      end
    end
  end

  Server.prepend(Cable::ServerHooks)
end
