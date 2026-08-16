# frozen_string_literal: true

# Shooter: co-op asteroids. One shared field, everyone's ship in it, rocks
# drifting through, bullets in flight -- the fast-tick action variant of the
# room-actor pattern (25 Hz with real projectile/collision simulation, where
# arena is 20 Hz of position easing).
require 'json'

SH_W = 1000.0
SH_H = 750.0
SH_TICK = 0.04 # 25 Hz

SHOOTER = Ractor.new(name: 'shooter-room') do
  ships = {}   # id => {x,y,tx,ty,name,color,score,cool}
  bullets = [] # {x,y,vx,vy,life,owner}
  rocks = []   # {x,y,vx,vy,r}
  broker = nil
  rng = Random.new

  spawn_rock = lambda do |size|
    edge = rng.rand(4)
    x, y = case edge
           when 0 then [rng.rand * SH_W, -20.0]
           when 1 then [rng.rand * SH_W, SH_H + 20.0]
           when 2 then [-20.0, rng.rand * SH_H]
           else [SH_W + 20.0, rng.rand * SH_H]
           end
    a = rng.rand * Math::PI * 2
    v = 40.0 + rng.rand * 60.0
    { x: x, y: y, vx: Math.cos(a) * v, vy: Math.sin(a) * v, r: size * 14.0 }
  end

  loop do
    msg = Ractor.receive
    case msg[0]
    when :tick
      next unless broker

      ships.each_value do |s|
        dx = s[:tx] - s[:x]
        dy = s[:ty] - s[:y]
        d = Math.hypot(dx, dy)
        if d > 2
          k = [220.0 * SH_TICK / d, 1.0].min
          s[:x] = (s[:x] + dx * k).clamp(0.0, SH_W)
          s[:y] = (s[:y] + dy * k).clamp(0.0, SH_H)
        end
        s[:cool] -= SH_TICK if s[:cool].positive?
      end

      bullets.each do |b|
        b[:x] += b[:vx] * SH_TICK
        b[:y] += b[:vy] * SH_TICK
        b[:life] -= SH_TICK
      end
      bullets.reject! { |b| b[:life] <= 0 || b[:x].negative? || b[:y].negative? || b[:x] > SH_W || b[:y] > SH_H }

      rocks.each do |r|
        r[:x] += r[:vx] * SH_TICK
        r[:y] += r[:vy] * SH_TICK
      end
      rocks.reject! { |r| r[:x] < -60 || r[:y] < -60 || r[:x] > SH_W + 60 || r[:y] > SH_H + 60 }
      rocks << spawn_rock.call(rng.rand(3) + 1) if rocks.size < 10 && rng.rand < 0.06

      # bullets vs rocks: a big rock splits, a small one dies; shooter scores
      born = []
      rocks.reject! do |r|
        hit = bullets.find { |b| (b[:x] - r[:x])**2 + (b[:y] - r[:y])**2 < r[:r]**2 }
        next false unless hit

        bullets.delete(hit)
        (ships[hit[:owner]] || {})[:score] = (ships.dig(hit[:owner], :score) || 0) + (r[:r] / 14).round
        if r[:r] > 15
          2.times do
            a = rng.rand * Math::PI * 2
            born << { x: r[:x], y: r[:y], vx: Math.cos(a) * 90, vy: Math.sin(a) * 90, r: r[:r] / 2 }
          end
        end
        true
      end
      rocks.concat(born)

      # rocks vs ships: bumped back to the middle, score keeps (co-op, gentle)
      ships.each_value do |s|
        next unless rocks.any? { |r| (s[:x] - r[:x])**2 + (s[:y] - r[:y])**2 < (r[:r] + 10)**2 }

        s[:x] = SH_W / 2
        s[:y] = SH_H / 2
        s[:tx] = s[:x]
        s[:ty] = s[:y]
      end

      Punions::Cable::Broker.broadcast(broker, 'shooter', JSON.generate(
        't' => 's',
        'p' => ships.values.map { |s| [s[:id], s[:name], s[:color], s[:x].round(1), s[:y].round(1), s[:score]] },
        'b' => bullets.map { |b| [b[:x].round, b[:y].round] },
        'r' => rocks.map { |r| [r[:x].round, r[:y].round, r[:r].round] }
      ))
    when :input
      _, id, x, y = msg
      if (s = ships[id]) && x.finite? && y.finite?
        s[:tx] = x.clamp(0.0, SH_W)
        s[:ty] = y.clamp(0.0, SH_H)
      end
    when :fire
      _, id, x, y = msg
      s = ships[id]
      next unless s && s[:cool] <= 0 && x.finite? && y.finite?

      dx = x - s[:x]
      dy = y - s[:y]
      d = Math.hypot(dx, dy)
      next if d < 1

      s[:cool] = 0.18
      bullets << { x: s[:x], y: s[:y], vx: dx / d * 420, vy: dy / d * 420, life: 1.4, owner: id }
    when :join
      _, id, name, color = msg
      ships[id] = { id: id, name: name, color: color, x: SH_W / 2, y: SH_H / 2,
                    tx: SH_W / 2, ty: SH_H / 2, score: 0, cool: 0.0 }
    when :leave
      ships.delete(msg[1])
    when :broker
      broker = msg[1]
    end
  end
end

Thread.new do
  sleep 0.2 until Punions::Cable.broker_port
  SHOOTER.send([:broker, Punions::Cable.broker_port])
  loop do
    SHOOTER.send([:tick])
    sleep SH_TICK
  end
end

class ShooterChannel < Punions::Cable::Channel
  def subscribed
    stream_from 'shooter'
    SHOOTER.send([:join, uid, params['name'].to_s[0, 14], params['color'].to_s[0, 20]])
  end

  def unsubscribed
    SHOOTER.send([:leave, uid])
  end

  def input(data)
    SHOOTER.send([:input, uid, data['x'].to_f, data['y'].to_f])
  end

  def fire(data)
    SHOOTER.send([:fire, uid, data['x'].to_f, data['y'].to_f])
  end

  private

  def uid
    u = params['id'].to_s.gsub(/[^a-zA-Z0-9]/, '')[0, 16]
    u.empty? ? "anon#{object_id}" : u
  end
end
