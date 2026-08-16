# frozen_string_literal: true

# Shutdown behaviour, which is the part a Ractor makes hard.
#
# A connection Ractor cannot be sent anything while it is blocked on its socket,
# and the server cannot see when one finishes unless it asks. So graceful
# shutdown needs a pipe (to wake parked connections) and Ractor#monitor (to know
# when they are gone), and the failure it prevents is specific: without it, a
# request being served when SIGTERM arrives gets no response at all.
#
#   ruby test/shutdown_test.rb        # starts and stops its own servers

require 'socket'

ROOT = File.expand_path('../..', __dir__)
RUBY = RbConfig.ruby
PORT = Integer(ENV.fetch('PORT', 9964))

$failures = 0

def check(name)
  result = yield
  ok = result[0]
  puts "  #{ok ? 'ok  ' : 'FAIL'} #{name}  (#{result[1]})"
  $failures += 1 unless ok
rescue StandardError => e
  puts "  FAIL #{name}  #{e.class}: #{e.message}"
  $failures += 1
end

def start_server(port)
  pid = Process.spawn(RUBY, 'punicorn/bin/punicorn', '-q', '-p', port.to_s, 'examples/config.ru',
                      chdir: ROOT, pgroup: true,
                      out: '/dev/null', err: '/dev/null')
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

def read_response(sock)
  head = +''
  head << sock.readpartial(1) until head.end_with?("\r\n\r\n")
  len = head[/content-length: (\d+)/i, 1].to_i
  [head, len.positive? ? sock.read(len) : '']
end

puts "Punicorn shutdown test on 127.0.0.1:#{PORT}"

# A request already running when the signal arrives must still be answered. This
# is the one that fails outright without the shutdown pipe: the client gets zero
# bytes and a closed socket.
check 'in-flight request is answered, not truncated' do
  pid = start_server(PORT)
  s = TCPSocket.new('127.0.0.1', PORT)
  s.sync = true
  s << "GET /sleep?s=3 HTTP/1.1\r\nHost: x\r\n\r\n"
  sleep 1.0
  Process.kill('TERM', pid)
  head, body = read_response(s)
  s.close
  stop(pid)
  [head.start_with?('HTTP/1.1 200') && body == 'slept', "#{head.lines.first.strip} #{body.inspect}"]
end

# An idle keep-alive connection is parked in a select that would otherwise last
# persistent_timeout (65s). It has to be woken, and quickly.
check 'idle keep-alive connection is released promptly' do
  pid = start_server(PORT + 1)
  s = TCPSocket.new('127.0.0.1', PORT + 1)
  s.sync = true
  s << "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
  read_response(s)
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  Process.kill('TERM', pid)
  rest = s.read # blocks until the server closes
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  s.close
  stop(pid)
  [elapsed < 5 && rest.to_s.empty?, format('closed after %.2fs', elapsed)]
end

# And the process must actually leave, rather than wait out a timeout it has no
# reason to wait out.
check 'process exits once connections are done' do
  pid = start_server(PORT + 2)
  s = TCPSocket.new('127.0.0.1', PORT + 2)
  s.sync = true
  s << "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
  read_response(s)
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  Process.kill('TERM', pid)
  Process.waitpid(pid)
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  s.close
  [elapsed < 5, format('exited after %.2fs', elapsed)]
end

# Not shutdown, but the invariant shutdown nearly cost: a parked connection must
# not hold a native thread. Waiting with IO.select instead of IO#wait_readable
# looks equivalent and quietly turns this server into one native thread per idle
# connection -- measured at 274 threads for 256 connections before it was caught.
check 'idle connections do not consume native threads' do
  require 'json'
  pid = start_server(PORT + 3)
  socks = 200.times.map do
    s = TCPSocket.new('127.0.0.1', PORT + 3)
    s.sync = true
    s << "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    read_response(s)
    s
  end
  sleep 1.5 # let every connection reach the parked state
  probe = TCPSocket.new('127.0.0.1', PORT + 3)
  probe.sync = true
  probe << "GET /stats HTTP/1.1\r\nHost: x\r\n\r\n"
  head, body = read_response(probe)
  stats = JSON.parse(body)
  socks.each(&:close)
  probe.close
  stop(pid)
  native = stats['native_threads'].to_i
  [native.positive? && native < 64,
   "#{stats['ractors']} ractors, #{native} native threads (#{head.lines.first.strip})"]
end

puts $failures.zero? ? "\nall checks passed" : "\n#{$failures} check(s) failed"
exit($failures.zero? ? 0 : 1)
