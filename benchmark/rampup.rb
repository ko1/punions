# One connection, 900 sequential requests (under max_keep_alive so it is never
# recycled), timed in buckets of 100.
#
# Punicorn gives every connection a fresh Ractor, and a fresh Ractor has an empty
# heap that has to grow. Puma's worker thread keeps one heap warm for the life of
# the process. If that is where the /alloc gap comes from, Punicorn's early
# buckets are slow and the later ones converge on Puma's rate; if the gap is flat
# across all buckets, heap warm-up is not the answer.
require 'socket'

port = Integer(ARGV[0])
path = ARGV[1] || '/alloc?n=2000'
label = ARGV[2] || "port #{port}"
buckets = Integer(ARGV[3] || 9)
per = 100

s = TCPSocket.new('127.0.0.1', port)
s.sync = true

read = lambda do
  h = +''
  h << s.readpartial(1) until h.end_with?("\r\n\r\n")
  len = h[/content-length: (\d+)/i, 1].to_i
  s.read(len) if len.positive?
end

rates = buckets.times.map do
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  per.times do
    s << "GET #{path} HTTP/1.1\r\nHost: x\r\n\r\n"
    read.call
  end
  per / (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0)
end
s.close

printf("%-10s %s\n", label, rates.map { |r| format('%5.0f', r) }.join(' '))
