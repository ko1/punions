# frozen_string_literal: true

# Where Punicorn's resident memory actually is.
#
# One Ractor per connection means one Ruby heap per connection, and a heap has a
# floor. This opens N connections, gives each one real work so its heap reaches
# steady state, then asks every connection for its own Ractor's page count and
# adds them up. Comparing that total against the process's RSS separates the
# structural cost -- N independent heaps -- from allocator retention, which is a
# different problem with a different fix.
#
# Connections here are never recycled, so every Ractor that has ever existed is
# still alive when the census runs. Comparing this against a run whose client
# lets the server close connections at max_keep_alive is what separates memory
# held by live connections from memory left behind by dead Ractors.
#
#   ruby benchmark/heap_census.rb [connections] [requests each] [path]

require 'socket'
require 'json'

PORT = Integer(ENV.fetch('PORT', 9983))
conns = Integer(ARGV[0] || 64)
per   = Integer(ARGV[1] || 60)
PATH_ = ARGV[2] || '/alloc?n=2000'
PAGE_KB = GC::INTERNAL_CONSTANTS[:HEAP_PAGE_SIZE] / 1024

ROOT = File.expand_path('..', __dir__)
pid = Process.spawn({ 'MALLOC_ARENA_MAX' => '2', 'RUBY_MAX_CPU' => '8' },
                    'taskset', '-c', '0-7', RbConfig.ruby,
                    'punicorn/bin/punicorn', '-q', '-p', PORT.to_s, 'examples/config.ru',
                    chdir: ROOT, pgroup: true,
                    out: '/tmp/claude-1000/census.log', err: '/tmp/claude-1000/census.log')
60.times { break if system("curl -sf -m 1 http://127.0.0.1:#{PORT}/ -o /dev/null"); sleep 0.5 }

def rss_mb(pid) = File.read("/proc/#{pid}/status")[/VmRSS:\s*(\d+)/, 1].to_i / 1024.0

base = rss_mb(pid)

sockets = Array.new(conns) { TCPSocket.new('127.0.0.1', PORT).tap { |s| s.sync = true } }

read = lambda do |s|
  h = +''
  h << s.readpartial(1) until h.end_with?("\r\n\r\n")
  len = h[/content-length: (\d+)/i, 1].to_i
  len.positive? ? s.read(len) : ''
end

# Drive all connections together, so every Ractor is alive at the same time --
# measuring them one at a time would let each be collected before the next.
per.times do
  sockets.each { |s| s << "GET #{PATH_} HTTP/1.1\r\nHost: x\r\n\r\n" }
  sockets.each { |s| read.call(s) }
end

pages = sockets.map do |s|
  s << "GET /gcstat HTTP/1.1\r\nHost: x\r\n\r\n"
  JSON.parse(read.call(s))['pages'].to_i
end

loaded = rss_mb(pid)
sockets.each { |s| s.close rescue nil }

heap_mb = pages.sum * PAGE_KB / 1024.0
printf("%d connections, %d requests each, %dKB pages\n", conns, per, PAGE_KB)
printf("  Ractor heaps: %d pages total (min %d, median %d, max %d) = %.0f MB\n",
       pages.sum, pages.min, pages.sort[pages.size / 2], pages.max, heap_mb)
printf("  process RSS:  %.0f MB at idle, %.0f MB under load (+%.0f MB)\n", base, loaded, loaded - base)
printf("  => Ruby heap pages account for %.0f%% of the loaded RSS; %.0f MB is everything else\n",
       heap_mb / loaded * 100, loaded - heap_mb)

Process.kill('-TERM', Process.getpgid(pid))
Process.waitpid(pid) rescue nil
