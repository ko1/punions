# frozen_string_literal: true

# The arena game logic (room Ractor, ticker, channel), separated from the
# rackup file so a combined server (demos.ru) can host several games at once.

require 'json'
require_relative 'mini_db'

# The playground's shared database: one actor, used here for the all-time
# leaderboard, which is what makes records survive server restarts.
MDB = MiniDB.start(File.expand_path('data/playground.marshal', __dir__)) unless defined?(MDB)

WORLD  = 1200.0
TICK   = 0.05    # 20 Hz
FOOD_N = 120
R0     = 12.0    # spawn radius

ROOM = Ractor.new(name: 'arena-room') do
  players = {} # id => mutable state, owned by this Ractor alone
  food = []
  broker = nil
  alltime = []
  rng = Random.new

  spawn_at = -> { [rng.rand * WORLD, rng.rand * WORLD] }

  # One life = one row. Recorded when the life ends (eaten, or the player
  # leaves); the DB actor keeps it across restarts. Fire-and-forget insert,
  # then re-read the top -- FIFO makes the insert visible to the read.
  record = lambda do |p|
    return unless p[:maxr] > R0 * 1.3 || p[:kills].positive?

    MDB.insert('arena_runs',
               { 'name' => p[:name], 'color' => p[:color], 'r' => p[:maxr].round(1),
                 'kills' => p[:kills], 'at' => Process.clock_gettime(Process::CLOCK_REALTIME).to_i })
    MDB.trim('arena_runs', 'r', 200) # leaderboard table, not a log: keep the best 200
    alltime = MDB.top('arena_runs', 'r', 5)
  end

  loop do
    msg = Ractor.receive
    case msg[0]
    when :tick
      next unless broker

      # Move everyone toward their target; bigger is slower.
      players.each_value do |p|
        dx = p[:tx] - p[:x]
        dy = p[:ty] - p[:y]
        d = Math.hypot(dx, dy)
        next if d < 1.0

        speed = 260.0 / (1.0 + p[:r] / 40.0) * TICK
        k = speed / d
        k = 1.0 if k > 1.0
        p[:x] = (p[:x] + dx * k).clamp(0.0, WORLD)
        p[:y] = (p[:y] + dy * k).clamp(0.0, WORLD)
      end

      # Eat food (area-additive growth, so gains taper off).
      players.each_value do |p|
        r2 = p[:r] * p[:r]
        food.reject! do |f|
          if (f[0] - p[:x])**2 + (f[1] - p[:y])**2 < r2
            p[:r] = Math.sqrt(r2 + 30.0)
            p[:maxr] = p[:r] if p[:r] > p[:maxr]
            true
          end
        end
      end
      food << spawn_at.call while food.size < FOOD_N

      # Eat players: clearly bigger and overlapping the smaller one's center.
      ids = players.keys
      ids.each do |ai|
        a = players[ai] or next
        ids.each do |bi|
          next if ai == bi

          b = players[bi] or next
          next unless a[:r] > b[:r] * 1.15
          next unless (a[:x] - b[:x])**2 + (a[:y] - b[:y])**2 < (a[:r] * 0.9)**2

          a[:r] = Math.sqrt(a[:r]**2 + b[:r]**2 / 2.0)
          a[:maxr] = a[:r] if a[:r] > a[:maxr]
          a[:kills] += 1
          record.call(b) # b's life ends here
          b[:x], b[:y] = spawn_at.call
          b[:tx], b[:ty] = b[:x], b[:y]
          b[:r] = R0
          b[:maxr] = R0
          b[:deaths] += 1
        end
      end

      snap = JSON.generate(
        't' => 'snap',
        'p' => players.values.map { |p|
          [p[:id], p[:name], p[:color], p[:x].round(1), p[:y].round(1),
           p[:r].round(1), p[:kills], p[:deaths]]
        },
        'f' => food.map { |f| [f[0].round, f[1].round] },
        'lb' => alltime.map { |r| [r['name'], r['r'], r['kills']] }
      )
      Punions::Cable::Broker.broadcast(broker, 'arena', snap)

    when :input
      _, id, x, y = msg
      if (p = players[id]) && x.finite? && y.finite?
        p[:tx] = x.clamp(0.0, WORLD)
        p[:ty] = y.clamp(0.0, WORLD)
      end

    when :join
      _, id, name, color = msg
      x, y = spawn_at.call
      players[id] = { id: id, name: name, color: color, x: x, y: y,
                      tx: x, ty: y, r: R0, maxr: R0, kills: 0, deaths: 0 }

    when :leave
      if (p = players.delete(msg[1]))
        record.call(p)
      end

    when :broker
      broker = msg[1]
      alltime = MDB.top('arena_runs', 'r', 5)
    end
  end
end

# The room cannot look up the broker itself (Punions::Cable.broker_port lives in the
# main Ractor), so hand it over once the server has started -- and drive the
# clock from here too: one ticker thread for the whole room, not one per
# anything.
Thread.new do
  sleep 0.2 until Punions::Cable.broker_port
  ROOM.send([:broker, Punions::Cable.broker_port])
  loop do
    ROOM.send([:tick])
    sleep TICK
  end
end

class ArenaChannel < Punions::Cable::Channel
  def subscribed
    stream_from 'arena'
    ROOM.send([:join, pid, params['name'].to_s[0, 14], params['color'].to_s[0, 20]])
  end

  def unsubscribed
    ROOM.send([:leave, pid])
  end

  def input(data)
    ROOM.send([:input, pid, data['x'].to_f, data['y'].to_f])
  end

  private

  # Private, so it is not a client-invokable action.
  def pid
    params['id'].to_s[0, 16]
  end
end

