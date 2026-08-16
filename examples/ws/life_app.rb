# frozen_string_literal: true

# Life: a collaborative Game of Life. Everyone paints cells into the same
# world; the server steps it and everyone watches the same evolution.
#
# The pattern here is **all changes flow through the tick diff**. Painting does
# not broadcast anything by itself -- it just mutates the actor's grid, and the
# next tick's diff (state XOR new state) carries it to every client along with
# whatever the rules did. One code path, no painted-vs-simulated distinction,
# and joiners get a snapshot exactly like Place.
require 'json'

LIFE_W = 160
LIFE_H = 112
LIFE_TICK = 0.125 # 8 Hz

LIFE = Ractor.new(name: 'life') do
  size = LIFE_W * LIFE_H
  grid  = ("\0" * size).b # current, includes paints since last tick
  shown = ("\0" * size).b # what clients currently display
  broker = nil
  rng = Random.new

  step = lambda do |g|
    out = ("\0" * size).b
    y = 0
    while y < LIFE_H
      yu = ((y - 1) % LIFE_H) * LIFE_W
      ym = y * LIFE_W
      yd = ((y + 1) % LIFE_H) * LIFE_W
      x = 0
      while x < LIFE_W
        xl = (x - 1) % LIFE_W
        xr = (x + 1) % LIFE_W
        n = g.getbyte(yu + xl) + g.getbyte(yu + x) + g.getbyte(yu + xr) +
            g.getbyte(ym + xl) +                     g.getbyte(ym + xr) +
            g.getbyte(yd + xl) + g.getbyte(yd + x) + g.getbyte(yd + xr)
        alive = g.getbyte(ym + x) == 1
        out.setbyte(ym + x, 1) if n == 3 || (alive && n == 2)
        x += 1
      end
      y += 1
    end
    out
  end

  loop do
    msg = Ractor.receive
    case msg[0]
    when :tick
      next unless broker

      grid = step.call(grid)
      toggled = []
      i = 0
      while i < size
        toggled << i if grid.getbyte(i) != shown.getbyte(i)
        i += 1
      end
      unless toggled.empty?
        shown = grid.dup
        Punions::Cable::Broker.broadcast(broker, 'life', JSON.generate('t' => 'd', 'i' => toggled))
      end
    when :set
      _, x, y = msg
      if x.is_a?(Integer) && y.is_a?(Integer) &&
         x.between?(0, LIFE_W - 1) && y.between?(0, LIFE_H - 1)
        grid.setbyte(y * LIFE_W + x, 1)
      end
    when :randomize
      (size / 12).times { grid.setbyte(rng.rand(size), 1) }
    when :clear
      grid = ("\0" * size).b
    when :snap
      msg[1].send(shown.dup.freeze)
    when :broker
      broker = msg[1]
    end
  end
end

Thread.new do
  sleep 0.2 until Punions::Cable.broker_port
  LIFE.send([:broker, Punions::Cable.broker_port])
  loop do
    LIFE.send([:tick])
    sleep LIFE_TICK
  end
end

class LifeChannel < Punions::Cable::Channel
  def subscribed
    stream_from 'life'
    port = Ractor::Port.new
    LIFE.send([:snap, port])
    transmit('t' => 'snap', 'w' => LIFE_W, 'h' => LIFE_H, 'px' => [port.receive].pack('m0'))
  end

  def paint(data)
    LIFE.send([:set, data['x'].to_i, data['y'].to_i])
  end

  def randomize(_data)
    LIFE.send([:randomize])
  end

  def clear(_data)
    LIFE.send([:clear])
  end
end
