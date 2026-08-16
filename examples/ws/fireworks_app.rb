# frozen_string_literal: true

# Fireworks: tap anywhere, a firework bursts there on every screen.
#
# The zero-rules crowd game -- a child can play it, and a projector full of an
# audience's taps is the demo. Architecturally it is the **pure broadcast**
# pattern: no room actor, no game state, every tap is an ephemeral event fanned
# out to every subscriber. The only state anywhere is one MiniDB counter (the
# all-time launch count, which survives restarts and produces the milestone
# banners).
#
# Per-connection rate limiting lives in the channel instance -- per-connection
# state needs no shared anything, it is just an ivar in this Ractor.
require_relative 'mini_db'

MDB = MiniDB.start(File.expand_path('data/playground.marshal', __dir__)) unless defined?(MDB)

class FireworksChannel < Punions::Cable::Channel
  MAX_PER_SEC = 12

  def subscribed
    @recent = []
    stream_from 'fireworks'
    transmit('t' => 'hello', 'total' => MDB.get('fireworks:total') || 0)
  end

  def launch(data)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @recent.reject! { |t| now - t > 1.0 }
    return if @recent.size >= MAX_PER_SEC # a firehose tap is silently trimmed

    @recent << now

    x = data['x'].to_f.clamp(0.0, 1.0)
    y = data['y'].to_f.clamp(0.05, 0.85)
    color = data['color'].to_s[0, 20]
    total = MDB.incr('fireworks:total')

    msg = { 't' => 'boom', 'x' => x, 'y' => y, 'color' => color, 'total' => total }
    msg['milestone'] = total if (total % 100).zero?
    broadcast 'fireworks', msg
  end
end
