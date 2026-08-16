# frozen_string_literal: true

# What sets the height of the resident-memory plateau?
#
# Under connection churn Punicorn settles at a level far above what is live at
# any instant, and stays there. If that level is the allocator growing until its
# free lists can absorb the churn, it should scale with the churn -- more
# concurrent connections, a higher plateau. If it is a fixed cost of the process
# it should not move.
#
# Runs the same load at several concurrency levels, waits for each to settle, and
# reports the plateau against what is actually in use at that moment
# (malloc_info's free-list total subtracted from what the allocator holds).
#
#   ruby benchmark/plateau.rb [seconds each] [connections ...]

require 'json'

ROOT = File.expand_path('..', __dir__)
PORT = Integer(ENV.fetch('PORT', 9977))
MI   = '/tmp/claude-1000/plateau-mi.xml'

seconds = Integer(ARGV[0] || 75)
levels  = ARGV[1..].then { |a| a.empty? ? [16, 32, 64, 128] : a.map { |x| Integer(x) } }

def rss_mb(pid) = File.read("/proc/#{pid}/status")[/VmRSS:\s*(\d+)/, 1].to_i / 1024.0

# malloc_info reports, per arena, what was obtained from the OS and what sits in
# free lists. The difference is what the allocator is actually handing out.
def malloc_totals
  xml = File.read(MI)
  tail = xml[/<\/heap>(?!.*<\/heap>)(.*)<\/malloc>/m, 1].to_s
  [tail[/<system type="current" size="(\d+)"/, 1].to_i,
   tail[/<total type="rest" count="\d+" size="(\d+)"/, 1].to_i]
rescue StandardError
  [0, 0]
end

puts 'conns   req/s     plateau RSS   allocator held   in free lists   actually in use'
levels.each do |conns|
  pid = Process.spawn({ 'MALLOC_ARENA_MAX' => '2', 'RUBY_MAX_CPU' => '8',
                        'PUNICORN_MALLOC_INFO' => MI },
                      'taskset', '-c', '0-7', RbConfig.ruby,
                      'punicorn/bin/punicorn', '-q', '-p', PORT.to_s, 'examples/config.ru',
                      chdir: ROOT, pgroup: true,
                      out: '/tmp/claude-1000/plateau.log', err: '/tmp/claude-1000/plateau.log')
  120.times { break if system("curl -sf -m 1 http://127.0.0.1:#{PORT}/ -o /dev/null"); sleep 0.5 }

  out = `taskset -c 8-15 h2load --h1 -c #{conns} -t 4 -D #{seconds} \
         'http://127.0.0.1:#{PORT}/' 2>&1`
  rps = out[/finished in .*?, ([\d.]+) req\/s/, 1].to_f
  rss = rss_mb(pid)
  File.unlink(MI) if File.exist?(MI)
  Process.kill('USR2', pid)
  sleep 2
  held, free = malloc_totals

  printf("%5d  %7.0f   %8.0f MB   %8.0f MB      %8.0f MB      %8.1f MB\n",
         conns, rps, rss, held / 1048576.0, free / 1048576.0, (held - free) / 1048576.0)
  $stdout.flush

  Process.kill('-TERM', Process.getpgid(pid))
  Process.waitpid(pid) rescue nil
  sleep 3
end
