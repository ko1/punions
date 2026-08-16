# frozen_string_literal: true

# One benchmark run: boot a server, optionally park a pile of idle keep-alive
# connections next to the load, drive it with a load generator, and report both
# sides -- throughput and latency from the client, threads/RSS/context
# switches/CPU sampled from the server process tree.
#
# Two modes:
#
#   remote (preferred)  load comes from another host over the LAN, so the load
#                       generator never competes with the server for CPU:
#     ruby benchmark/bench.rb --server pumany --load-host 192.168.2.78 --self-ip 192.168.2.76
#
#   local (quick check) h2load on this machine; numbers are compressed because
#                       client and server share cores:
#     ruby benchmark/bench.rb --server pumany --conns 64
#
# Remote mode needs passwordless ssh to the load host and wrk at /tmp/wrk there.
# Local mode needs h2load (nghttp2). See benchmark/matrix.rb to sweep a grid.

require 'socket'
require 'json'
require 'optparse'
require 'fileutils'
require 'rbconfig'
require_relative 'sampler'

ROOT = File.expand_path('..', __dir__)

opts = {
  server: 'pumany', ruby: RbConfig.ruby, mn: nil, max_cpu: nil,
  conns: 64, threads: 8, duration: 8, idle: 0, path: '/',
  port: 22000 + rand(2000), app: File.join(ROOT, 'examples/config.ru'),
  puma_threads: nil, workers: 1, json: false,
  load_host: nil, load_key: '/home/ko1/.ssh/cc_bench', self_ip: '192.168.2.76',
  taskset: nil, env_name: 'production'
}

OptionParser.new do |o|
  o.on('--server NAME', 'pumany (default), punicorn, puma or falcon') { |v| opts[:server] = v }
  o.on('--ruby PATH',   'ruby the SERVER runs on') { |v| opts[:ruby] = v }
  o.on('--mn VALUE',    'RUBY_MN_THREADS for the server; 1 enables the M:N scheduler') { |v| opts[:mn] = v }
  o.on('--max-cpu N',   'RUBY_MAX_CPU for the server: ceiling on native threads under M:N') { |v| opts[:max_cpu] = v }
  o.on('--conns N',     Integer,
       'ACTIVE connections: the load generator holds these open and drives requests through them') { |v| opts[:conns] = v }
  o.on('--idle-conns N', '--idle N', Integer,
       'IDLE connections: opened, one request completed, then left open and silent for the whole run. ' \
       'They generate no load; they measure what it costs the server merely to hold a connection ' \
       '(a Reactor registration for Puma, a parked Ruby Thread for PuMaNy, a fibre for falcon)') { |v| opts[:idle] = v }
  o.on('--duration N',  Integer, 'seconds of measured load (a warmup runs first)') { |v| opts[:duration] = v }
  o.on('--path PATH',   'endpoint to request; see examples/config.ru for what each one isolates') { |v| opts[:path] = v }
  o.on('--threads N',   Integer, 'CLIENT-side load generator threads. Nothing to do with the server') { |v| opts[:threads] = v }
  o.on('--puma-threads SPEC', 'min:max thread pool size, e.g. 8:8. Puma only; PuMaNy has no pool') { |v| opts[:puma_threads] = v }
  o.on('--workers N',   Integer, 'server processes: puma/pumany -w N, falcon --count N') { |v| opts[:workers] = v }
  o.on('--taskset SPEC', 'pin the server to these cores, e.g. 0-7') { |v| opts[:taskset] = v }
  o.on('--load-host IP', 'run wrk on this host over ssh instead of h2load locally') { |v| opts[:load_host] = v }
  o.on('--load-key PATH', 'ssh key for the load host') { |v| opts[:load_key] = v }
  o.on('--self-ip IP',  'address the load host should connect back to') { |v| opts[:self_ip] = v }
  o.on('--port N',      Integer, 'port to bind (default: random)') { |v| opts[:port] = v }
  o.on('--json',        'emit one JSON line instead of the annotated report') { opts[:json] = true }
end.parse!

