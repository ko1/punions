# frozen_string_literal: true

# Julia-set explorer: the pointer position in the browser is the Julia
# parameter c, and every pointer move re-renders the fractal server-side --
# in that connection's own Ractor.
#
#   bin/punicorn --cable examples/ws/fractal.ru
#   open http://localhost:9292/
#
# This is the demo of the claim Punicorn Cable exists to make: the render is
# pure-Ruby CPU work in the handler, so N browsers exploring at once burn N
# cores, and each keeps its own frame rate. The same app on a classic Action
# Cable stack serializes every render on one GVL.
#
# Wire flow, per client:
#
#   mousemove -> perform("render", {cx, cy, id, color})
#     -> Julia escape-time over a WxH grid (the CPU work)
#     -> transmit  {type:"frame", px: <base64 iteration bytes>, ms: ...}
#     -> broadcast {type:"pointer", id, cx, cy, color} to everyone else
#
# The client keeps exactly one render in flight and always sends the latest c
# (latest-wins coalescing), so the frame rate is a live throughput meter and
# nothing ever queues up behind a slow render.

require_relative 'fractal_app'

DEMO = File.read(File.expand_path('fractal_demo.html', __dir__)).freeze

run Ractor.shareable_lambda { |env|
  case env['PATH_INFO']
  when '/'
    [200, { 'content-type' => 'text/html' }, [DEMO]]
  else
    [404, { 'content-type' => 'text/plain' }, ['not found']]
  end
}
