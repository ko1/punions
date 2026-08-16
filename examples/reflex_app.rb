# frozen_string_literal: true

# 早押し (Reflex): wait for GO, tap first. False starts disqualify you for the
# round. The actor's receive order decides the winner -- same arbitration story
# as whack-a-mole, plus a **persistent all-time best-reaction table in MiniDB**.
#
# MiniDB's top() sorts a numeric field descending, and reaction times want
# ascending, so rows carry the negated value ('neg' => -ms) purely for the
# index. Cheaper than teaching the DB about sort directions.
require 'json'
require_relative 'mini_db'

MDB = MiniDB.start(File.expand_path('data/playground.marshal', __dir__)) unless defined?(MDB)

REFLEX = Ractor.new(name: 'reflex-room') do
  state = :idle # :idle -> :armed (red) -> :go -> :idle
  go_at = nil
  arm_until = nil
  out = {}    # ids disqualified this round
  names = {}  # id => [name, color]
  broker = nil
  rng = Random.new

  bests = -> { MDB.top('reflex_best', 'neg', 5).map { |r| [r['name'], r['ms']] } }
  cast = ->(hash) { Punions::Cable::Broker.broadcast(broker, 'reflex', JSON.generate(hash)) }

  loop do
    msg = Ractor.receive
    case msg[0]
    when :tick # 10 Hz: only job is turning armed into GO at the random moment
      next unless broker && state == :armed

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if now >= arm_until
        state = :go
        go_at = now
        cast.call('t' => 'go')
      end
    when :start
      next unless broker && state == :idle

      state = :armed
      out.clear
      arm_until = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.5 + rng.rand * 2.5
      cast.call('t' => 'armed')
    when :tap
      _, id = msg
      name, color = names[id]
      next unless name

      case state
      when :armed # false start: out for this round, everyone sees it
        unless out.key?(id)
          out[id] = true
          cast.call('t' => 'early', 'name' => name, 'color' => color)
        end
      when :go
        next if out.key?(id)

        # First tap to arrive wins; the actor queue is the referee.
        ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - go_at) * 1000).round
        state = :idle
        MDB.insert('reflex_best', { 'name' => name, 'ms' => ms, 'neg' => -ms })
        MDB.trim('reflex_best', 'neg', 20)
        cast.call('t' => 'winner', 'name' => name, 'color' => color, 'ms' => ms, 'best' => bests.call)
      end
    when :hello
      msg[1].send(JSON.generate('state' => state.to_s, 'best' => bests.call).freeze)
    when :join
      _, id, name, color = msg
      names[id] = [name, color]
    when :leave
      names.delete(msg[1])
    when :broker
      broker = msg[1]
    end
  end
end

Thread.new do
  sleep 0.2 until Punions::Cable.broker_port
  REFLEX.send([:broker, Punions::Cable.broker_port])
  loop do
    REFLEX.send([:tick])
    sleep 0.1
  end
end

class ReflexChannel < Punions::Cable::Channel
  def subscribed
    stream_from 'reflex'
    REFLEX.send([:join, uid, params['name'].to_s[0, 14], params['color'].to_s[0, 20]])
    port = Ractor::Port.new
    REFLEX.send([:hello, port])
    transmit(JSON.parse(port.receive).merge('t' => 'hello'))
  end

  def unsubscribed
    REFLEX.send([:leave, uid])
  end

  def start(_data)
    REFLEX.send([:start])
  end

  def tap(_data)
    REFLEX.send([:tap, uid])
  end

  private

  def uid
    u = params['id'].to_s.gsub(/[^a-zA-Z0-9]/, '')[0, 16]
    u.empty? ? "anon#{object_id}" : u
  end
end
