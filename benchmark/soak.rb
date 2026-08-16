# frozen_string_literal: true

# Does a long-running Punicorn grow without bound?
#
# Short runs show resident memory rising with cumulative requests rather than
# with concurrent connections, which is the shape of a leak and also the shape of
# an allocator that has not yet reached steady state. The two are only
# distinguishable over time: a leak keeps a straight line, retention bends and
# flattens once the process has claimed as much as its peak demand needs.
#
# Samples RSS, the Ractor count and the process's own GC statistics every few
# seconds under sustained load, and prints a table. Also runs a control: the same
# load against Puma, so "Ruby under this load grows" and "Punicorn grows" do not
# get confused.
#
#   ruby benchmark/soak.rb [seconds] [path] [server]
#
# server is punicorn (default) or puma.

require 'json'
require 'socket'

seconds = Integer(ARGV[0] || 600)
path    = ARGV[1] || '/'
server  = ARGV[2] || 'punicorn'

ROOT   = File.expand_path('..', __dir__)
PUMANY = File.expand_path('../pumany', ROOT)
PORT   = Integer(ENV.fetch('PORT', 9993))
ABI    = "#{RUBY_ENGINE}-#{RbConfig::CONFIG['ruby_version']}"

cmd =
  case server
  when 'punicorn' then ['bin/punicorn', '-q', '-p', PORT.to_s, 'examples/config.ru']
  when 'puma' then ["-I#{PUMANY}/build/#{ABI}", "-I#{PUMANY}/puma/lib", "#{PUMANY}/puma/bin/puma",
                    '-q', '-w', '8', '-t', '1:1', '-p', PORT.to_s, 'examples/config.ru']
  else abort 'server must be punicorn or puma'
  end
dir = server == 'punicorn' ? ROOT : PUMANY

pid = Process.spawn({ 'MALLOC_ARENA_MAX' => '2', 'RUBY_MAX_CPU' => '8' },
                    'taskset', '-c', '0-7', RbConfig.ruby, *cmd,
                    chdir: dir, pgroup: true,
                    out: '/tmp/claude-1000/soak.log', err: '/tmp/claude-1000/soak.log')
120.times { break if system("curl -sf -m 1 http://127.0.0.1:#{PORT}/ -o /dev/null"); sleep 0.5 }

# Whole process tree, so a forked Puma is counted the same way as a one-process
# Punicorn.
def tree(pid)
  kids = `pgrep -P #{pid}`.split.map(&:to_i)
  [pid] + kids.flat_map { |k| tree(k) }
end

def rss_mb(pid)
  tree(pid).sum do |p|
    File.read("/proc/#{p}/status")[/VmRSS:\s*(\d+)/, 1].to_i
  rescue Errno::ENOENT
    0
  end / 1024.0
end

load_pid = Process.spawn('taskset', '-c', '8-15', 'h2load', '--h1', '-c', '64', '-t', '4',
                         '-D', seconds.to_s, "http://127.0.0.1:#{PORT}#{path}",
                         out: '/tmp/claude-1000/soak-load.log', err: '/tmp/claude-1000/soak-load.log')

puts "#{server}  #{path}  64 connections  #{seconds}s"
puts '   t(s)     RSS(MB)   ractors'
start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
samples = []
until (elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) >= seconds
  sleep 15
  ractors = begin
    JSON.parse(`curl -sf -m 2 http://127.0.0.1:#{PORT}/stats`)['ractors']
  rescue StandardError
    nil
  end
  rss = rss_mb(pid)
  samples << [elapsed.round, rss]
  printf("%7d   %9.0f   %7s\n", elapsed, rss, ractors || '-')
  $stdout.flush
end

Process.waitpid(load_pid) rescue nil
reqs = File.read('/tmp/claude-1000/soak-load.log')[/(\d+) succeeded/, 1]
puts "requests: #{reqs}"

# A leak keeps growing at the same rate; retention flattens. Comparing the growth
# of the first half against the second is the cheapest way to tell them apart.
if samples.size >= 4
  mid = samples.size / 2
  first = samples[mid][1] - samples[0][1]
  second = samples[-1][1] - samples[mid][1]
  printf("growth: first half %+.0f MB, second half %+.0f MB\n", first, second)
end

Process.kill('-TERM', Process.getpgid(pid))
Process.waitpid(pid) rescue nil