REMOTE = !opts[:load_host].nil?
BIND_HOST = REMOTE ? '0.0.0.0' : '127.0.0.1'
TARGET_HOST = REMOTE ? opts[:self_ip] : '127.0.0.1'
SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5', '-i', opts[:load_key], opts[:load_host].to_s].freeze

# --- server process ---------------------------------------------------------

bindir = File.dirname(opts[:ruby])

server_cmd =
  case opts[:server]
  when 'pumany', 'puma'
    c = [opts[:ruby]]
    if opts[:server] == 'puma'
      # puma's C extension lives in a per-ABI directory (tools/build_puma_ext.sh)
      abi = `#{opts[:ruby]} -rrbconfig -e 'print RUBY_ENGINE + "-" + RbConfig::CONFIG["ruby_version"]'`.strip
      c += ["-I#{ROOT}/build/#{abi}", "-I#{ROOT}/puma/lib", File.join(ROOT, 'puma/bin/puma')]
    else
      c << File.join(ROOT, 'pumany/bin/pumany')
    end
    c += ['-q', '-e', opts[:env_name], '-b', "tcp://#{BIND_HOST}:#{opts[:port]}"]
    c += ['-t', opts[:puma_threads]] if opts[:puma_threads]
    c += ['-w', opts[:workers].to_s] if opts[:workers] > 1
    c + [opts[:app]]
  when 'punicorn'
    # No -t/-w: one Ractor per connection is the whole design, and it is
    # single-process. --workers is therefore not accepted here rather than
    # silently ignored.
    abort '--workers is meaningless for punicorn (single process by design)' if opts[:workers] > 1

    [opts[:ruby], File.join(ROOT, 'punicorn/bin/punicorn'),
     '-q', '-b', BIND_HOST, '-p', opts[:port].to_s, opts[:app]]
  when 'falcon'
    [File.join(bindir, 'falcon'), 'serve',
     '--bind', "http://#{BIND_HOST}:#{opts[:port]}",
     '--count', opts[:workers].to_s,
     '--config', opts[:app]]
  else
    abort "unknown --server #{opts[:server]}"
  end

server_cmd = ['taskset', '-c', opts[:taskset], *server_cmd] if opts[:taskset]

env = {}
env['RUBY_MN_THREADS'] = opts[:mn].to_s if opts[:mn]
env['RUBY_MAX_CPU']    = opts[:max_cpu].to_s if opts[:max_cpu]

FileUtils.mkdir_p File.join(ROOT, 'tmp')
log = File.join(ROOT, 'tmp', "bench-#{opts[:server]}-#{opts[:port]}.log")
pid = Process.spawn(env, *server_cmd, out: log, err: log)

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

# --- server-side sampling ---------------------------------------------------

HZ = Sampler::HZ

def server_stats(port)
  s = TCPSocket.new('127.0.0.1', port)
  s << "GET /stats HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
  raw = s.read
  s.close
  JSON.parse(raw.split("\r\n\r\n", 2).last)
rescue StandardError
  {}
end

# --- load generation --------------------------------------------------------

# wrk's default 2s timeout silently truncates the latency distribution and
# reports the survivors, which makes a badly overloaded server look better than
# a merely slow one. Raise it so a queue that is genuinely seconds deep is
# reported as seconds rather than as timeouts.
WRK_TIMEOUT = '30s'

def wrk_run(ssh, url, threads, conns, duration)
  # The load host's default fd limit is 1024, well under the connection counts
  # this benchmark reaches, so raise it for wrk itself.
  IO.popen([*ssh, "sh -c 'ulimit -n 65536; exec /tmp/wrk -t#{threads} -c#{conns} " \
                  "-d#{duration}s --timeout #{WRK_TIMEOUT} --latency #{url}'"],
           err: [:child, :out], &:read)
end

def parse_wrk(out)
  dist = out[/Latency Distribution(.*?)\n\s*\d+ requests/m].to_s
  { rps:      out[/Requests\/sec:\s+([\d.]+)/, 1].to_f,
    requests: out[/(\d+) requests in /, 1].to_i,
    lat_mean: out[/Latency\s+(\S+)\s+\S+\s+\S+\s+\S+%/, 1],
    lat_max:  out[/Latency\s+\S+\s+\S+\s+(\S+)\s+\S+%/, 1],
    p50:      dist[/50%\s+(\S+)/, 1],
    p90:      dist[/90%\s+(\S+)/, 1],
    p99:      dist[/99%\s+(\S+)/, 1],
    errors:   out[/Socket errors:.*$/].to_s.strip,
    non2xx:   out[/Non-2xx or 3xx responses: (\d+)/, 1].to_i }
