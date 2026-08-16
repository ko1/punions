# frozen_string_literal: true

# Place: a shared pixel canvas (the r/place shape).
#
# The architectural pattern this one demonstrates is **snapshot + coalesced
# diffs** -- the standard way to join a live shared document:
#
#   join:  ask the actor for the full grid (request/response over a Port),
#          transmit it to the new client alone
#   edit:  [:set, x, y, color] to the actor
#   flush: a 10 Hz ticker tells the actor to broadcast everything that changed
#          since the last flush, as one batch -- N rapid paints become one
#          message, so broadcast traffic is bounded by the flush rate, not by
#          how fast people can drag
require 'json'

PLACE_W = 128
PLACE_H = 96
PLACE_COLORS = 16

PLACE = Ractor.new(name: 'place') do
  grid = ("\0" * (PLACE_W * PLACE_H)).b
  dirty = {}
  broker = nil

  loop do
    msg = Ractor.receive
    case msg[0]
    when :set
      _, x, y, c = msg
      if x.is_a?(Integer) && y.is_a?(Integer) && c.is_a?(Integer) &&
         x.between?(0, PLACE_W - 1) && y.between?(0, PLACE_H - 1) && c.between?(0, PLACE_COLORS - 1)
        idx = y * PLACE_W + x
        if grid.getbyte(idx) != c
          grid.setbyte(idx, c)
          dirty[idx] = c
        end
      end
    when :flush
      if broker && !dirty.empty?
        batch = JSON.generate('t' => 'px', 'd' => dirty.to_a)
        dirty = {}
        Punions::Cable::Broker.broadcast(broker, 'place', batch)
      end
    when :snap
      # A frozen copy is shareable, so handing it back copies nothing.
      msg[1].send(grid.dup.freeze)
    when :broker
      broker = msg[1]
    end
  end
end

Thread.new do
  sleep 0.2 until Punions::Cable.broker_port
  PLACE.send([:broker, Punions::Cable.broker_port])
  loop do
    PLACE.send([:flush])
    sleep 0.1
  end
end

class PlaceChannel < Punions::Cable::Channel
  def subscribed
    stream_from 'place'
    port = Ractor::Port.new
    PLACE.send([:snap, port])
    grid = port.receive
    transmit('t' => 'snap', 'w' => PLACE_W, 'h' => PLACE_H, 'px' => [grid].pack('m0'))
  end

  def put(data)
    PLACE.send([:set, data['x'].to_i, data['y'].to_i, data['c'].to_i])
  end
end
