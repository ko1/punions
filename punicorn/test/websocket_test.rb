# frozen_string_literal: true

# Unit tests for the WebSocket layer: no server, no sockets. Client frames are
# built by the same masking helper the integration tests use, so the masking
# code is exercised from both directions.
$LOAD_PATH.unshift File.expand_path('../../cable/lib', __dir__)
$LOAD_PATH.unshift File.expand_path("../../build/#{RUBY_ENGINE}-#{RbConfig::CONFIG['ruby_version']}", __dir__)
require 'punions/websocket'

include Punions # rubocop:disable Style/MixinUsage

$failures = 0

def check(name)
  result = yield
  ok, detail = result
  puts "  #{ok ? 'ok  ' : 'FAIL'} #{name}#{detail ? "  (#{detail})" : ''}"
  $failures += 1 unless ok
rescue StandardError => e
  puts "  FAIL #{name}  #{e.class}: #{e.message}"
  $failures += 1
end

# A masked client frame, built by hand (the implementation only builds server
# frames, deliberately).
def client_frame(opcode, payload, fin: true, key: [0x12, 0x34, 0x56, 0x78].pack('C*'))
  payload = payload.b
  len = payload.bytesize
  head =
    if len <= 125
      [(fin ? 0x80 : 0) | opcode, 0x80 | len].pack('C2')
    elsif len <= 0xffff
      [(fin ? 0x80 : 0) | opcode, 0x80 | 126, len].pack('C2n')
    else
      [(fin ? 0x80 : 0) | opcode, 0x80 | 127, len].pack('C2Q>')
    end
  masked = payload.bytes.each_with_index.map { |b, i| b ^ key.getbyte(i & 3) }.pack('C*')
  head + key + masked
end

def parse_all(*chunks)
  parser = WebSocket::Parser.new
  events = []
  chunks.each { |c| parser.feed(c) { |e| events << e } }
  events
end

puts 'WebSocket unit tests'

check 'text frame roundtrip' do
  events = parse_all(client_frame(1, 'hello'))
  [events == [[:text, 'hello']], events.inspect]
end

check 'frame split across arbitrary read boundaries' do
  raw = client_frame(1, 'split me')
  events = parse_all(*raw.each_char.to_a) # one byte at a time
  [events == [[:text, 'split me']], events.inspect]
end

check 'several frames in one read' do
  events = parse_all(client_frame(1, 'a') + client_frame(1, 'b') + client_frame(9, 'p'))
  [events == [[:text, 'a'], [:text, 'b'], [:ping, 'p']], events.inspect]
end

check '16-bit and 64-bit payload lengths' do
  mid = 'x' * 300
  big = 'y' * 70_000
  events = parse_all(client_frame(1, mid), client_frame(2, big))
  [events[0] == [:text, mid] && events[1][0] == :binary && events[1][1].bytesize == 70_000,
   "lens #{events.map { |e| e[1].bytesize }.inspect}"]
end

check 'fragmented message is reassembled' do
  events = parse_all(client_frame(1, 'foo', fin: false),
                     client_frame(0, 'bar', fin: false),
                     client_frame(0, 'baz'))
  [events == [[:text, 'foobarbaz']], events.inspect]
end

check 'control frame interleaved inside fragments' do
  events = parse_all(client_frame(1, 'a', fin: false),
                     client_frame(9, 'ping!'),
                     client_frame(0, 'b'))
  [events == [[:ping, 'ping!'], [:text, 'ab']], events.inspect]
end

check 'close frame carries code and reason' do
  events = parse_all(client_frame(8, [1001].pack('n') + 'bye'))
  [events == [[:close, 1001, 'bye']], events.inspect]
end

check 'close frame without payload yields 1005' do
  events = parse_all(client_frame(8, ''))
  [events == [[:close, 1005, '']], events.inspect]
end

check 'unmasked client frame is a protocol error' do
  raw = WebSocket::Frame.serialize(1, 'nope') # server-style = unmasked
  begin
    parse_all(raw)
    [false, 'no error raised']
  rescue WebSocket::ProtocolError => e
    [true, e.message]
  end
end

check 'fragmented control frame is a protocol error' do
  begin
    parse_all(client_frame(9, 'x', fin: false))
    [false, 'no error raised']
  rescue WebSocket::ProtocolError => e
    [true, e.message]
  end
end

check 'invalid UTF-8 text is 1007' do
  begin
    parse_all(client_frame(1, "\xff\xfe".b))
    [false, 'no error raised']
  rescue WebSocket::ProtocolError => e
    [e.code == 1007, "code #{e.code}"]
  end
end

check 'oversized message is 1009' do
  parser = WebSocket::Parser.new(max_message: 100)
  begin
    parser.feed(client_frame(1, 'z' * 101)) { |_| }
    [false, 'no error raised']
  rescue WebSocket::ProtocolError => e
    [e.code == 1009, "code #{e.code}"]
  end
end

check 'server frame serializes with FIN and no mask' do
  raw = WebSocket::Frame.serialize(1, 'hi')
  [raw.bytes == [0x81, 0x02, 'h'.ord, 'i'.ord], raw.unpack1('H*')]
end

check 'unmask word path matches byte path' do
  key = [0xde, 0xad, 0xbe, 0xef].pack('C*')
  data = (0..255).to_a.pack('C*') * 3 + 'tail'.b # length not divisible by 4
  slow = data.bytes.each_with_index.map { |b, i| b ^ key.getbyte(i & 3) }.pack('C*')
  [WebSocket::Frame.unmask(slow, key) == data, 'word/byte mismatch']
end

puts $failures.zero? ? "\nall checks passed" : "\n#{$failures} check(s) failed"
exit($failures.zero? ? 0 : 1)
