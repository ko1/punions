# frozen_string_literal: true

# All the Cable demos in one process, selectable from a menu:
#
#   bin/punicorn --cable examples/ws/demos.ru
#
#   /          menu
#   /fractal   Julia explorer  (per-connection CPU parallelism)
#   /arena     realtime game   (shared state as a room Ractor)
#   /cable     the one WebSocket endpoint both use
#
# Combining them costs nothing by construction: every channel class registers
# into the same frozen table at boot, and clients pick theirs by the
# `channel` field of the subscription identifier.

require_relative 'fractal_app'
require_relative 'arena_app'
require_relative 'place_app'
require_relative 'life_app'
require_relative 'chat_app'
require_relative 'polls_app'
require_relative 'fireworks_app'
require_relative 'pong_app'
require_relative 'shooter_app'
require_relative 'mole_app'
require_relative 'reflex_app'
require_relative 'race_app'

FRACTAL_HTML = File.read(File.expand_path('fractal_demo.html', __dir__)).freeze
ARENA_HTML   = File.read(File.expand_path('arena_demo.html', __dir__)).freeze
PLACE_HTML   = File.read(File.expand_path('place_demo.html', __dir__)).freeze
LIFE_HTML    = File.read(File.expand_path('life_demo.html', __dir__)).freeze
CHAT_HTML    = File.read(File.expand_path('chat_demo.html', __dir__)).freeze
POLLS_HTML   = File.read(File.expand_path('polls_demo.html', __dir__)).freeze
FIREWORKS_HTML = File.read(File.expand_path('fireworks_demo.html', __dir__)).freeze
PONG_HTML    = File.read(File.expand_path('pong_demo.html', __dir__)).freeze
SHOOTER_HTML = File.read(File.expand_path('shooter_demo.html', __dir__)).freeze
MOLE_HTML    = File.read(File.expand_path('mole_demo.html', __dir__)).freeze
REFLEX_HTML  = File.read(File.expand_path('reflex_demo.html', __dir__)).freeze
RACE_HTML    = File.read(File.expand_path('race_demo.html', __dir__)).freeze

