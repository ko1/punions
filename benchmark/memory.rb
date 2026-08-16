# frozen_string_literal: true

# What does an idle keep-alive connection cost in memory?
#
#   ruby benchmark/memory.rb --remote
#   ruby benchmark/memory.rb --remote --counts 0,1000,5000,10000
#
# This is the question the whole PuMaNy experiment turns on. Puma registers a
# parked client in its Reactor's selector; falcon parks a fibre; PuMaNy parks a
# whole Ruby Thread. Threads are the expensive option, and the point of the
# measurement is to find out by how much, in the only unit that matters:
# marginal RSS per connection.
#
# No load is applied. Baseline RSS is measured after a warm request, then N idle
# connections are opened from the load host and RSS is measured again. The
# marginal cost is (RSS(N) - RSS(0)) / N, which cancels out the interpreter's
# fixed footprint and glibc's allocator retention -- both large on master and
# neither attributable to the server (see ~/ruby/src/trials/mnbench-2026-08).

require 'socket'
require 'json'
require 'optparse'
require 'fileutils'
require 'rbconfig'
require_relative 'sampler'

ROOT = File.expand_path('..', __dir__)

RUBIES = {
  '4.0'    => RbConfig.ruby,
  'master' => '/home/ko1/ruby/install/mnfixrel/bin/ruby'
}.freeze

CONFIGS = [
  { name: 'pumany',   server: 'pumany', ruby: 'master', mn: '1' },
  { name: 'pumany',   server: 'pumany', ruby: 'master', mn: nil },
  { name: 'pumany',   server: 'pumany', ruby: '4.0',    mn: '1' },
  { name: 'puma t=8', server: 'puma',   ruby: 'master', mn: '1', threads: '8:8' },
  { name: 'puma t=8', server: 'puma',   ruby: '4.0',    mn: nil, threads: '8:8' },
  { name: 'falcon',   server: 'falcon', ruby: 'master', mn: nil },
  { name: 'falcon',   server: 'falcon', ruby: '4.0',    mn: nil },
  # glibc keeps freed arenas per thread; capping the arena count is the standard
  # mitigation and separates allocator retention from real per-connection cost.
  { name: 'pumany arena=2', server: 'pumany', ruby: 'master', mn: '1', arena: '2' }
].freeze

opts = { counts: [0, 1000, 5000, 10_000], remote: false,
         load_host: '192.168.2.78', self_ip: '192.168.2.76',
         load_key: '/home/ko1/.ssh/cc_bench', taskset: '0-7' }
OptionParser.new do |o|
  o.on('--counts LIST', Array, 'idle connection counts') { |v| opts[:counts] = v.map(&:to_i) }
  o.on('--remote', 'hold the idle connections from --load-host') { opts[:remote] = true }
  o.on('--load-host IP') { |v| opts[:load_host] = v }
  o.on('--self-ip IP')   { |v| opts[:self_ip] = v }
  o.on('--taskset SPEC') { |v| opts[:taskset] = v }
end.parse!

SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5', '-i', opts[:load_key], opts[:load_host]].freeze
BIND = opts[:remote] ? '0.0.0.0' : '127.0.0.1'
TARGET = opts[:remote] ? opts[:self_ip] : '127.0.0.1'

def server_cmd(cfg, port, app)
  ruby = RUBIES.fetch(cfg[:ruby])
  case cfg[:server]
  when 'pumany', 'puma'
    c = [ruby]
    if cfg[:server] == 'puma'
      abi = `#{ruby} -rrbconfig -e 'print RUBY_ENGINE + "-" + RbConfig::CONFIG["ruby_version"]'`.strip
      c += ["-I#{ROOT}/build/#{abi}", "-I#{ROOT}/puma/lib", File.join(ROOT, 'puma/bin/puma')]
    else
      c << File.join(ROOT, 'pumany/bin/pumany')
    end
    c += ['-q', '-e', 'production', '-b', "tcp://#{BIND}:#{port}"]
    c += ['-t', cfg[:threads]] if cfg[:threads]
    c + [app]
  when 'falcon'
    [File.join(File.dirname(ruby), 'falcon'), 'serve',
     '--bind', "http://#{BIND}:#{port}", '--count', '1', '--config', app]
  end
end

def one_request(port)
  s = TCPSocket.new('127.0.0.1', port)
  s.sync = true
  s << "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
  s.read
  s.close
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