end

def h2load_run(url, threads, conns, duration)
  IO.popen(['h2load', '--h1', '--duration', duration.to_s,
            '-c', conns.to_s, '-t', threads.to_s, url], err: [:child, :out], &:read)
end

def parse_h2load(out)
  lat = out[/^time for request:.*$/].to_s.split(/\s+/).drop(3)
  { rps:      out[/finished in [^,]+, ([\d.]+) req\/s/, 1].to_f,
    requests: out[/(\d+) succeeded/, 1].to_i,
    lat_mean: lat[2], lat_max: lat[1], p50: nil, p90: nil, p99: nil,
    errors:   nil,
    non2xx:   out[/(\d+) failed/, 1].to_i + out[/(\d+) errored/, 1].to_i }
end

result = {}
idle_pid = nil
idle_socks = []
url = "http://#{TARGET_HOST}:#{opts[:port]}#{opts[:path]}"

begin
  abort "server did not start; see #{log}" unless wait_for_port(opts[:port])

  # Idle keep-alive connections. In remote mode they are held by a helper on the
  # load host so they are real network connections, exactly like a parked client.
  if opts[:idle] > 0
    if REMOTE
      system('scp', '-q', '-o', 'BatchMode=yes', '-i', opts[:load_key],
             File.join(ROOT, 'benchmark/idle_holder.rb'),
             "#{opts[:load_host]}:/tmp/idle_holder.rb") or abort 'scp of idle_holder failed'
      system(*SSH, 'rm -f /tmp/idle_ready')
      # The default fd limit on the load host is well under the connection
      # counts this benchmark cares about, so raise it for the holder.
      idle_pid = Process.spawn(*SSH,
        "sh -c 'ulimit -n 65536; exec ruby /tmp/idle_holder.rb " \
        "#{opts[:self_ip]} #{opts[:port]} #{opts[:idle]} /tmp/idle_ready'",
        out: File::NULL, err: File::NULL)
      600.times do
        break if system(*SSH, 'test -f /tmp/idle_ready', out: File::NULL, err: File::NULL)
        sleep 0.1
      end
    else
      opts[:idle].times do
        s = TCPSocket.new('127.0.0.1', opts[:port])
        s.sync = true
        s << "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        head = +''
        head << s.readpartial(1) until head.end_with?("\r\n\r\n")
        s.read(head[/content-length: (\d+)/i, 1].to_i)
        idle_socks << s
      end
    end
    sleep 2 # let every connection settle into its idle wait
  end

  # Warm up so JIT/allocation noise does not land inside the measured window.
  if REMOTE
    wrk_run(SSH, url, opts[:threads], opts[:conns], 2)
  else
    h2load_run(url, opts[:threads], opts[:conns], 2)
  end

  before = Sampler.full(pid)
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # Thread and memory counts only mean something while the load is running:
  # afterwards the connections are gone and so are their threads. Sample during.
  peak = { native: 0, ruby: 0, rss: 0, hwm: 0 }
  sampling = true
  sampler = Thread.new do
    while sampling
      light = Sampler.light(pid)
      peak[:native] = [peak[:native], light[:threads]].max
      # VmHWM is the kernel's own peak-RSS watermark, so it cannot miss a spike
      # between ticks; the sampled max is kept alongside it as a cross-check.
      peak[:hwm]    = [peak[:hwm], light[:hwm_kb]].max
      peak[:rss]    = [peak[:rss], light[:rss_kb]].max
      peak[:ruby]   = [peak[:ruby], server_stats(opts[:port])['ruby_threads'].to_i].max
      sleep 0.5
    end
  end

  run_load = lambda do
    REMOTE ? wrk_run(SSH, url, opts[:threads], opts[:conns], opts[:duration])
           : h2load_run(url, opts[:threads], opts[:conns], opts[:duration])
  end
  parse = ->(o) { REMOTE ? parse_wrk(o) : parse_h2load(o) }

  out = run_load.call
  load_result = parse.call(out)
  if load_result[:rps].to_f.zero?
    # A sweep occasionally loses one run to a transient on the load host. Retry
    # once, and keep the raw output either way so the failure is diagnosable
    # instead of silently becoming a zero in the table.
    warn "load produced no result, retrying once"
    sleep 3
    retry_out = run_load.call
    retry_result = parse.call(retry_out)
    if retry_result[:rps].to_f > 0
      out, load_result = retry_out, retry_result
    else
      load_result = load_result.merge(raw_output: out.to_s[0, 800])
    end
  end

  sampling = false
  sampler.join(3)
  wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  after = Sampler.full(pid)

  result = {
    server: opts[:server], ruby: opts[:ruby], mn: opts[:mn],
    workers: opts[:workers], puma_threads: opts[:puma_threads],
    conns: opts[:conns], idle: opts[:idle], path: opts[:path],
    mode: REMOTE ? 'remote' : 'local', duration_s: wall.round(2),
    **load_result,
    cpu_pct: (before && after) ? (((after[:cpu_ticks] - before[:cpu_ticks]).to_f / HZ) / wall * 100).round(1) : nil,
    hwm_mb: (peak[:hwm] / 1024.0).round(1),
    rss_mb: (peak[:rss] / 1024.0).round(1),
    native_threads: peak[:native],
    ruby_threads: peak[:ruby],
    rss_mb_idle: before && (before[:rss_kb] / 1024.0).round(1),
    native_threads_idle: before && before[:threads],
    ctxt_vol:    (before && after) && (after[:vol_ctxt] - before[:vol_ctxt]),
    ctxt_nonvol: (before && after) && (after[:nonvol_ctxt] - before[:nonvol_ctxt])
  }
