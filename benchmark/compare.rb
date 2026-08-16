# frozen_string_literal: true

# Re-measures the README's two headline tables after the rackup-loader fix.
#
# The original numbers were taken with wrk driven from a second host. That host
# is not part of this run, so every row here is re-measured with h2load locally
# instead -- which means these numbers are comparable to each other and NOT to
# the earlier table. Results accumulate in compare-results.json across runs of
# this script, but a figure produced by the old wrk method is never merged in.
#
# Servers get cores 0-7; the load generator gets 8-15, so the client never
# competes with the server for a core.
#
#   ruby benchmark/compare.rb [path ...]

require 'json'

ROOT     = File.expand_path('..', __dir__)
PUMANY   = File.expand_path('../pumany', ROOT)
RUBY     = RbConfig.ruby
PORT     = 9981
SERVER_CORES = '0-7'
CLIENT_CORES = '8-15'
CONNECTIONS  = 64
DURATION     = 10
WARMUP       = 3

# Puma is run from the vendored checkout, with the extension built for this ABI,
# so both servers use the identical Puma source.
PUMA_ABI  = "#{RUBY_ENGINE}-#{RbConfig::CONFIG['ruby_version']}"
PUMA_ARGS = ["-I#{PUMANY}/build/#{PUMA_ABI}", "-I#{PUMANY}/puma/lib", "#{PUMANY}/puma/bin/puma"]

SERVERS = {
  'punicorn' => { dir: ROOT, cmd: ['bin/punicorn', '-q', '-p', PORT.to_s, 'examples/config.ru'] },
  'puma -w 8 -t 1:1' => { dir: PUMANY,
                          cmd: PUMA_ARGS + ['-q', '-w', '8', '-t', '1:1', '-p', PORT.to_s, 'examples/config.ru'] },
  'puma -w 8 -t 8:8' => { dir: PUMANY,
                          cmd: PUMA_ARGS + ['-q', '-w', '8', '-t', '8:8', '-p', PORT.to_s, 'examples/config.ru'] },
  # One process, one heap, a Ruby thread per connection. Not a rival design --
  # it is here as the control for the parallel-GC question, because it is the
  # arrangement Ractors are actually supposed to beat.
  'pumany 1 process' => { dir: PUMANY,
                          cmd: ['bin/pumany', '-q', '-b', "tcp://127.0.0.1:#{PORT}",
                                'examples/config.ru'] },
  # Gem.bin_path, not `-S falcon`: on this box `-S` resolves through an rbenv
  # shim built for a different Ruby and fails to load.
  'falcon c=8' => { dir: PUMANY,
                    cmd: [Gem.bin_path('falcon', 'falcon'), 'serve',
                          '--bind', "http://127.0.0.1:#{PORT}",
                          '--count', '8', '--config', 'examples/config.ru'] }
}.freeze

PATHS = ARGV.empty? ? ['/', '/alloc?n=2000'] : ARGV

def wait_for_port(pid, tries: 60)
  tries.times do
    return true if system("curl -sf -m 1 http://127.0.0.1:#{PORT}/ -o /dev/null")
    return false unless (Process.waitpid(pid, Process::WNOHANG) rescue :running).nil? || true
    sleep 0.5
  end
  false
end

# Kill by the pid we spawned and its process group only. Pattern-matching kills
# have taken out unrelated processes on this box before.
def stop(pid)
  Process.kill('-TERM', Process.getpgid(pid))
  Process.waitpid(pid)
rescue Errno::ESRCH, Errno::ECHILD
  nil
end

def peak_rss_kb(pid)
  pids = [pid] + `pgrep -P #{pid}`.split.map(&:to_i)
  pids.sum do |p|
    File.read("/proc/#{p}/status")[/VmHWM:\s*(\d+)/, 1].to_i
  rescue Errno::ENOENT
    0
  end
end

def h2load(path)
  out = `taskset -c #{CLIENT_CORES} h2load --h1 -c #{CONNECTIONS} -t 4 -D #{DURATION} \
         'http://127.0.0.1:#{PORT}#{path}' 2>&1`
  rps = out[/finished in .*?, ([\d.]+) req\/s/, 1].to_f
  p50 = out[/time for request:\s+\S+\s+\S+\s+(\S+)/, 1]
  errors = out[/(\d+) failed, (\d+) errored/] ? "#{$1}/#{$2}" : '0/0'
  [rps, p50, errors]
end

RESULTS_FILE = File.join(__dir__, 'compare-results.json')

# Merge into whatever is already on disk, so re-running a single server (say,
# after fixing how it is launched) does not silently drop the other rows.
results = Hash.new { |h, k| h[k] = {} }
if File.exist?(RESULTS_FILE)
  JSON.parse(File.read(RESULTS_FILE)).each { |path, rows| results[path] = rows }
end

# ONLY=falcon runs just the servers whose name matches.
only = ENV['ONLY']
servers = only ? SERVERS.select { |name, _| name.include?(only) } : SERVERS

PATHS.each do |path|
  servers.each do |name, spec|
    env = { 'MALLOC_ARENA_MAX' => '2', 'RUBY_MAX_CPU' => '8' }
    pid = Process.spawn(env, 'taskset', '-c', SERVER_CORES, RUBY, *spec[:cmd],
                        chdir: spec[:dir], pgroup: true,
                        out: '/tmp/claude-1000/cmp.log', err: '/tmp/claude-1000/cmp.log')
    unless wait_for_port(pid)
      warn "#{name}: did not come up; see /tmp/claude-1000/cmp.log"
      stop(pid)
      next
    end

    system("taskset -c #{CLIENT_CORES} h2load --h1 -c #{CONNECTIONS} -t 4 -D #{WARMUP} " \
           "'http://127.0.0.1:#{PORT}#{path}' >/dev/null 2>&1")
    rps, p50, errors = h2load(path)
    rss = peak_rss_kb(pid)
    stop(pid)
    sleep 3 # let the port clear and the box settle before the next server

    # String keys, so a merged re-run reads back what a previous run wrote.
    results[path][name] = { 'rps' => rps, 'p50' => p50, 'errors' => errors, 'hwm_mb' => rss / 1024 }
    printf("%-22s %-16s %8.0f rps  p50 %-8s  peak RSS %5d MB  fail/err %s\n",
           path, name, rps, p50, rss / 1024, errors)
  end
  puts
end

File.write(RESULTS_FILE, JSON.pretty_generate(results))
puts "written: #{RESULTS_FILE}"
