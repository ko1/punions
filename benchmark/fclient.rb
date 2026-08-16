# One fractal client: subscribe, render N frames back-to-back, report timings.
require 'socket'; require 'json'
port, frames, tag = Integer(ARGV[0]), Integer(ARGV[1]), ARGV[2]
s = TCPSocket.new(ENV['FHOST'] || '192.168.2.76', port); s.sync = true
s << "GET /cable HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
h = +''; h << s.readpartial(1) until h.end_with?("\r\n\r\n")
send = ->(payload) {
  key = Random.bytes(4)
  masked = payload.b.bytes.each_with_index.map { |b, i| b ^ key.getbyte(i & 3) }.pack('C*')
  s << ([0x81, 0x80 | 126, payload.bytesize].pack('C2n') + key + masked)
}
buf = +''.b
frame_json = -> {
  loop do
    if buf.bytesize >= 2
      len = buf.getbyte(1) & 0x7f; off = 2
      if len == 126 && buf.bytesize >= 4 then len = buf.byteslice(2, 2).unpack1('n'); off = 4
      elsif len == 127 && buf.bytesize >= 10 then len = buf.byteslice(2, 8).unpack1('Q>'); off = 10 end
      if buf.bytesize >= off + len
        payload = buf.byteslice(off, len)
        buf.replace(buf.byteslice(off + len, buf.bytesize) || ''.b)
        m = JSON.parse(payload) rescue nil
        next unless m
        msg = m['message']
        break msg if msg.is_a?(Hash) && msg['type'] == 'frame'
        next
      end
    end
    break nil unless s.wait_readable(20)
    d = s.read_nonblock(1_000_000, exception: false)
    break nil unless d.is_a?(String)
    buf << d
  end
}
ident = JSON.generate(channel: 'JuliaChannel')
send.(JSON.generate(command: 'subscribe', identifier: ident))
ms = []
t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
frames.times do |i|
  send.(JSON.generate(command: 'message', identifier: ident,
                      data: JSON.generate(action: 'render', cx: -0.79 + i * 0.001, cy: 0.15, zoom: 4.0)))
  f = frame_json.() or abort "#{tag}: no frame"
  ms << f['ms']
end
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
printf("  %-4s %d frames in %.2fs = %4.1f fps, server ms: %s\n", tag, frames, wall, frames / wall, ms.map { |v| v.round }.join(' '))
