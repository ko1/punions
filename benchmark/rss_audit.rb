# frozen_string_literal: true

# Audits the peak-RSS column in compare.rb.
#
# compare.rb sums VmHWM over the spawned pid and `pgrep -P` -- its *direct*
# children, one level. That is enough for a Puma master with forked workers, but
# it silently undercounts any server whose workers are grandchildren. This walks
# the whole tree instead and prints every process it finds, so the total can be
# checked against the one compare.rb reports rather than trusted.
#
#   ruby benchmark/rss_audit.rb <server-name-substring> [path]

ROOT   = File.expand_path('..', __dir__)
PUMANY = File.expand_path('../pumany', ROOT)
RUBY   = RbConfig.ruby
PORT   = 9982

PUMA_ABI  = "#{RUBY_ENGINE}-#{RbConfig::CONFIG['ruby_version']}"
PUMA_ARGS = ["-I#{PUMANY}/build/#{PUMA_ABI}", "-I#{PUMANY}/puma/lib", "#{PUMANY}/puma/bin/puma"]

SERVERS = {
  'punicorn' => { dir: ROOT, cmd: ['bin/punicorn', '-q', '-p', PORT.to_s, 'examples/config.ru'] },
  'puma -w 8 -t 1:1' => { dir: PUMANY,
                          cmd: PUMA_ARGS + ['-q', '-w', '8', '-t', '1:1', '-p', PORT.to_s, 'examples/config.ru'] },
  'falcon c=8' => { dir: PUMANY,
                    cmd: [Gem.bin_path('falcon', 'falcon'), 'serve',
                          '--bind', "http://127.0.0.1:#{PORT}", '--count', '8',
                          '--config', 'examples/config.ru'] }
}.freeze

name = SERVERS.keys.find { |k| k.include?(ARGV[0].to_s) } or abort("pick one of: #{SERVERS.keys.join(', ')}")
path = ARGV[1] || '/alloc?n=2000'
spec = SERVERS.fetch(name)

def descendants(pid, seen = [])
  kids = `pgrep -P #{pid}`.split.map(&:to_i)
  kids.each { |k| seen << k; descendants(k, seen) }
  seen
end

def stat(pid)
  s = File.read("/proc/#{pid}/status")
  { pid: pid, name: s[/Name:\s*(\S+)/, 1], hwm: s[/VmHWM:\s*(\d+)/, 1].to_i,
    rss: s[/VmRSS:\s*(\d+)/, 1].to_i, threads: s[/Threads:\s*(\d+)/, 1].to_i,
    cmd: (File.read("/proc/#{pid}/cmdline").split("\0").join(' ')[0, 60] rescue '') }
rescue Errno::ENOENT
  nil
end

pid = Process.spawn({ 'MALLOC_ARENA_MAX' => '2', 'RUBY_MAX_CPU' => '8' },
                    'taskset', '-c', '0-7', RUBY, *spec[:cmd],
                    chdir: spec[:dir], pgroup: true,
                    out: '/tmp/claude-1000/audit.log', err: '/tmp/claude-1000/audit.log')
60.times { break if system("curl -sf -m 1 http://127.0.0.1:#{PORT}/ -o /dev/null"); sleep 0.5 }

system("taskset -c 8-15 h2load --h1 -c 64 -t 4 -D 15 'http://127.0.0.1:#{PORT}#{path}' 2>&1 | grep 'req/s'")

tree = ([pid] + descendants(pid)).map { |p| stat(p) }.compact
one_level = ([pid] + `pgrep -P #{pid}`.split.map(&:to_i)).map { |p| stat(p) }.compact

puts "\n#{name}  #{path}"
tree.each { |p| printf("  pid %-8d %-16s HWM %7.1f MB  RSS %7.1f MB  threads %3d  %s\n",
                       p[:pid], p[:name], p[:hwm] / 1024.0, p[:rss] / 1024.0, p[:threads], p[:cmd]) }
printf("  %d processes; full tree HWM %.0f MB, one-level (what compare.rb sums) %.0f MB\n",
       tree.size, tree.sum { |p| p[:hwm] } / 1024.0, one_level.sum { |p| p[:hwm] } / 1024.0)

Process.kill('-TERM', Process.getpgid(pid))
Process.waitpid(pid) rescue nil
