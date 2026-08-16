# cable/lib holds the WebSocket layer; build/<abi> holds ws_mask.so if built.
['cable/lib', "build/#{RUBY_ENGINE}-#{RbConfig::CONFIG['ruby_version']}"].each do |d|
  $LOAD_PATH.unshift File.expand_path("../#{d}", __dir__)
end
require 'punions/websocket'
require 'json'
require 'benchmark'
include Punions
KEY = [0xde, 0xad, 0xbe, 0xef].pack('C*')

def m_word64(payload, key)
  len = payload.bytesize
  return payload if len < 8
  words = len / 8
  k = (key * 2).unpack1('Q>')
  data = payload.unpack("Q>#{words}")
  i = 0
  while i < words
    data[i] ^= k
    i += 1
  end
  out = data.pack("Q>#{words}")
  rem = len - words * 8
  if rem > 0
    kb = key.bytes
    payload.byteslice(words * 8, rem).bytes.each_with_index { |b, j| out << (b ^ kb[j & 3]).chr }
  end
  out
end

msg = JSON.generate(command: 'message',
                    identifier: JSON.generate(channel: 'ArenaChannel', id: 'abc12345'),
                    data: JSON.generate(action: 'input', x: 612.4, y: 388.1))
masked = msg.b.bytes.each_with_index.map { |b, i| b ^ KEY.getbyte(i & 3) }.pack('C*')
N = 300_000
# Frame.unmask dispatches to the C extension when it is loaded, so label the
# row by what it actually ran rather than by the Ruby strategy it falls back to
# -- reading "word32 0.14us" next to "word64 5.29us" invites the conclusion that
# word32 is 38x word64, when the real comparison is C against Ruby.
shipped = WebSocket::Frame::NATIVE ? 'ws_mask.so' : 'word32(ruby)'
t32 = Benchmark.realtime { N.times { WebSocket::Frame.unmask(masked, KEY) } }
t64 = Benchmark.realtime { N.times { m_word64(masked, KEY) } }
raise 'mismatch' unless m_word64(masked, KEY) == WebSocket::Frame.unmask(masked, KEY)
puts format('143B unmask: %s %.2fus, word64(ruby) %.2fus',
            shipped, t32 * 1e6 / N, t64 * 1e6 / N)

# End-to-end: the whole server-side path for one client message, minus sockets.
# Parse frame -> JSON -> nested JSON -> dispatch decision -> reply frame.
frame = ([0x81, 0x80 | 126, masked.bytesize].pack('C2n') + KEY + masked)
reply = JSON.generate('identifier' => 'x', 'message' => { 't' => 'ok' })
te = Benchmark.realtime do
  parser = WebSocket::Parser.new
  N.times do
    parser.feed(frame) do |ev|
      m = JSON.parse(ev[1])
      JSON.parse(m['data'])
      WebSocket::Frame.serialize(1, reply)
    end
  end
end
puts format('full per-message path: %.2fus  (%.0f msg/s per core)', te * 1e6 / N, N / te)
