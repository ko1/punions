# Sustained sequential load on one connection, reconnecting when the server
# closes it at max_keep_alive. Keeps exactly one connection busy so a profile of
# the server describes one heap doing one request at a time.
require 'socket'

port = Integer(ARGV[0])
seconds = Float(ARGV[1] || 20)
path = ARGV[2] || '/alloc?n=2000'

deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
count = 0

while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
  s = TCPSocket.new('127.0.0.1', port)
  s.sync = true
  begin
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      s << "GET #{path} HTTP/1.1\r\nHost: x\r\n\r\n"
      h = +''
      h << s.readpartial(1) until h.end_with?("\r\n\r\n")
      len = h[/content-length: (\d+)/i, 1].to_i
      s.read(len) if len.positive?
      count += 1
      break if h =~ /^connection: close/i
    end
  rescue EOFError, Errno::ECONNRESET, IOError
    # server closed at max_keep_alive; reconnect
  ensure
    s.close rescue nil
  end
end

puts "#{count} requests"
