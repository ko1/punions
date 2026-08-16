# frozen_string_literal: true

# Opens N keep-alive connections to a server, completes one request on each, and
# then holds them open and silent until killed.
#
#   ruby idle_holder.rb <host> <port> <count> [ready_file]
#
# Runs on the load generator host, not the server host, so that the idle
# connections are real network connections and cost the server exactly what a
# real parked client would. Writes ready_file once every connection is parked.

require 'socket'

host, port, count, ready = ARGV[0], Integer(ARGV[1]), Integer(ARGV[2]), ARGV[3]

socks = []
count.times do
  s = TCPSocket.new(host, port)
  s.sync = true
  s << "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n"
  head = +''
  head << s.readpartial(1) until head.end_with?("\r\n\r\n")
  len = head[/content-length: (\d+)/i, 1].to_i
  s.read(len) if len > 0
  socks << s
rescue StandardError => e
  warn "idle_holder: #{socks.size}/#{count} connected, then #{e.class}: #{e.message}"
  break
end

File.write(ready, "#{socks.size}\n") if ready
warn "idle_holder: holding #{socks.size} connections"

trap('TERM') { exit 0 }
trap('INT')  { exit 0 }
sleep
