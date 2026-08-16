# One connection, N sequential /alloc requests, then ask that same connection
# for its GC statistics. Same connection means the same Ractor (Punicorn) or the
# same worker (Puma), so the numbers describe one heap doing a known amount of
# work -- which is what separates "the GC costs more here" from "there is more
# concurrency here".
require 'socket'
require 'json'

port = Integer(ARGV[0])
n = Integer(ARGV[1] || 3000)
label = ARGV[2]
extra = ARGV[4].to_s   # additional query, e.g. '&ballast=1'

s = TCPSocket.new('127.0.0.1', port)
s.sync = true

read = lambda do
  h = +''
  h << s.readpartial(1) until h.end_with?("\r\n\r\n")
  len = h[/content-length: (\d+)/i, 1].to_i
  len.positive? ? s.read(len) : ''
end

# Warm the heap first: a Ractor starts with a small, empty heap and collects
# often while it grows, so measuring from cold compares a growing heap against
# a server whose worker booted long ago.
warm = Integer(ARGV[3] || 300)
warm.times { s << "GET /alloc?n=2000#{extra} HTTP/1.1\r\nHost: x\r\n\r\n"; read.call }

s << "GET /gcstat HTTP/1.1\r\nHost: x\r\n\r\n"
before = JSON.parse(read.call)

t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
n.times do
  s << "GET /alloc?n=2000#{extra} HTTP/1.1\r\nHost: x\r\n\r\n"
  read.call
end
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

s << "GET /gcstat HTTP/1.1\r\nHost: x\r\n\r\n"
after = JSON.parse(read.call)
s.close

gc_ms = after['time_ms'].to_i - before['time_ms'].to_i
gcs = after['count'].to_i - before['count'].to_i
printf("%-14s %d reqs %.2fs (%4.0f rps)  GC %3d runs %5dms = %4.1f%% of wall, %5.1f us/req  pages %d->%d\n",
       label, n, wall, n / wall, gcs, gc_ms, gc_ms / (wall * 1000) * 100,
       gc_ms * 1000.0 / n, before['pages'].to_i, after['pages'].to_i)
