# Where does time go when a WebSocket message arrives? The frame layer is pure
# Ruby; the question is whether that is the part worth a C extension.
# cable/lib holds the WebSocket layer; build/<abi> holds ws_mask.so if built.
['cable/lib', "build/#{RUBY_ENGINE}-#{RbConfig::CONFIG['ruby_version']}"].each do |d|
  $LOAD_PATH.unshift File.expand_path("../#{d}", __dir__)
end
require 'punions/websocket'
require 'json'
require 'benchmark'
include Punions

def client_frame(payload, key = [0x12, 0x34, 0x56, 0x78].pack('C*'))
  payload = payload.b
  len = payload.bytesize
  head = if len <= 125 then [0x81, 0x80 | len].pack('C2')
         elsif len <= 0xffff then [0x81, 0x80 | 126, len].pack('C2n')
         else [0x81, 0x80 | 127, len].pack('C2Q>') end
  masked = payload.bytes.each_with_index.map { |b, i| b ^ key.getbyte(i & 3) }.pack('C*')
  head + key + masked
end

# A real Cable message: what the arena client sends 30x/second.
cable_msg = JSON.generate(command: 'message',
                          identifier: JSON.generate(channel: 'ArenaChannel', id: 'abc12345'),
                          data: JSON.generate(action: 'input', x: 612.4, y: 388.1))
puts "typical Cable message: #{cable_msg.bytesize} bytes"

N = 200_000
frame = client_frame(cable_msg)

t = Benchmark.realtime do
  parser = WebSocket::Parser.new
  N.times { parser.feed(frame) { |_e| } }
end
per_frame_us = t * 1e6 / N
puts format('  frame parse+unmask : %6.2f us/msg  (%.0f msgs/s)', per_frame_us, N / t)

t2 = Benchmark.realtime { N.times { JSON.parse(cable_msg) } }
puts format('  JSON.parse of it   : %6.2f us/msg  (%.0f msgs/s)', t2 * 1e6 / N, N / t2)

# The inner data field is parsed too (Cable nests JSON in a string)
inner = JSON.parse(cable_msg)['data']
t3 = Benchmark.realtime { N.times { JSON.parse(inner) } }
puts format('  + nested JSON.parse: %6.2f us/msg', t3 * 1e6 / N)

t4 = Benchmark.realtime { N.times { WebSocket::Frame.serialize(1, cable_msg) } }
puts format('  server frame encode: %6.2f us/msg', t4 * 1e6 / N)

puts
puts 'unmask throughput by payload size:'
[64, 256, 1024, 16 * 1024, 256 * 1024].each do |size|
  payload = ('x' * size).b
  key = [0xde, 0xad, 0xbe, 0xef].pack('C*')
  masked = payload.bytes.each_with_index.map { |b, i| b ^ key.getbyte(i & 3) }.pack('C*')
  iters = [2_000_000 / size, 200].max
  tt = Benchmark.realtime { iters.times { WebSocket::Frame.unmask(masked, key) } }
  puts format('  %7d B: %7.2f us  = %6.0f MB/s', size, tt * 1e6 / iters, size * iters / tt / 1e6)
end