ensure
  if idle_pid
    Process.kill('TERM', idle_pid) rescue nil
    Process.wait(idle_pid) rescue nil
    system(*SSH, 'pkill -f idle_holder.rb', out: File::NULL, err: File::NULL)
  end
  idle_socks.each { |s| s.close rescue nil }
  Sampler.kill_tree(pid)
end

if opts[:json]
  puts JSON.generate(result)
else
  puts "#{opts[:server]}: #{opts[:conns]} active + #{opts[:idle]} idle connections, " \
       "#{opts[:path]}, RUBY_MN_THREADS=#{opts[:mn].inspect}, " \
       "#{result[:mode]} load, #{result[:duration_s]}s"
  puts
  puts format("  %-18s %-26s %s", 'throughput', "#{result[:rps].round(1)} req/s",
              "#{result[:requests]} requests#{result[:non2xx].to_i > 0 ? ", #{result[:non2xx]} non-2xx" : ''}")
  puts format("  %-18s %-26s %s", 'latency', "mean #{result[:lat_mean]}",
              [("p50 #{result[:p50]}" if result[:p50]), ("p90 #{result[:p90]}" if result[:p90]),
               ("p99 #{result[:p99]}" if result[:p99]), "max #{result[:lat_max]}"].compact.join(', '))
  puts format("  %-18s %-26s %s", 'server CPU', "#{result[:cpu_pct]} %", '100% = one core saturated')
  puts format("  %-18s %-26s %s", 'server memory', "#{result[:hwm_mb]} MB peak",
              "VmHWM, whole process tree (sampled peak RSS #{result[:rss_mb]} MB)")
  puts format("  %-18s %-26s %s", 'ruby threads', result[:ruby_threads].to_s, 'Thread.list inside the server, under load')
  puts format("  %-18s %-26s %s", 'native threads', result[:native_threads].to_s,
              'OS threads -- M:N should keep this small however many Ruby threads there are')
  puts format("  %-18s %-26s %s", 'ctxt switches',
              "#{result[:ctxt_vol]} vol / #{result[:ctxt_nonvol]} invol",
              'kernel-visible switches; M:N moves Ruby thread switches to userland, out of this count')
  puts "  ! #{result[:errors]}" if result[:errors] && !result[:errors].empty?
end