app = File.join(ROOT, 'examples/config.ru')
FileUtils.mkdir_p File.join(ROOT, 'tmp')
outfile = File.join(ROOT, 'tmp', "memory-#{Time.now.strftime('%Y%m%d-%H%M%S')}.jsonl")

if opts[:remote]
  system('scp', '-q', '-o', 'BatchMode=yes', '-i', opts[:load_key],
         File.join(ROOT, 'benchmark/idle_holder.rb'), "#{opts[:load_host]}:/tmp/idle_holder.rb") or
    abort 'scp of idle_holder failed'
end

rows = []
CONFIGS.each do |cfg|
  opts[:counts].each do |n|
    port = 23_000 + rand(2000)
    label = "#{cfg[:name]} / #{cfg[:ruby]} / MN=#{cfg[:mn] ? 'on' : 'off'}"
    warn "#{label}  idle=#{n}"

    env = {}
    env['RUBY_MN_THREADS'] = cfg[:mn] if cfg[:mn]
    env['MALLOC_ARENA_MAX'] = cfg[:arena] if cfg[:arena]
    cmd = server_cmd(cfg, port, app)
    cmd = ['taskset', '-c', opts[:taskset], *cmd] if opts[:taskset]
    log = File.join(ROOT, 'tmp', "memory-#{cfg[:server]}-#{port}.log")
    pid = Process.spawn(env, *cmd, out: log, err: log)

    idle_pid = nil
    idle_socks = []
    begin
      unless wait_for_port(port)
        warn "  server did not start; see #{log}"
        next
      end
      one_request(port)          # touch every code path once
      sleep 1
      base = Sampler.light(pid)

      if n > 0
        if opts[:remote]
          system(*SSH, 'rm -f /tmp/idle_ready')
          idle_pid = Process.spawn(*SSH,
            "sh -c 'ulimit -n 65536; exec ruby /tmp/idle_holder.rb " \
            "#{opts[:self_ip]} #{port} #{n} /tmp/idle_ready'", out: File::NULL, err: File::NULL)
          900.times do
            break if system(*SSH, 'test -f /tmp/idle_ready', out: File::NULL, err: File::NULL)
            sleep 0.1
          end
        else
          n.times do
            s = TCPSocket.new('127.0.0.1', port)
            s.sync = true
            s << "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
            head = +''
            head << s.readpartial(1) until head.end_with?("\r\n\r\n")
            s.read(head[/content-length: (\d+)/i, 1].to_i)
            idle_socks << s
          end
        end
        sleep 3 # let every connection settle and any growth stabilise
      end

      # VmHWM rather than current RSS: the kernel's own peak watermark, so a
      # transient spike during connection setup cannot be missed.
      held = Sampler.light(pid)
      stats = begin
        s = TCPSocket.new('127.0.0.1', port)
        s << "GET /stats HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
        j = JSON.parse(s.read.split("\r\n\r\n", 2).last)
        s.close
        j
      rescue StandardError
        {}
      end

      row = { label: label, idle: n,
              rss_base_mb: (base[:hwm_kb] / 1024.0).round(1),
              rss_held_mb: (held[:hwm_kb] / 1024.0).round(1),
              per_conn_kb: n.zero? ? nil : ((held[:hwm_kb] - base[:hwm_kb]).to_f / n).round(2),
              native_base: base[:threads], native_held: held[:threads],
              ruby_threads: stats['ruby_threads'] }
      rows << row
      File.open(outfile, 'a') { |f| f.puts JSON.generate(row) }
    ensure
      if idle_pid
        Process.kill('TERM', idle_pid) rescue nil
        Process.wait(idle_pid) rescue nil
        system(*SSH, 'pkill -f idle_holder.rb', out: File::NULL, err: File::NULL)
      end
      idle_socks.each { |s| s.close rescue nil }
      Sampler.kill_tree(pid)
    end
  end
end

puts
header = format('%-30s %6s %11s %11s %12s %8s %8s %7s',
                'config', 'idle', 'HWM base', 'HWM held', 'per conn', 'native', 'ruby', 'growth')
puts header
puts '-' * header.size
rows.each do |r|
  puts format('%-30s %6d %8.1f MB %8.1f MB %9s KB %8d %8s %6.1f MB',
              r[:label], r[:idle], r[:rss_base_mb], r[:rss_held_mb],
              r[:per_conn_kb] || '-', r[:native_held], r[:ruby_threads] || '-',
              r[:rss_held_mb] - r[:rss_base_mb])
end
puts
puts "per conn = (RSS held - RSS base) / idle connections: the marginal cost of holding one"
puts "raw rows: #{outfile}"
