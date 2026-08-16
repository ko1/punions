# frozen_string_literal: true

# Arena: a realtime multiplayer game on Punicorn Punions::Cable.
#
#   bin/punicorn --cable -p 9293 examples/ws/arena.ru
#
# The fractal demo shows per-connection CPU parallelism; this one shows the
# other half of the architecture: **shared game state as a stateful Ractor**.
# Nothing here is a lock or a shared object -- the room is an actor:
#
#   input:    connection Ractor --[:input, id, x, y]--> ROOM   (fan-in)
#   tick:     a main-Ractor thread sends [:tick] at 20 Hz
#   step:     ROOM advances the world, alone, no locks anywhere
#   snapshot: ROOM -> broker -> every subscriber          (fan-out)
#
# Rules: you are a circle. Pointer sets your target. Eat food to grow; a
# player 15% bigger than you eats you (you respawn small). Bigger is slower.

require_relative 'arena_app'

DEMO = File.read(File.expand_path('arena_demo.html', __dir__)).freeze

run Ractor.shareable_lambda { |env|
  case env['PATH_INFO']
  when '/'
    [200, { 'content-type' => 'text/html' }, [DEMO]]
  else
    [404, { 'content-type' => 'text/plain' }, ['not found']]
  end
}
