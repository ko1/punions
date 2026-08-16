# frozen_string_literal: true

# Does the cost of a request grow with the number of live threads, and is the
# GC where it goes?
#
#   ruby benchmark/gc_cost.rb
#
# The concurrency sweep showed PuMaNy's cost per request rising from 155 us at
# 1024 connections to 381 us at 8192 -- which is why it saturates a core and
# collapses. Two candidate explanations, not separable by argument:
#
#   GC          every live thread's machine stack is a GC root, so marking is
#               O(threads). Many cheap threads are cheap in native-thread terms
#               and not cheap to collect.
#   scheduler   the M:N scheduler's own bookkeeping over a large thread set.
#
# The test holds N idle connections (N parked threads, doing nothing) and then
# runs an identical small load through a separate 64 connections. The load is
# the same every time; only the number of bystander threads changes. GC time and
# request count are read from the app, so GC us/request falls out directly. If
# the GC hypothesis holds, that number rises with N and accounts for the gap;
# if it stays flat, the cost is the scheduler's.
#
# Puma is measured alongside as the control: its thread count does not change
# with connections, so its GC per request should stay flat by construction.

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

CONFIGS = [
  ['pumany M:N', ->(port) { [MASTER, File.join(ROOT, 'pumany/bin/pumany'), '-q', '-e', 'production',
                             '-b', "tcp://0.0.0.0:#{port}"] }, { 'RUBY_MN_THREADS' => '1' }],
  ['pumany 1:1', ->(port) { [MASTER, File.join(ROOT, 'pumany/bin/pumany'), '-q', '-e', 'production',
                             '-b', "tcp://0.0.0.0:#{port}"] }, {}],
  ['puma 0:2048', ->(port) do
     abi = `#{MASTER} -rrbconfig -e 'print RUBY_ENGINE + "-" + RbConfig::CONFIG["ruby_version"]'`.strip
     [MASTER, "-I#{ROOT}/build/#{abi}", "-I#{ROOT}/puma/lib", File.join(ROOT, 'puma/bin/puma'),
      '-q', '-e', 'production', '-t', '0:2048', '-b', "tcp://0.0.0.0:#{port}"]
   end, { 'RUBY_MN_THREADS' => '1' }]
]
IDLE_LEVELS = [0, 1000, 4000, 8000]

def app_json(port, path)
  s = TCPSocket.new('127.0.0.1', port)
  s << "GET #{path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
  body = s.read.split("\r\n\r\n", 2).last
  s.close
  JSON.parse(body)
rescue StandardError
  {}
end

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
       File.join(ROOT, 'benchmark/idle_holder.rb'), "#{LOAD_HOST}:/tmp/idle_holder.rb") or
  abort 'scp failed'

rows = []
CONFIGS.each do |name, cmd_for, env|
  IDLE_LEVELS.each do |idle|
    port = 26_000 + rand(2000)
    warn "#{name} idle=#{idle}"
    log = File.join(ROOT, 'tmp', "gccost-#{port}.log")
    pid = Process.spawn(env, 'taskset', '-c', '0-7', *cmd_for.call(port),
                        File.join(ROOT, 'examples/config.ru'), out: log, err: log)
    idle_pid = nil
    begin
      next warn("  did not start, see #{log}") unless wait_for_port(port)

      if idle > 0
        system(*SSH, 'rm -f /tmp/idle_ready')
        idle_pid = Process.spawn(*SSH,
          "sh -c 'ulimit -n 65536; exec ruby /tmp/idle_holder.rb #{SELF_IP} #{port} #{idle} /tmp/idle_ready'",
          out: File::NULL, err: File::NULL)
        900.times do
          break if system(*SSH, 'test -f /tmp/idle_ready', out: File::NULL, err: File::NULL)
          sleep 0.1
        end
        sleep 2
      end

      # warm up, then measure an identical load against a changing bystander count
      system(*SSH, "sh -c 'ulimit -n 65536; exec /tmp/wrk -t4 -c64 -d3s http://#{SELF_IP}:#{port}/'",
             out: File::NULL, err: File::NULL)

      before = app_json(port, '/gcstat')
      out = IO.popen([*SSH, "sh -c 'ulimit -n 65536; exec /tmp/wrk -t8 -c64 -d10s " \
                            "--latency http://#{SELF_IP}:#{port}/'"], err: [:child, :out], &:read)
      after = app_json(port, '/gcstat')
      cpu = Sampler.full(pid)

      reqs = out[/(\d+) requests in /, 1].to_i
      rps  = out[/Requests\/sec:\s+([\d.]+)/, 1].to_f
      gc_ms = after['time_ms'].to_i - before['time_ms'].to_i
      gcs   = after['count'].to_i - before['count'].to_i

      rows << { name: name, idle: idle, rps: rps, requests: reqs,
                gc_ms: gc_ms, gc_count: gcs,
                gc_us_per_req: reqs.zero? ? nil : (gc_ms * 1000.0 / reqs).round(1),
                ms_per_gc: gcs.zero? ? nil : (gc_ms.to_f / gcs).round(2),
                ruby_threads: after['ruby_threads'], native: cpu && cpu[:threads] }
      File.open(File.join(ROOT, 'tmp', 'gc_cost.jsonl'), 'a') { |f| f.puts JSON.generate(rows.last) }
    ensure
      if idle_pid
        Process.kill('TERM', idle_pid) rescue nil
        Process.wait(idle_pid) rescue nil
        system(*SSH, 'pkill -f idle_holder.rb', out: File::NULL, err: File::NULL)
      end
      Sampler.kill_tree(pid)
      sleep 3
    end
  end
end

puts
hdr = format('%-13s %7s %9s %9s %9s %9s %8s %8s', 'config', 'idle',
             'req/s', 'GC us/req', 'GC ms', 'GCs', 'ms/GC', 'ruby')
puts hdr
puts '-' * hdr.size
rows.each do |r|
  puts format('%-13s %7d %9.0f %9s %9d %9d %8s %8s',
              r[:name], r[:idle], r[:rps], r[:gc_us_per_req] || '-', r[:gc_ms],
              r[:gc_count], r[:ms_per_gc] || '-', r[:ruby_threads])
end
puts
puts 'identical 64-connection load in every row; only the number of parked'
puts 'bystander threads changes. GC us/req rising with idle = marking is O(threads).'
