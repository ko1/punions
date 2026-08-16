# frozen_string_literal: true

# Runs the cable layer and the examples on **stock Puma** -- no pumany, no
# punicorn, just `puma` with its thread pool.
#
#   PUNIONS_CABLE=1 ruby -Ishim/lib -rpunions/puma_cable puma/bin/puma examples/ws/demos.ru
#
# It exists to complete the comparison. The same 13 games then run on three
# backends, and each shows a different thing about what a WebSocket connection
# costs:
#
#   punicorn   one Ractor per connection    parallel, connections are cheap
#   pumany     one Thread per connection    one GVL, connections are cheap
#   puma       a fixed pool of N threads    one GVL, and a connection *pins a
#                                           pool thread for its entire life
#
# That last row is the interesting one, and it is not a flaw in this adapter:
# Puma hands a pool thread a connection and gets it back when the response is
# written. A WebSocket never writes a last response, so the thread is gone for
# the duration. With the default `-t 5` the sixth browser tab simply waits, and
# the whole server stops answering ordinary HTTP too. This is precisely why
# Action Cable does not do it this way -- it hijacks the socket out of Rack and
# runs its own nio4r event loop, so pool threads are never held.
#
# Raise -t to see it move: -t 50 serves 50 cable connections and no more.
require 'punions/ractor_shim'
Punions::RactorShim.install!

root = File.expand_path('../../..', __dir__)
# puma/lib too: -r runs before rubygems would have found puma, and the point of
# this file is to use the submodule checkout rather than an installed gem.
[File.join(root, 'cable/lib'),
 File.join(root, 'puma/lib'),
 File.join(root, "build/#{RUBY_ENGINE}-#{RbConfig::CONFIG['ruby_version']}")].each do |dir|
  $LOAD_PATH.unshift(dir) if File.directory?(dir) && !$LOAD_PATH.include?(dir)
end
require 'punions/websocket'
require 'punions/cable'
require 'puma'
require 'puma/server'

module Punions
  # Boot glue plus the upgrade hook, mirroring PuMaNy::Cable but prepending
  # onto Puma::Server itself.
  module PumaCable
    class << self
      attr_reader :opts

      def setup!
        return @opts if @opts

        broker = Punions::Cable::Broker.start
        Punions::Cable.broker_port = broker
        @opts = {
          path: ENV['PUNIONS_CABLE_PATH'] || Punions::Cable::DEFAULT_PATH,
          ping: (ENV['PUNIONS_CABLE_PING'] || Punions::Cable::DEFAULT_PING_INTERVAL).to_f,
          broker: broker,
          channels: Punions::Cable.finalize!
        }
      end
    end

    module ServerHooks
      def run(...)
        Punions::PumaCable.setup!
        super
      end

      # Same point as the other two backends: the request is parsed, Rack has
      # not seen it. Returning :close ends the connection when the cable
      # session does -- and hands this pool thread back, having held it for the
      # whole session.
      def handle_request(processor, client, requests)
        env = client.env
        opts = Punions::PumaCable.opts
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
end

Puma::Server.prepend(Punions::PumaCable::ServerHooks)
