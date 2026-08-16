# frozen_string_literal: true

# 連打レース (Tap race): mash the button, first to the flag wins. The crowd
# game with rounds -- a state machine in the room actor
# (waiting -> countdown -> racing -> finished -> waiting), which is the shape
# quiz shows and party games all share.
#
# Tap counting is rate-capped inside the actor (a client can lie about its
# tap rate; the server just refuses to believe more than MAX_TAPS_PER_TICK).
require 'json'

RACE_GOAL = 60
RACE_TICK = 0.1 # 10 Hz

RACE = Ractor.new(name: 'race-room') do
  state = :waiting
  players = {} # id => {name:, color:, pos:, taps_this_tick:}
  countdown = 0
  broker = nil
  max_taps_per_tick = 3 # ~30 taps/s believed at most; humans peak ~12

  cast = ->(hash) { Punions::Cable::Broker.broadcast(broker, 'race', JSON.generate(hash)) }
  roster = -> { players.values.map { |p| [p[:name], p[:color], p[:pos]] } }

  loop do
    msg = Ractor.receive
    case msg[0]
    when :tick
      next unless broker

      case state
      when :countdown
        countdown -= RACE_TICK
        if countdown <= 0
          state = :racing
          cast.call('t' => 'go')
        end
      when :racing
        moved = false
        players.each_value do |p|
          n = [p[:taps_this_tick], max_taps_per_tick].min
          p[:taps_this_tick] = 0
          next if n.zero?

          p[:pos] += n
          moved = true
        end
        cast.call('t' => 'pos', 'p' => roster.call) if moved
        if (winner = players.values.find { |p| p[:pos] >= RACE_GOAL })
          state = :finished
          countdown = 4.0
          cast.call('t' => 'finish', 'name' => winner[:name], 'color' => winner[:color])
        end
      when :finished
        countdown -= RACE_TICK
        if countdown <= 0
          state = :waiting
          players.each_value { |p| p[:pos] = 0 }
          cast.call('t' => 'reset', 'p' => roster.call)
        end
      end
    when :start
      next unless state == :waiting && players.size >= 2

      state = :countdown
      countdown = 3.0
      players.each_value { |p| p[:pos] = 0 }
      cast.call('t' => 'countdown', 'secs' => 3, 'p' => roster.call)
    when :tap
      if state == :racing && (p = players[msg[1]])
        p[:taps_this_tick] += 1
      end
    when :join
      _, id, name, color = msg
      players[id] = { name: name, color: color, pos: 0, taps_this_tick: 0 }
      cast.call('t' => 'pos', 'p' => roster.call) if broker
    when :leave
      players.delete(msg[1])
      cast.call('t' => 'pos', 'p' => roster.call) if broker
    when :hello
      msg[1].send(JSON.generate('state' => state.to_s, 'p' => roster.call).freeze)
    when :broker
      broker = msg[1]
    end
  end
end

Thread.new do
  sleep 0.2 until Punions::Cable.broker_port
  RACE.send([:broker, Punions::Cable.broker_port])
  loop do
    RACE.send([:tick])
    sleep RACE_TICK
  end
end

class RaceChannel < Punions::Cable::Channel
  def subscribed
    stream_from 'race'
    RACE.send([:join, uid, params['name'].to_s[0, 14], params['color'].to_s[0, 20]])
    port = Ractor::Port.new
    RACE.send([:hello, port])
    transmit(JSON.parse(port.receive).merge('t' => 'hello'))
  end

  def unsubscribed
    RACE.send([:leave, uid])
  end

  def start(_data)
    RACE.send([:start])
  end

  def tap(_data)
    RACE.send([:tap, uid])
  end

  private

  def uid
    u = params['id'].to_s.gsub(/[^a-zA-Z0-9]/, '')[0, 16]
    u.empty? ? "anon#{object_id}" : u
  end
end
