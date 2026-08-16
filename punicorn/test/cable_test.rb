# frozen_string_literal: true

# Cable integration: a real server, a hand-rolled WebSocket client, the wire
# protocol end to end. Starts its own server on examples/ws/cable.ru with a 1s
# heartbeat so the ping test does not stall the suite.
#
#   ruby test/cable_test.rb

require 'socket'
require 'json'
require 'digest/sha1'

ROOT = File.expand_path('../..', __dir__)
RUBY = RbConfig.ruby
PORT = Integer(ENV.fetch('PORT', 9940))
GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

$failures = 0

def check(name)
  ok, detail = yield
  puts "  #{ok ? 'ok  ' : 'FAIL'} #{name}#{detail ? "  (#{detail})" : ''}"
  $failures += 1 unless ok
rescue StandardError => e
  puts "  FAIL #{name}  #{e.class}: #{e.message}"
  $failures += 1
end

# --- minimal WebSocket client ------------------------------------------------

class WSClient
  attr_reader :handshake_response

  def initialize(port, path: '/cable', protocol: 'actioncable-v1-json', key: 'dGhlIHNhbXBsZSBub25jZQ==')
    @sock = TCPSocket.new('127.0.0.1', port)
    @sock.sync = true
    @key = key
    req = +"GET #{path} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
           "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n"
    req << "Sec-WebSocket-Protocol: #{protocol}\r\n" if protocol
    req << "\r\n"
    @sock << req
    @handshake_response = +''
    @handshake_response << @sock.readpartial(1) until @handshake_response.end_with?("\r\n\r\n")
    @buf = +''.b
  end

  def expected_accept
    [Digest::SHA1.digest(@key + GUID)].pack('m0')
  end

  # Client frames must be masked; the server rejects them otherwise.
  def send_frame(opcode, payload = '')
    payload = payload.b
    key = Random.bytes(4)
    len = payload.bytesize
    head =
      if len <= 125 then [0x80 | opcode, 0x80 | len].pack('C2')
      elsif len <= 0xffff then [0x80 | opcode, 0x80 | 126, len].pack('C2n')
      else [0x80 | opcode, 0x80 | 127, len].pack('C2Q>')
      end
    masked = payload.bytes.each_with_index.map { |b, i| b ^ key.getbyte(i & 3) }.pack('C*')
    @sock << (head + key + masked)
  end

  def send_json(hash)
    send_frame(1, JSON.generate(hash))
  end

  # One server frame: [opcode, payload], or nil on timeout/EOF.
  def read_frame(timeout = 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      if @buf.bytesize >= 2
        b0 = @buf.getbyte(0)
        len = @buf.getbyte(1) & 0x7f
        offset = 2
        if len == 126
          len = @buf.byteslice(2, 2).unpack1('n') if @buf.bytesize >= 4
          offset = 4
        elsif len == 127
          len = @buf.byteslice(2, 8).unpack1('Q>') if @buf.bytesize >= 10
          offset = 10
        end
        if @buf.bytesize >= offset + len
          payload = @buf.byteslice(offset, len)
          @buf = @buf.byteslice(offset + len, @buf.bytesize) || +''.b
          return [b0 & 0x0f, payload]
        end
      end
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return nil if remaining <= 0 || !@sock.wait_readable(remaining)

      data = @sock.read_nonblock(16_384, exception: false)
      return nil if data.nil? || data == :wait_readable

      @buf << data
    end
  rescue EOFError, IOError, Errno::ECONNRESET
    nil
  end

  # Next JSON text message satisfying the predicate; heartbeat pings are
  # skipped unless the predicate wants them.
  def read_json(timeout = 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return nil if remaining <= 0

      frame = read_frame(remaining)
      return nil unless frame

      next unless frame[0] == 1

      msg = JSON.parse(frame[1])
      return msg if yield(msg)
    end
  end

  def close
    @sock.close rescue nil
  end
end

def start_server(port)
  pid = Process.spawn(RUBY, 'punicorn/bin/punicorn', '-q', '--cable', '--cable-ping', '1',
                      '-p', port.to_s, 'examples/ws/cable.ru',
                      chdir: ROOT, pgroup: true, out: '/dev/null', err: '/dev/null')
  120.times do
    break if (TCPSocket.new('127.0.0.1', port).close rescue nil)

    sleep 0.25
  end
  pid
end

def stop(pid)
  Process.kill('-KILL', Process.getpgid(pid))
  Process.waitpid(pid)
rescue Errno::ESRCH, Errno::ECHILD
  nil
end

IDENT_ECHO = JSON.generate(channel: 'EchoChannel')
IDENT_CHAT = JSON.generate(channel: 'ChatChannel', room: 'testroom')

def subscribe(client, identifier)
  client.send_json(command: 'subscribe', identifier: identifier)
  client.read_json { |m| m['type'] =~ /subscription/ }
end

puts "Punicorn Cable integration on 127.0.0.1:#{PORT}"
pid = start_server(PORT)

begin
  check 'handshake: 101 with correct accept and subprotocol' do
    c = WSClient.new(PORT)
    r = c.handshake_response
    ok = r.start_with?('HTTP/1.1 101') &&
         r.include?("Sec-WebSocket-Accept: #{c.expected_accept}") &&
         r.include?('Sec-WebSocket-Protocol: actioncable-v1-json')
    c.close
    [ok, r.lines.first.strip]
  end

  check 'welcome arrives first' do
    c = WSClient.new(PORT)
    msg = c.read_json { |m| m['type'] == 'welcome' }
    c.close
    [!msg.nil?, msg.inspect]
  end

  check 'subscribe is confirmed' do
    c = WSClient.new(PORT)
    msg = subscribe(c, IDENT_ECHO)
    c.close
    [msg && msg['type'] == 'confirm_subscription' && msg['identifier'] == IDENT_ECHO, msg.inspect]
  end

  check 'unknown channel is rejected' do
    c = WSClient.new(PORT)
    msg = subscribe(c, JSON.generate(channel: 'NoSuchChannel'))
    c.close
    [msg && msg['type'] == 'reject_subscription', msg.inspect]
  end

  check 'Channel#reject rejects the subscription' do
    c = WSClient.new(PORT)
    msg = subscribe(c, JSON.generate(channel: 'PrivateChannel'))
    c.close
    [msg && msg['type'] == 'reject_subscription', msg.inspect]
  end

  check 'perform dispatches to the action and transmit answers' do
    c = WSClient.new(PORT)
    subscribe(c, IDENT_ECHO)
    c.send_json(command: 'message', identifier: IDENT_ECHO,
                data: JSON.generate(action: 'echo', body: 'ping!'))
    msg = c.read_json { |m| m['message'].is_a?(Hash) }
    c.close
    [msg && msg['message']['body'] == 'ping!' && msg['identifier'] == IDENT_ECHO, msg.inspect]
  end

  check 'lifecycle methods are not client-invokable' do
    c = WSClient.new(PORT)
    subscribe(c, IDENT_ECHO)
    c.send_json(command: 'message', identifier: IDENT_ECHO,
                data: JSON.generate(action: 'unsubscribed'))
    c.send_json(command: 'message', identifier: IDENT_ECHO,
                data: JSON.generate(action: 'echo', body: 'still here'))
    msg = c.read_json { |m| m['message'].is_a?(Hash) }
    c.close
    [msg && msg['message']['body'] == 'still here', msg.inspect]
  end

  check 'broadcast reaches every subscriber of the stream' do
    a = WSClient.new(PORT)
    b = WSClient.new(PORT)
    subscribe(a, IDENT_CHAT)
    subscribe(b, IDENT_CHAT)
    a.send_json(command: 'message', identifier: IDENT_CHAT,
                data: JSON.generate(action: 'speak', body: 'hello room'))
    got_a = a.read_json { |m| m['message'].is_a?(Hash) }
    got_b = b.read_json { |m| m['message'].is_a?(Hash) }
    a.close
    b.close
    [got_a && got_b && [got_a, got_b].all? { |m| m['message']['body'] == 'hello room' },
     "a=#{got_a&.dig('message')} b=#{got_b&.dig('message')}"]
  end

  check 'unsubscribe stops delivery' do
    a = WSClient.new(PORT)
    b = WSClient.new(PORT)
    subscribe(a, IDENT_CHAT)
    subscribe(b, IDENT_CHAT)
    b.send_json(command: 'unsubscribe', identifier: IDENT_CHAT)
    sleep 0.3 # let the unsubscribe land before the broadcast
    a.send_json(command: 'message', identifier: IDENT_CHAT,
                data: JSON.generate(action: 'speak', body: 'after'))
    got_a = a.read_json { |m| m['message'].is_a?(Hash) }
    got_b = b.read_json(1) { |m| m['message'].is_a?(Hash) }
    a.close
    b.close
    [got_a && got_b.nil?, "a=#{got_a&.dig('message')} b=#{got_b.inspect}"]
  end

  check 'heartbeat ping arrives' do
    c = WSClient.new(PORT)
    msg = c.read_json(3) { |m| m['type'] == 'ping' }
    c.close
    [msg && msg['message'].is_a?(Integer), msg.inspect]
  end

  check 'WebSocket ping is answered with pong' do
    c = WSClient.new(PORT)
    c.read_json { |m| m['type'] == 'welcome' }
    c.send_frame(9, 'marco')
    frame = nil
    5.times do
      frame = c.read_frame(2)
      break if frame && frame[0] == 0xa

      frame = nil
    end
    c.close
    [frame && frame[1] == 'marco', frame.inspect]
  end

  check 'close frame is answered with close' do
    c = WSClient.new(PORT)
    c.read_json { |m| m['type'] == 'welcome' }
    c.send_frame(8, [1000].pack('n'))
    frame = c.read_frame(2)
    c.close
    [frame && frame[0] == 8, frame.inspect]
  end

  check 'plain HTTP still served on the same port' do
    s = TCPSocket.new('127.0.0.1', PORT)
    s << "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    r = s.read
    s.close
    [r.start_with?('HTTP/1.1 200') && r.include?('Punicorn Cable'), r.lines.first.strip]
  end

  check 'invalid upgrade gets 400' do
    s = TCPSocket.new('127.0.0.1', PORT)
    s << "GET /cable HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
    r = +''
    r << s.readpartial(1) until r.end_with?("\r\n\r\n")
    s.close
    [r.start_with?('HTTP/1.1 400'), r.lines.first.strip]
  end

  check 'handler exception does not kill the connection' do
    c = WSClient.new(PORT)
    subscribe(c, IDENT_ECHO)
    c.send_json(command: 'message', identifier: IDENT_ECHO, data: JSON.generate(action: 'boom'))
    c.send_json(command: 'message', identifier: IDENT_ECHO,
                data: JSON.generate(action: 'echo', body: 'alive'))
    msg = c.read_json { |m| m['message'].is_a?(Hash) }
    c.close
    [msg && msg['message']['body'] == 'alive', msg.inspect]
  end
  check 'connections are isolated: one busy handler does not stall others' do
    slow = WSClient.new(PORT)
    fast = WSClient.new(PORT)
    ident_work = JSON.generate(channel: 'WorkChannel')
    subscribe(slow, ident_work)
    subscribe(fast, IDENT_ECHO)
    # A CPU-heavy action on one connection; the echo on the other must come
    # back while it is still grinding -- that is the per-connection Ractor
    # working as advertised.
    slow.send_json(command: 'message', identifier: ident_work,
                   data: JSON.generate(action: 'calculate', n: 30_000_000))
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    fast.send_json(command: 'message', identifier: IDENT_ECHO,
                   data: JSON.generate(action: 'echo', body: 'quick'))
    msg = fast.read_json { |m| m['message'].is_a?(Hash) }
    echo_latency = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    slow_result = slow.read_json(30) { |m| m['message'].is_a?(Hash) }
    slow.close
    fast.close
    [msg && msg['message']['body'] == 'quick' && echo_latency < 1.0 && slow_result,
     format('echo in %.2fs while calculate ran', echo_latency)]
  end

  check '100 concurrent cable connections' do
    clients = 100.times.map { WSClient.new(PORT) }
    oks = clients.map { |c| subscribe(c, IDENT_ECHO) }
    clients.each_with_index do |c, i|
      c.send_json(command: 'message', identifier: IDENT_ECHO,
                  data: JSON.generate(action: 'echo', body: "n#{i}"))
    end
    replies = clients.each_with_index.map do |c, i|
      m = c.read_json { |m2| m2['message'].is_a?(Hash) }
      m && m['message']['body'] == "n#{i}"
    end
    clients.each(&:close)
    [oks.all? { |m| m && m['type'] == 'confirm_subscription' } && replies.all?,
     "#{replies.count(true)}/100 echoed"]
  end

ensure
  stop(pid)
end

puts $failures.zero? ? "\nall checks passed" : "\n#{$failures} check(s) failed"
exit($failures.zero? ? 0 : 1)
