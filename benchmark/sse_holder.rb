# frozen_string_literal: true

# Holds N Server-Sent-Events connections open and counts what arrives on each.
#
#   ruby sse_holder.rb <host> <port> <count> <seconds> [ready_file]
#
# Runs on the load host. Prints one JSON line: how many connections were
# established, how many events arrived, and how the events were distributed
# across connections. The distribution is the point -- a server that has run out
# of capacity does not slow every stream down evenly, it serves the streams it
# admitted and starves the rest, so a low minimum with a healthy median is the
# signature of a ceiling rather than of a slow server.
#
# Reads are batched behind a short sleep rather than woken per event: with
# thousands of sockets, one IO.select per event would cost more than the
# measurement is worth, and only counts and stalls are wanted here.

require 'socket'
require 'json'

host, port, count, seconds, ready = ARGV[0], Integer(ARGV[1]), Integer(ARGV[2]),
                                    Float(ARGV[3]), ARGV[4]

socks = []
connect_errors = 0
count.times do
  s = TCPSocket.new(host, port)
  s.sync = true
  s << "GET /sse?i=2.0 HTTP/1.1\r\nHost: #{host}\r\nAccept: text/event-stream\r\n\r\n"
  socks << s
rescue StandardError
  connect_errors += 1
end

events = Hash.new(0)
buf = Hash.new { |h, k| h[k] = +'' }
File.write(ready, "#{socks.size}\n") if ready

deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
  ready_socks = IO.select(socks, nil, nil, 0.5)&.first
  ready_socks&.each do |s|
    begin
      data = s.read_nonblock(65_536)
    rescue IO::WaitReadable
      next
    rescue StandardError
      socks.delete(s)
      next
    end
    if data.nil?
      socks.delete(s)
      next
    end
    b = buf[s] << data
    events[s] += b.scan("data: ").size
    buf[s] = b[-16, 16] || b   # keep a tail in case an event spans two reads
  end
  sleep 0.2
end

counts = socks.map { |s| events[s] }.sort
puts JSON.generate(
  requested: count,
  established: socks.size,
  connect_errors: connect_errors,
  still_open: socks.count { |s| !s.closed? },
  events_total: counts.sum,
  events_min: counts.first || 0,
  events_p50: counts[counts.size / 2] || 0,
  events_max: counts.last || 0,
  streams_with_no_events: counts.count(&:zero?)
)
socks.each { |s| s.close rescue nil }
