# frozen_string_literal: true

# Long-running sessions: how many streaming responses can a server hold, and can
# it still serve ordinary requests while it holds them?
#
#   ruby benchmark/sse_bench.rb
#
# Every other workload in this campaign is request/response, where a connection
# occupies a thread for milliseconds. A streaming body occupies one for the life
# of the stream. That inverts the economics of a thread pool: max_threads stops
# being a throughput ceiling and becomes a hard limit on how many clients can be
# connected at all, permanently.
#
# The decisive measurement is therefore not the streams themselves but the probe
# running beside them -- 8 ordinary connections asking for "/". A server whose
# pool is fully occupied by streams cannot answer them at all. That is a
# stop, not a slowdown, and no amount of tuning the request/response path shows it.

require 'socket'
require 'json'
require 'fileutils'
require 'rbconfig'
require_relative 'sampler'

ROOT = File.expand_path('..', __dir__)
MASTER = '/home/ko1/ruby/install/mnfixrel/bin/ruby'
LOAD_HOST = '192.168.2.78'
SELF_IP = '192.168.2.76'
KEY = '/home/ko1/.ssh/cc_bench'
SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5', '-i', KEY, LOAD_HOST].freeze
HOLD_SECONDS = 20

def puma_argv(port, threads)
  abi = `#{MASTER} -rrbconfig -e 'print RUBY_ENGINE + "-" + RbConfig::CONFIG["ruby_version"]'`.strip
  [MASTER, "-I#{ROOT}/build/#{abi}", "-I#{ROOT}/puma/lib", File.join(ROOT, 'puma/bin/puma'),
   '-q', '-e', 'production', '-t', threads, '-b', "tcp://0.0.0.0:#{port}"]
end

CONFIGS = [
  ['pumany M:N',  ->(p) { [MASTER, File.join(ROOT, 'pumany/bin/pumany'), '-q', '-e', 'production',
                           '-b', "tcp://0.0.0.0:#{p}"] }, { 'RUBY_MN_THREADS' => '1' }],
  ['puma 0:2048', ->(p) { puma_argv(p, '0:2048') },  { 'RUBY_MN_THREADS' => '1' }],
  ['puma 0:20000', ->(p) { puma_argv(p, '0:20000') }, { 'RUBY_MN_THREADS' => '1' }],
  ['falcon',      ->(p) { [File.join(File.dirname(MASTER), 'falcon'), 'serve',
                           '--bind', "http://0.0.0.0:#{p}", '--count', '1',
                           '--config', File.join(ROOT, 'examples/config.ru')] }, {}]
]
LEVELS = [256, 1024, 2048, 4096, 8192]

def wait_for_port(port)
  400.times do
    begin
      TCPSocket.new('127.0.0.1', port).close
      return true
    rescue Errno::ECONNREFUSED
      sleep 0.05
    end
  end
  false
end

FileUtils.mkdir_p File.join(ROOT, 'tmp')
system('scp', '-q', '-o', 'BatchMode=yes', '-i', KEY,
       File.join(ROOT, 'benchmark/sse_holder.rb'), "#{LOAD_HOST}:/tmp/sse_holder.rb") or abort 'scp failed'

rows = []
CONFIGS.each do |name, argv_for, env|
  LEVELS.each do |streams|
    port = 27_000 + rand(2000)
    warn "#{name} streams=#{streams}"
    log = File.join(ROOT, 'tmp', "sse-#{port}.log")
    argv = argv_for.call(port)
    argv += [File.join(ROOT, 'examples/config.ru')] unless name == 'falcon'
    pid = Process.spawn(env, 'taskset', '-c', '0-7', *argv, out: log, err: log)

    holder = nil
    begin
      next warn("  did not start; see #{log}") unless wait_for_port(port)

      system(*SSH, 'rm -f /tmp/sse_ready')
      holder = IO.popen([*SSH,
        "sh -c 'ulimit -n 65536; exec ruby /tmp/sse_holder.rb #{SELF_IP} #{port} " \
        "#{streams} #{HOLD_SECONDS} /tmp/sse_ready'"], err: File::NULL)

      # wait for every stream to be established before probing
      600.times do
        break if system(*SSH, 'test -f /tmp/sse_ready', out: File::NULL, err: File::NULL)
        sleep 0.1
      end
      sleep 3

      sample = Sampler.light(pid)

      # the probe: can ordinary traffic still get through?
      probe = IO.popen([*SSH, "sh -c 'ulimit -n 65536; exec /tmp/wrk -t2 -c8 -d8s " \
                              "--timeout 10s --latency http://#{SELF_IP}:#{port}/'"],
                       err: [:child, :out], &:read)
      probe_rps = probe[/Requests\/sec:\s+([\d.]+)/, 1].to_f
      probe_p50 = probe[/50%\s+(\S+)/, 1]
      probe_err = probe[/Socket errors:.*$/].to_s.strip

      held = (JSON.parse(holder.read.lines.last.to_s) rescue {})
      holder = nil

      rows << { name: name, streams: streams,
                established: held['established'], no_events: held['streams_with_no_events'],
                events: held['events_total'], ev_min: held['events_min'],
                ev_p50: held['events_p50'],
                probe_rps: probe_rps, probe_p50: probe_p50, probe_err: probe_err,
                rss_mb: (sample[:hwm_kb] / 1024.0).round, ruby: nil,
                native: sample[:threads] }
      File.open(File.join(ROOT, 'tmp', 'sse.jsonl'), 'a') { |f| f.puts JSON.generate(rows.last) }
    ensure
      begin
        holder&.close
      rescue StandardError
      end
      system(*SSH, 'pkill -f sse_holder.rb', out: File::NULL, err: File::NULL)
      Sampler.kill_tree(pid)
      sleep 3
    end
  end
end

puts
hdr = format('%-13s %8s %8s %9s %9s %10s %10s %8s %8s',
             'config', 'streams', 'estab', 'ev/stream', 'dead', 'probe r/s', 'probe p50', 'RSS MB', 'native')
puts hdr
puts '-' * hdr.size
rows.each do |r|
  per = r[:established].to_i.zero? ? 0 : (r[:events].to_i / r[:established].to_f).round(1)
  puts format('%-13s %8d %8s %9s %9s %10.0f %10s %8s %8s',
              r[:name], r[:streams], r[:established], per, r[:no_events],
              r[:probe_rps], r[:probe_p50] || '-', r[:rss_mb], r[:native])
end
puts
puts "streams emit one event every 2s, held #{HOLD_SECONDS}s: ~#{(HOLD_SECONDS / 2.0).round} events/stream is healthy."
puts "'dead' counts streams that received nothing at all -- connected but never served."
puts "'probe' is 8 ordinary connections asking for / while the streams are held."
