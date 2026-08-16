# frozen_string_literal: true

# Whack-a-mole. Moles pop on a shared grid; the first tap gets the point.
#
# The pattern on display is **actor ordering as fair arbitration**: when two
# players tap the same mole in the same instant, whoever's message reaches the
# room actor's queue first wins, deterministically, with no locks and no
# tie-breaking code. The serialization that an actor imposes anyway IS the
# referee.
require 'json'

MOLE_CELLS = 12 # 4 x 3, phone-friendly

MOLE = Ractor.new(name: 'mole-room') do
  moles = {}  # cell => expiry deadline
  scores = {} # id => {name:, color:, score:}
  broker = nil
  rng = Random.new

  top = lambda do
    scores.values.sort_by { |s| -s[:score] }.first(5).map { |s| [s[:name], s[:color], s[:score]] }
  end

  loop do
    msg = Ractor.receive
    case msg[0]
    when :tick # 5 Hz
      next unless broker

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      moles.each do |cell, deadline|
        next if deadline > now

        moles.delete(cell)
        Punions::Cable::Broker.broadcast(broker, 'mole', JSON.generate('t' => 'gone', 'c' => cell))
      end
      if moles.size < 3 && rng.rand < 0.55
        cell = rng.rand(MOLE_CELLS)
        unless moles.key?(cell)
          moles[cell] = now + 1.2 + rng.rand
          Punions::Cable::Broker.broadcast(broker, 'mole', JSON.generate('t' => 'pop', 'c' => cell))
        end
      end
    when :whack
      _, id, cell = msg
      # First :whack to arrive claims the mole; every later one finds it gone.
      next unless moles.delete(cell)

      s = scores[id]
      next unless s

      s[:score] += 1
      Punions::Cable::Broker.broadcast(broker, 'mole', JSON.generate(
        't' => 'hit', 'c' => cell, 'name' => s[:name], 'color' => s[:color], 'top' => top.call
      ))
    when :join
      _, id, name, color = msg
      scores[id] = { name: name, color: color, score: 0 }
    when :leave
      scores.delete(msg[1])
    when :broker
      broker = msg[1]
    end
  end
end

Thread.new do
  sleep 0.2 until Punions::Cable.broker_port
  MOLE.send([:broker, Punions::Cable.broker_port])
  loop do
    MOLE.send([:tick])
    sleep 0.2
  end
end

class MoleChannel < Punions::Cable::Channel
  def subscribed
    stream_from 'mole'
    MOLE.send([:join, uid, params['name'].to_s[0, 14], params['color'].to_s[0, 20]])
  end

  def unsubscribed
    MOLE.send([:leave, uid])
  end

  def whack(data)
    cell = data['c'].to_i
    MOLE.send([:whack, uid, cell]) if cell.between?(0, MOLE_CELLS - 1)
  end

  private

  def uid
    u = params['id'].to_s.gsub(/[^a-zA-Z0-9]/, '')[0, 16]
    u.empty? ? "anon#{object_id}" : u
  end
end
