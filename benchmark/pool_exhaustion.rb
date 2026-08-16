# What does one WebSocket connection cost each backend? Hold N cable
# connections open, then ask the server for an ordinary HTTP page.
require 'socket'

def cable(port, timeout = 3)
  s = TCPSocket.new('192.168.2.76', port)
  s.sync = true
  s << "GET /cable HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
       "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
  h = +''
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  until h.end_with?("\r\n\r\n")
    left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return [s, false] if left <= 0 || !s.wait_readable(left)

    h << s.readpartial(1)
  end
  [s, h.include?('101')]
end

def http_ok?(port, timeout = 3)
  s = TCPSocket.new('192.168.2.76', port)
  s.sync = true
  s << "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
  ok = !!(s.wait_readable(timeout) && s.readpartial(20).include?('200'))
  s.close rescue nil
  ok
rescue StandardError
  false
end

[[9295, 'stock puma -t 5'], [9294, 'pumany (thread/conn)'], [9292, 'punicorn (ractor/conn)']].each do |port, label|
  held = []
  row = []
  [1, 3, 5, 8].each do |n|
    while held.size < n
      s, ok = cable(port)
      held << s
      row << "#{held.size}:HANDSHAKE-STALL" unless ok
    end
    sleep 0.4
    row << "#{n}:#{http_ok?(port) ? 'OK' : 'STALL'}"
  end
  puts format('  %-22s %s', label, row.join('  '))
  held.each { |s| s.close rescue nil }
  sleep 1
end