MENU_HTML = <<~HTML.freeze
  <!doctype html>
  <meta charset="utf-8">
  <title>Punicorn Playground</title>
  <style>
    :root { color-scheme: dark; }
    body {
      font: 15px/1.6 ui-monospace, monospace;
      background: #101014; color: #d8d8e0;
      margin: 0; min-height: 100vh;
      display: grid; place-content: center; gap: 1.2rem; padding: 2rem;
    }
    h1 { font-size: 1.3rem; margin: 0; color: #f0f0f6; }
    h1 small { color: #7a7a88; font-weight: 400; font-size: .85rem; }
    a.card {
      display: block; text-decoration: none; color: inherit;
      border: 1px solid #2c2c34; padding: 1rem 1.2rem; max-width: 34rem;
    }
    a.card:hover { border-color: #6a6a7a; background: #16161c; }
    a.card b { color: #f0f0f6; }
    a.card .what { color: #9a9aa8; }
    a.card .how { color: #6a6a7a; font-size: .85rem; }
  </style>
  <h1>Punicorn Playground <small>— one process, one Ractor per connection</small></h1>
  <a class="card" href="/fireworks">
    <b>花火 Fireworks</b> — tap anywhere<br>
    <span class="what">Every tap bursts on every screen. No rules, no reading,
    no losing — a three-year-old can play it, and a projector full of an
    audience's taps is the show.</span><br>
    <span class="how">demonstrates: pure broadcast fan-out, per-connection rate limits</span>
  </a>
  <a class="card" href="/pong">
    <b>Pong</b> — 1v1 matches<br>
    <span class="what">Hit play, get matched; each match runs in its own freshly
    spawned Ractor, so N games are N parallel simulations.</span><br>
    <span class="how">demonstrates: dynamic rooms — matches spawn Ractors</span>
  </a>
  <a class="card" href="/shooter">
    <b>Shooter</b> — co-op asteroids<br>
    <span class="what">Everyone's ship in one field; rocks split, bullets fly,
    25&nbsp;Hz of real projectile simulation.</span><br>
    <span class="how">demonstrates: fast-tick shared world with entities</span>
  </a>
  <a class="card" href="/mole">
    <b>もぐらたたき</b> — first tap wins<br>
    <span class="what">The same moles on every screen; when two people tap at
    once, the room actor's message order decides — no locks, no tie-breaks.</span><br>
    <span class="how">demonstrates: actor ordering as fair arbitration</span>
  </a>
  <a class="card" href="/reflex">
    <b>早押し</b> — reaction duel<br>
    <span class="what">Wait for green, tap first; false starts disqualify.
    All-time fastest reactions persist in MiniDB.</span><br>
    <span class="how">demonstrates: first-claim-wins + persistent records</span>
  </a>
  <a class="card" href="/race">
    <b>連打レース</b> — button mashing<br>
    <span class="what">First to the flag; the server refuses to believe
    impossible tap rates.</span><br>
    <span class="how">demonstrates: round state machine, server-side rate belief</span>
  </a>
  <a class="card" href="/fractal">
    <b>Fractal</b> — Julia explorer<br>
    <span class="what">Your pointer is the Julia parameter; every frame renders
    server-side in your connection's own Ractor.</span><br>
    <span class="how">demonstrates: per-connection CPU parallelism</span>
  </a>
  <a class="card" href="/arena">
    <b>Arena</b> — eat or be eaten<br>
    <span class="what">A shared world simulated at 20&nbsp;Hz by one room
    Ractor; your connection only relays input and frames.</span><br>
    <span class="how">demonstrates: shared state as an actor, broadcast fan-out</span>
  </a>
  <a class="card" href="/place">
    <b>Place</b> — shared pixel canvas<br>
    <span class="what">Paint together; joiners get a snapshot, edits arrive as
    10&nbsp;Hz coalesced diff batches.</span><br>
    <span class="how">demonstrates: shared document, snapshot + diff</span>
  </a>
  <a class="card" href="/life">
    <b>Life</b> — collaborative Game of Life<br>
    <span class="what">Everyone paints into one world the server steps at
    8&nbsp;Hz; painted and simulated change ride the same tick diff.</span><br>
    <span class="how">demonstrates: server-side shared simulation</span>
  </a>
  <a class="card" href="/polls">
    <b>Polls</b> — live voting<br>
    <span class="what">Create polls, watch bars move live; votes lock for 60&nbsp;s
    (TTL) and everything survives a server restart.</span><br>
    <span class="how">demonstrates: MiniDB — persistence, atomic incr, setnx + TTL</span>
  </a>
  <a class="card" href="/chat">
    <b>Chat</b> — rooms via #hash<br>
    <span class="what">A stream per room, presence notices, and a history actor
    that replays the backlog to joiners.</span><br>
    <span class="how">demonstrates: dynamic streams, history replay</span>
  </a>
HTML

run Ractor.shareable_lambda { |env|
  case env['PATH_INFO']
  when '/'
    [200, { 'content-type' => 'text/html' }, [MENU_HTML]]
  when '/fractal'
    [200, { 'content-type' => 'text/html' }, [FRACTAL_HTML]]
  when '/arena'
    [200, { 'content-type' => 'text/html' }, [ARENA_HTML]]
  when '/place'
    [200, { 'content-type' => 'text/html' }, [PLACE_HTML]]
  when '/life'
    [200, { 'content-type' => 'text/html' }, [LIFE_HTML]]
  when '/chat'
    [200, { 'content-type' => 'text/html' }, [CHAT_HTML]]
  when '/polls'
    [200, { 'content-type' => 'text/html' }, [POLLS_HTML]]
  when '/fireworks'
    [200, { 'content-type' => 'text/html' }, [FIREWORKS_HTML]]
  when '/pong'
    [200, { 'content-type' => 'text/html' }, [PONG_HTML]]
  when '/shooter'
    [200, { 'content-type' => 'text/html' }, [SHOOTER_HTML]]
  when '/mole'
    [200, { 'content-type' => 'text/html' }, [MOLE_HTML]]
  when '/reflex'
    [200, { 'content-type' => 'text/html' }, [REFLEX_HTML]]
  when '/race'
    [200, { 'content-type' => 'text/html' }, [RACE_HTML]]
  else
    [404, { 'content-type' => 'text/plain' }, ['not found']]
  end
}
