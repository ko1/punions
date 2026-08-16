# frozen_string_literal: true

# The fractal game logic, separated from the rackup file so a combined server
# (demos.ru) can load several games into one process -- their channels all
# share the one /cable endpoint.

class JuliaChannel < Punions::Cable::Channel
  W = 192
  H = 192
  MAX_ITER = 96
  SCALE = 3.2 # rendered region: [-1.6, 1.6] on both axes

  def subscribed
    stream_from 'fractal:pointers'
  end

  def render(data)
    cx = clamp(data['cx'].to_f)
    cy = clamp(data['cy'].to_f)
    zoom = data['zoom'].to_f
    zoom = 1.0 unless zoom.finite? && zoom >= 1.0
    zoom = zoom.clamp(1.0, 1e12)

    # View center in the z-plane: zooming means zooming toward a point the
    # user picked (the structure lives on the boundary, not at the origin).
    jx = view_clamp(data['jx'].to_f)
    jy = view_clamp(data['jy'].to_f)

    # Deeper zoom needs more iterations to resolve the boundary -- which also
    # means deeper zoom is heavier CPU, exactly what this demo wants to show.
    max_iter = (MAX_ITER + Math.log2(zoom) * 40).round.clamp(MAX_ITER, 512)

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    px = julia(cx, cy, jx, jy, zoom, max_iter)
    ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round(1)

    transmit('type' => 'frame', 'w' => W, 'h' => H, 'max' => max_iter,
             'ms' => ms, 'px' => [px].pack('m0'))

    # Presence: this client's c, drawn as a dot on everyone else's parameter
    # map. Rides the render rate (~frame rate), so no separate throttle.
    if data['id']
      broadcast 'fractal:pointers',
                { 'type' => 'pointer', 'id' => data['id'].to_s[0, 16],
                  'color' => data['color'].to_s[0, 16], 'cx' => cx, 'cy' => cy }
    end
  end

  private

  def clamp(v)
    v.nan? ? 0.0 : v.clamp(-2.0, 2.0)
  end

  def view_clamp(v)
    v.finite? ? v.clamp(-4.0, 4.0) : 0.0
  end

  # Escape-time iteration counts, one byte per pixel, 0..255. Plain while
  # loops on purpose: this is the CPU work the demo exists to parallelize,
  # and blocks would spend half the time in block dispatch.
  def julia(cx, cy, jx, jy, zoom, max_iter)
    scale = SCALE / zoom
    buf = ("\0" * (W * H)).b
    idx = 0
    y = 0
    while y < H
      zy0 = jy + y * (scale / H) - (scale / 2)
      x = 0
      while x < W
        zx = jx + x * (scale / W) - (scale / 2)
        zy = zy0
        i = 0
        while i < max_iter
          zx2 = zx * zx
          zy2 = zy * zy
          break if zx2 + zy2 > 4.0

          zy = 2.0 * zx * zy + cy
          zx = zx2 - zy2 + cx
          i += 1
        end
        # Cycling palette, not linear: linear compresses to mush once max_iter
        # grows at depth. Interior stays 255 (black); escaped bands repeat, so
        # there is contrast at every zoom level.
        buf.setbyte(idx, i >= max_iter ? 255 : (i * 6) % 255)
        idx += 1
        x += 1
      end
      y += 1
    end
    buf
  end
end
