# frozen_string_literal: true

# Raw-socket conformance checks against a running server.
#
#   ruby test/http_smoke.rb [port]
#
# Deliberately speaks HTTP/1.1 by hand rather than through Net::HTTP so that
# keep-alive reuse, pipelining and chunked request bodies are exercised exactly
# as written, which is where a thread-per-connection server differs most from
# Puma's Reactor + ThreadPool path.

require 'socket'
require 'json'
require 'digest'

PORT = Integer(ARGV[0] || ENV['PORT'] || 9292)
HOST = '127.0.0.1'

$failures = 0

def check(name)
  ok, detail = yield
  if ok
    puts "  ok   #{name}#{detail ? "  (#{detail})" : ''}"
  else
    $failures += 1
    puts "  FAIL #{name}  #{detail}"
  end
rescue => e
  $failures += 1
  puts "  FAIL #{name}  #{e.class}: #{e.message}"
end

def connect
  s = TCPSocket.new(HOST, PORT)
  s.sync = true
  s
end

# Read one HTTP response (headers + body per content-length or chunked).
# +head_request+ must be true for responses to HEAD, which carry content-length but no
# body -- reading it would eat the next pipelined response.
def read_response(sock, head_request: false)
  head = +''
  head << sock.readpartial(1) until head.end_with?("\r\n\r\n")
  status_line, *lines = head.split("\r\n")
  headers = lines.each_with_object({}) do |l, h|
    k, v = l.split(': ', 2)
    h[k.downcase] = v
  end
  status = status_line.split(' ')[1].to_i

  body = +''
  if head_request
    # no body to read
  elsif headers['transfer-encoding'] == 'chunked'
    loop do
      size_line = +''
      size_line << sock.readpartial(1) until size_line.end_with?("\r\n")
      size = size_line.strip.to_i(16)
      break if size.zero?
      body << sock.read(size)
      sock.read(2)
    end
    sock.read(2)
  elsif (len = headers['content-length'])
    body << sock.read(len.to_i) if len.to_i > 0
  end

  [status, headers, body]
end

def get(path, extra = "")
  "GET #{path} HTTP/1.1\r\nHost: #{HOST}\r\n#{extra}\r\n"
end

puts "PuMaNy/Puma HTTP smoke test against #{HOST}:#{PORT}"

check 'simple GET' do
  s = connect
  s << get('/', "Connection: close\r\n")
  st, _h, b = read_response(s)
  s.close
  [st == 200 && b == 'Hello, world!', "status=#{st} body=#{b.inspect}"]
end

check 'keep-alive: 3 sequential requests on one connection' do
  s = connect
  bodies = 3.times.map do
    s << get('/')
    st, h, b = read_response(s)
    raise "status #{st}" unless st == 200
    raise "connection closed early" if h['connection'] == 'close'
    b
  end
  s.close
  [bodies.uniq == ['Hello, world!'], "#{bodies.size} responses"]
end

check 'pipelining: 3 requests written back-to-back' do
  s = connect
  s << (get('/') * 3)
  bodies = 3.times.map { read_response(s)[2] }
  s.close
  [bodies == ['Hello, world!'] * 3, bodies.inspect]
end

check 'pipelining: request N+1 fully buffered before N is answered' do
  # The pathological case for a naive thread-per-connection loop: the second
  # request is already in the client object's buffer, so a blocking read on the
  # socket would hang until persistent_timeout.
  s = connect
  s << get('/') << get('/bytes?n=7')
  st1, _h1, b1 = read_response(s)
  st2, _h2, b2 = read_response(s)
  s.close
  [st1 == 200 && b1 == 'Hello, world!' && st2 == 200 && b2 == 'x' * 7,
   "#{st1}/#{b1.inspect} #{st2}/#{b2.bytesize}B"]
end

check 'POST with content-length' do
  data = 'a' * 5000
  s = connect
  s << "POST /echo HTTP/1.1\r\nHost: #{HOST}\r\nContent-Length: #{data.bytesize}\r\n\r\n" << data
  st, _h, b = read_response(s)
  s.close
  j = JSON.parse(b)
  [st == 200 && j['bytes'] == data.bytesize && j['sha1'] == Digest::SHA1.hexdigest(data),
   "#{j['bytes']} bytes"]
end

check 'POST larger than MAX_BODY (tempfile path)' do
  data = 'b' * (200 * 1024)
  s = connect
  s << "POST /echo HTTP/1.1\r\nHost: #{HOST}\r\nContent-Length: #{data.bytesize}\r\n\r\n"
  s << data
  st, _h, b = read_response(s)
  s.close
  j = JSON.parse(b)
  [st == 200 && j['sha1'] == Digest::SHA1.hexdigest(data), "#{j['bytes']} bytes"]
end

check 'POST body sent slowly in pieces' do
  data = 'c' * 3000
  s = connect
  s << "POST /echo HTTP/1.1\r\nHost: #{HOST}\r\nContent-Length: #{data.bytesize}\r\n\r\n"
  data.scan(/.{1,500}/) { |part| s << part; sleep 0.01 }
  st, _h, b = read_response(s)
  s.close
  [st == 200 && JSON.parse(b)['sha1'] == Digest::SHA1.hexdigest(data), "status=#{st}"]
end

check 'chunked request body' do
  data = 'd' * 9000
  s = connect
  s << "POST /echo HTTP/1.1\r\nHost: #{HOST}\r\nTransfer-Encoding: chunked\r\n\r\n"
  data.scan(/.{1,1000}/) { |part| s << "#{part.bytesize.to_s(16)}\r\n#{part}\r\n" }
  s << "0\r\n\r\n"
  st, _h, b = read_response(s)
  s.close
  [st == 200 && JSON.parse(b)['sha1'] == Digest::SHA1.hexdigest(data), "status=#{st}"]
end

check 'chunked response (no content-length)' do
  s = connect
  s << get('/stream?n=4')
  st, h, b = read_response(s)
  s.close
  [st == 200 && h['transfer-encoding'] == 'chunked' && b.lines.size == 4,
   "te=#{h['transfer-encoding']} lines=#{b.lines.size}"]
end

check 'HEAD has no body' do
  s = connect
  s << "HEAD / HTTP/1.1\r\nHost: #{HOST}\r\n\r\n"
  s << get('/')                      # keep-alive still usable afterwards
  st, h, b = read_response(s, head_request: true)
  st2, _h2, b2 = read_response(s)
  s.close
  [st == 200 && b.empty? && h['content-length'] == '13' && st2 == 200 && b2 == 'Hello, world!',
   "#{st} cl=#{h['content-length']} then #{st2}"]
end

check 'HTTP/1.0 without keep-alive closes' do
  s = connect
  s << "GET / HTTP/1.0\r\nHost: #{HOST}\r\n\r\n"
  st, _h, b = read_response(s)
  closed = s.read.empty?
  s.close
  [st == 200 && b == 'Hello, world!' && closed, "status=#{st}"]
end

check '404' do
  s = connect
  s << get('/nope', "Connection: close\r\n")
  st, = read_response(s)
  s.close
  [st == 404, "status=#{st}"]
end

check 'missing Host header is rejected' do
  s = connect
  s << "GET / HTTP/1.1\r\n\r\n"
  st, = read_response(s)
  s.close
  [st == 400, "status=#{st}"]
end

check 'garbage request line is rejected' do
  s = connect
  s << "NOT A REQUEST\r\n\r\n"
  st, = read_response(s)
  s.close
  [st >= 400, "status=#{st}"]
end

check '100 concurrent connections, 5 keep-alive requests each' do
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  results = 100.times.map do
    Thread.new do
      s = connect
      statuses = 5.times.map { s << get('/'); read_response(s)[0] }
      s.close
      statuses
    end
  end.map(&:value)
  dt = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  [results.flatten.uniq == [200], "500 requests in #{(dt * 1000).round}ms"]
end

check 'idle keep-alive connections are held, not dropped' do
  socks = 50.times.map do |i|
    s = connect
    s << get('/')
    read_response(s)
    s
  end
  sleep 1
  # each connection must still answer after sitting idle
  oks = socks.map do |s|
    s << get('/')
    read_response(s)[0]
  end
  stats = nil
  begin
    s = connect
    s << get('/stats', "Connection: close\r\n")
    stats = JSON.parse(read_response(s)[2])
    s.close
  rescue
  end
  socks.each(&:close)
  [oks.uniq == [200],
   stats && "connections=#{stats['connections']} idle=#{stats['connections_idle']} " \
            "ruby_threads=#{stats['ruby_threads']} native=#{stats['native_threads']}"]
end

puts
if $failures.zero?
  puts "all checks passed"
else
  puts "#{$failures} check(s) failed"
end
exit($failures.zero? ? 0 : 1)
