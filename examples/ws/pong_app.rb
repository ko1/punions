# frozen_string_literal: true

# Pong: 1v1 matches, and the pattern every other game here lacks --
# **rooms created dynamically, one Ractor per match**.
#
# Arena/Life/Place each have ONE room actor: one core of simulation however
# many people join. Here a matchmaker actor pairs waiting players and spawns a
# fresh Ractor per match, so ten simultaneous games are ten simulations running
# in parallel on ten cores. This is the "concurrent action game" shape: the
# parallel unit is the match.
#
#   PongChannel (lobby)     --[:queue, uid]-->   MATCHMAKER
#   MATCHMAKER: two waiting -> Ractor.new(match) -> tells both players their
#               match id + side over their personal streams
#   PongChannel (match)     --[:input]--> MATCHMAKER --> match Ractor
#   match Ractor: 30 Hz physics, broadcasts to "pong:m<id>", reports [:ended]
#
# One ticker thread drives every match through the matchmaker; a match Ractor
# is created for a game and gone when it ends -- churn is per-match, not
# per-frame.
require 'json'

PONG_WIN = 5

MATCHMAKER = Ractor.new(name: 'pong-matchmaker') do
  broker = nil
  queue = []   # uids waiting
  matches = {} # id -> match ractor
  seq = 0

  announce = lambda do
    if broker
      Punions::Cable::Broker.broadcast(broker, 'pong:lobby',
                                        JSON.generate('t' => 'stat', 'matches' => matches.size,
                                                      'waiting' => queue.size))
    end
  end

  loop do
    msg = Ractor.receive
    case msg[0]
    when :tick
      matches.each_value { |m| m.send([:tick]) rescue nil }
    when :queue
      _, uid = msg
      queue << uid unless queue.include?(uid)
      if broker && queue.size >= 2
        a, b = queue.shift(2)
        id = (seq += 1)
        matches[id] = Ractor.new(id, broker, name: "pong-match-#{id}") do |id, broker|
          stream = "pong:m#{id}"
          ball = { x: 0.5, y: 0.5, vx: 0.011, vy: 0.007 }
          pads = { 'a' => { y: 0.5, score: 0 }, 'b' => { y: 0.5, score: 0 } }
          over = false

          serve = lambda do |dir|
            ball[:x] = 0.5
            ball[:y] = 0.5
            ball[:vx] = 0.011 * dir
            ball[:vy] = (rand - 0.5) * 0.02
          end

          finish = lambda do |winner|
            over = true
            Punions::Cable::Broker.broadcast(broker, stream,
                                              JSON.generate('t' => 'over', 'winner' => winner,
                                                            'a' => pads['a'][:score], 'b' => pads['b'][:score]))
            MATCHMAKER.send([:ended, id])
          end

          # Careful: this block is created inside the matchmaker's loop, so any
          # name that also exists there (msg, _) would be captured and make the
          # block un-isolatable. Everything here is deliberately fresh names.
          loop do
            req = Ractor.receive
            case req[0]
            when :tick
              next if over

              ball[:x] += ball[:vx]
              ball[:y] += ball[:vy]
              if ball[:y] <= 0.0 || ball[:y] >= 1.0
                ball[:vy] = -ball[:vy]
                ball[:y] = ball[:y].clamp(0.0, 1.0)
              end
              # paddles at x=0.05 (a) and x=0.95 (b), half-height 0.09
              if ball[:x] <= 0.05 && ball[:vx].negative?
                if (ball[:y] - pads['a'][:y]).abs < 0.1
                  ball[:vx] = -ball[:vx] * 1.04 # rallies speed up
                  ball[:vy] += (ball[:y] - pads['a'][:y]) * 0.05
                else
                  pads['b'][:score] += 1
                  pads['b'][:score] >= PONG_WIN ? finish.call('b') : serve.call(1)
                end
              elsif ball[:x] >= 0.95 && ball[:vx].positive?
                if (ball[:y] - pads['b'][:y]).abs < 0.1
                  ball[:vx] = -ball[:vx] * 1.04
                  ball[:vy] += (ball[:y] - pads['b'][:y]) * 0.05
                else
                  pads['a'][:score] += 1
                  pads['a'][:score] >= PONG_WIN ? finish.call('a') : serve.call(-1)
                end
              end
              next if over

              Punions::Cable::Broker.broadcast(broker, stream, JSON.generate(
                't' => 's', 'bx' => ball[:x].round(3), 'by' => ball[:y].round(3),
                'ay' => pads['a'][:y].round(3), 'by2' => pads['b'][:y].round(3),
                'sa' => pads['a'][:score], 'sb' => pads['b'][:score]
              ))
            when :input
              side = req[1]
              y = req[2]
              pads[side][:y] = y.clamp(0.0, 1.0) if pads.key?(side) && y.finite?
            when :abort
              finish.call(req[1] == 'a' ? 'b' : 'a') unless over # leaver forfeits
              break
            end
            break if over
          end
        end

        [[a, 'a', b], [b, 'b', a]].each do |uid_, side, opp|
          Punions::Cable::Broker.broadcast(broker, "pong:u:#{uid_}",
                                            JSON.generate('t' => 'matched', 'm' => id,
                                                          'side' => side, 'vs' => opp))
        end
      end
      announce.call
    when :input
      _, id, side, y = msg
      matches[id]&.send([:input, side, y]) rescue nil
    when :abort
      _, id, side = msg
      matches[id]&.send([:abort, side]) rescue nil
    when :leave_queue
      queue.delete(msg[1])
      announce.call
    when :ended
      matches.delete(msg[1])
      announce.call
    when :stat
      msg[1].send([matches.size, queue.size])
    when :broker
      broker = msg[1]
    end
  end
end

Thread.new do
  sleep 0.2 until Punions::Cable.broker_port
  MATCHMAKER.send([:broker, Punions::Cable.broker_port])
  loop do
    MATCHMAKER.send([:tick])
    sleep 1 / 30.0
  end
end

class PongChannel < Punions::Cable::Channel
  def subscribed
    if match_id
      stream_from "pong:m#{match_id}"
    else
      stream_from 'pong:lobby'
      stream_from "pong:u:#{uid}"
      port = Ractor::Port.new
      MATCHMAKER.send([:stat, port])
      matches, waiting = port.receive
      transmit('t' => 'stat', 'matches' => matches, 'waiting' => waiting)
    end
  end

  def unsubscribed
    if match_id
      MATCHMAKER.send([:abort, match_id, side])
    else
      MATCHMAKER.send([:leave_queue, uid])
    end
  end

  def play(_data)
    MATCHMAKER.send([:queue, uid]) unless match_id
  end

  def input(data)
    MATCHMAKER.send([:input, match_id, side, data['y'].to_f]) if match_id
  end

  private

  def match_id
    v = params['match'].to_i
    v.positive? ? v : nil
  end

  def side
    params['side'] == 'b' ? 'b' : 'a'
  end

  def uid
    u = params['id'].to_s.gsub(/[^a-zA-Z0-9]/, '')[0, 16]
    u.empty? ? "anon#{object_id}" : u
  end
end
