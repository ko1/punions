# frozen_string_literal: true

# Sweep the server x ruby x scheduler grid across several scenarios and print
# one comparison table per scenario.
#
#   ruby benchmark/matrix.rb --remote                     # single-process grid
#   ruby benchmark/matrix.rb --remote --grid workers      # 8-process grid
#   ruby benchmark/matrix.rb --scenarios idle             # one scenario
#   ruby benchmark/matrix.rb --render tmp/matrix-*.jsonl  # re-print without re-running
#
# Every row is a separate `benchmark/bench.rb --json` run, so a configuration that
# fails costs one row and not the sweep. Raw rows are appended to
# tmp/matrix-<timestamp>.jsonl as they complete.

require 'json'
require 'optparse'
require 'fileutils'
require 'rbconfig'

ROOT = File.expand_path('..', __dir__)

RUBIES = {
  '4.0'    => RbConfig.ruby,                               # stock release
  'master' => '/home/ko1/ruby/install/mnfixrel/bin/ruby'   # with ruby/ruby#18328
}.freeze

# The single-process grid isolates the concurrency architecture. Note that MRI's
# GVL means one process uses about one core for Ruby code whatever the server
# does, so these rows are a comparison of architectures, not of machines.
SINGLE = [
  { name: 'pumany',      server: 'pumany', ruby: 'master', mn: '1'  },
  { name: 'pumany',      server: 'pumany', ruby: 'master', mn: nil  },
  { name: 'pumany',      server: 'pumany', ruby: '4.0',    mn: '1'  },
  { name: 'pumany',      server: 'pumany', ruby: '4.0',    mn: nil  },
  { name: 'puma t=8',    server: 'puma',   ruby: 'master', mn: '1',  flags: %w[--puma-threads 8:8] },
  { name: 'puma t=8',    server: 'puma',   ruby: 'master', mn: nil,  flags: %w[--puma-threads 8:8] },
  { name: 'puma t=8',    server: 'puma',   ruby: '4.0',    mn: '1',  flags: %w[--puma-threads 8:8] },
  { name: 'puma t=8',    server: 'puma',   ruby: '4.0',    mn: nil,  flags: %w[--puma-threads 8:8] },
  # Puma's own answer to I/O-bound work is a bigger pool, so measure that too
  { name: 'puma t=64',   server: 'puma',   ruby: 'master', mn: '1',  flags: %w[--puma-threads 64:64] },
  { name: 'puma t=64',   server: 'puma',   ruby: 'master', mn: nil,  flags: %w[--puma-threads 64:64] },
  # falcon is fibre-based: one Ruby thread, so M:N has nothing to schedule.
  # Run it under both settings to confirm that rather than assume it.
  { name: 'falcon',      server: 'falcon', ruby: 'master', mn: '1'  },
  { name: 'falcon',      server: 'falcon', ruby: 'master', mn: nil  },
  { name: 'falcon',      server: 'falcon', ruby: '4.0',    mn: nil  }
].freeze

# Production shape: 8 processes over the 8 pinned cores, which is how all three
# servers are actually deployed.
WORKERS = [
  { name: 'pumany w=8',       server: 'pumany', ruby: 'master', mn: '1', flags: %w[--workers 8] },
  { name: 'pumany w=8',       server: 'pumany', ruby: 'master', mn: nil, flags: %w[--workers 8] },
  { name: 'puma w=8 t=8',     server: 'puma',   ruby: 'master', mn: '1', flags: %w[--workers 8 --puma-threads 8:8] },
  { name: 'puma w=8 t=8',     server: 'puma',   ruby: 'master', mn: nil, flags: %w[--workers 8 --puma-threads 8:8] },
  { name: 'falcon c=8',       server: 'falcon', ruby: 'master', mn: nil, flags: %w[--workers 8] },
  { name: 'pumany w=8',       server: 'pumany', ruby: '4.0',    mn: '1', flags: %w[--workers 8] },
  { name: 'puma w=8 t=8',     server: 'puma',   ruby: '4.0',    mn: nil, flags: %w[--workers 8 --puma-threads 8:8] },
  { name: 'falcon c=8',       server: 'falcon', ruby: '4.0',    mn: nil, flags: %w[--workers 8] }
].freeze

# How far does Puma's own answer to I/O-bound work -- a bigger pool -- actually
# go, and what does it cost? Puma's throughput ceiling is max_threads divided by
# the service time, so matching an unbounded server means provisioning a thread
# per concurrent request. The interesting column is native threads: under M:N a
# large pool no longer costs one OS thread each, which is what has historically
# kept max_threads small.
POOL = [
  { name: 'puma t=8',    server: 'puma', ruby: 'master', mn: '1', flags: %w[--puma-threads 8:8] },
  { name: 'puma t=64',   server: 'puma', ruby: 'master', mn: '1', flags: %w[--puma-threads 64:64] },
  { name: 'puma t=256',  server: 'puma', ruby: 'master', mn: '1', flags: %w[--puma-threads 256:256] },
  { name: 'puma t=256',  server: 'puma', ruby: 'master', mn: nil, flags: %w[--puma-threads 256:256] },
  { name: 'puma t=512',  server: 'puma', ruby: 'master', mn: '1', flags: %w[--puma-threads 512:512] },
  { name: 'puma t=512',  server: 'puma', ruby: 'master', mn: nil, flags: %w[--puma-threads 512:512] },
  { name: 'puma t=256',  server: 'puma', ruby: '4.0',    mn: nil, flags: %w[--puma-threads 256:256] },
  { name: 'pumany',      server: 'pumany', ruby: 'master', mn: '1' },
  { name: 'falcon',      server: 'falcon', ruby: 'master', mn: nil }
].freeze

# The two scenarios that separate PuMaNy from the alternatives rather than from
# Puma's defaults: a blocking C extension (which the fibre scheduler cannot
# intercept) and a concurrency level above any fixed pool size.
CASE = [
  { name: 'pumany',     server: 'pumany', ruby: 'master', mn: '1' },
  { name: 'pumany',     server: 'pumany', ruby: 'master', mn: nil },
  { name: 'puma t=256', server: 'puma',   ruby: 'master', mn: '1', flags: %w[--puma-threads 256:256] },
  { name: 'puma t=64',  server: 'puma',   ruby: 'master', mn: '1', flags: %w[--puma-threads 64:64] },
  { name: 'falcon',     server: 'falcon', ruby: 'master', mn: nil }
].freeze

# Is "just raise max_threads" actually the answer? Four ways it could fail:
# the ceiling only moves rather than disappearing; a big pool buys the same tail
# latency that removing the pool did; a fixed pool provisions threads a small
# load never needs (does min:0 fix that?); and there may be a size past which
# Puma stops working at all. One config per hypothesis.
CEILING = [
  { name: 'puma 8:8',     server: 'puma',   ruby: 'master', mn: '1', flags: %w[--puma-threads 8:8] },
  { name: 'puma 64:64',   server: 'puma',   ruby: 'master', mn: '1', flags: %w[--puma-threads 64:64] },
  { name: 'puma 256:256', server: 'puma',   ruby: 'master', mn: '1', flags: %w[--puma-threads 256:256] },
  { name: 'puma 0:256',   server: 'puma',   ruby: 'master', mn: '1', flags: %w[--puma-threads 0:256] },
  { name: 'puma 0:2048',  server: 'puma',   ruby: 'master', mn: '1', flags: %w[--puma-threads 0:2048] },
  { name: 'pumany',       server: 'pumany', ruby: 'master', mn: '1' }
].freeze

SCENARIOS = {

  'hello' => { desc: 'minimal app: measures the server itself',
               args: %w[--path / --conns 64] },
  'idle'  => { desc: '5000 idle keep-alive connections held alongside the load',
               args: %w[--path / --conns 64 --idle-conns 5000] },
  'io'    => { desc: 'I/O-bound requests (100ms sleep), 256 concurrent',
               args: ['--path', '/sleep?s=0.1', '--conns', '256'] },
  'cblock' => { desc: 'blocking C extension, 256 concurrent -- the fibre scheduler cannot intercept it',
                args: ['--path', '/cblock?ms=100', '--conns', '256'] },
  'io512' => { desc: 'I/O-bound at 512 concurrent -- above any fixed pool size',
               args: ['--path', '/sleep?s=0.1', '--conns', '512'] },
  'cpu'   => { desc: 'CPU-bound requests, serialised by the GVL',
               args: ['--path', '/cpu?n=20000', '--conns', '64'] },
  'bytes' => { desc: '64KB response bodies: the write path',
               args: ['--path', '/bytes?n=65536', '--conns', '64'] }
}.freeze

opts = { scenarios: SCENARIOS.keys, duration: 8, render: nil, grid: 'single',
         reps: 1, remote: false, load_host: '192.168.2.78', self_ip: '192.168.2.76',
         taskset: '0-7' }
OptionParser.new do |o|
  o.on('--scenarios LIST', Array, "subset of #{SCENARIOS.keys.join(',')}") { |v| opts[:scenarios] = v }
  o.on('--grid NAME', 'single (default), workers, pool, case, ceiling, or all') { |v| opts[:grid] = v }
  o.on('--duration N', Integer, 'seconds per run') { |v| opts[:duration] = v }
  o.on('--reps N', Integer, 'repeat each config N times; tables show the median run and the spread') { |v| opts[:reps] = v }
  o.on('--remote', 'drive load from --load-host over ssh instead of locally') { opts[:remote] = true }
  o.on('--load-host IP') { |v| opts[:load_host] = v }
  o.on('--self-ip IP')   { |v| opts[:self_ip] = v }
  o.on('--taskset SPEC', 'cores to pin the server to') { |v| opts[:taskset] = v }
  o.on('--render FILE', 're-print tables from a previous jsonl file') { |v| opts[:render] = v }
end.parse!

def label(cfg)
  "#{cfg[:name]} / #{cfg[:ruby]} / MN=#{cfg[:mn] ? 'on' : 'off'}"
end

def render(rows, scenarios)
  scenarios.each do |name|
    scen = SCENARIOS[name]
    subset = rows.select { |r| r['scenario'] == name }
    next if subset.empty?

    puts
    puts "## #{name} -- #{scen[:desc]}"
    puts "   #{scen[:args].join(' ')}"
    puts
    header = format('%-26s %9s %9s %9s %9s %6s %8s %6s %7s %10s',
                    'config', 'req/s', 'p50', 'p99', 'max', 'CPU%', 'HWM MB',
                    'ruby', 'native', 'ctxt vol')
    puts header
    puts '-' * header.size

    # Collapse repetitions of a config to their median run and carry the spread,
    # so a figure that moved between runs cannot be read as a precise one.
    subset = subset.group_by { |r| r['label'] }.map do |_lbl, reps|
      sorted = reps.sort_by { |r| r['rps'].to_f }
      lo = sorted.first['rps'].to_f
      hi = sorted.last['rps'].to_f
      sorted[sorted.size / 2].merge(
        'reps' => reps.size,
        'spread_pct' => hi.zero? ? 0 : (((hi - lo) / hi) * 100).round
      )
    end

    best = subset.map { |r| r['rps'].to_f }.max
    subset.sort_by { |r| -r['rps'].to_f }.each do |r|
      note = if r['reps'].to_i > 1
               format(' +/-%d%%', r['spread_pct'])
             else
               best > 0 && r['rps'].to_f >= best * 0.98 ? ' *' : ''
             end
      puts format('%-26s %9.0f %9s %9s %9s %6.0f %8.1f %6s %7s %10s%s',
                  r['label'], r['rps'].to_f, r['p50'] || '-', r['p99'] || '-',
                  r['lat_max'] || '-', r['cpu_pct'].to_f, (r['hwm_mb'] || r['rss_mb']).to_f,
                  r['ruby_threads'] || '-', r['native_threads'] || '-',
                  r['ctxt_vol'] || '-', note)
    end
    subset.each do |r|
      note = r['error'] || (r['non2xx'].to_i > 0 ? "#{r['non2xx']} non-2xx" : nil) ||
             (r['errors'].to_s.empty? ? nil : r['errors'])
      puts "   ! #{r['label']}: #{note}" if note
    end
  end
  puts
  puts '* = within 2% of the best throughput in that scenario'
end

if opts[:render]
  render(File.readlines(opts[:render]).map { |l| JSON.parse(l) }, opts[:scenarios])
  exit
end

configs = case opts[:grid]
          when 'single'  then SINGLE
          when 'workers' then WORKERS
          when 'pool'    then POOL
          when 'case'    then CASE
          when 'ceiling' then CEILING
          when 'all'     then SINGLE + WORKERS + POOL + CASE
          else abort "unknown --grid #{opts[:grid]}"
          end

FileUtils.mkdir_p File.join(ROOT, 'tmp')
outfile = File.join(ROOT, 'tmp', "matrix-#{opts[:grid]}-#{Time.now.strftime('%Y%m%d-%H%M%S')}.jsonl")
rows = []

common = ['--duration', opts[:duration].to_s]
common += ['--taskset', opts[:taskset]] if opts[:taskset]
common += ['--load-host', opts[:load_host], '--self-ip', opts[:self_ip]] if opts[:remote]

total = opts[:scenarios].size * configs.size
n = 0

opts[:scenarios].each do |name|
  scen = SCENARIOS.fetch(name)
  configs.each do |cfg|
    n += 1
    lbl = label(cfg)
    warn "[#{n}/#{total}] #{name}: #{lbl}"

    cmd = [RbConfig.ruby, File.join(ROOT, 'benchmark/bench.rb'), '--json',
           '--server', cfg[:server], '--ruby', RUBIES.fetch(cfg[:ruby]),
           *common, *scen[:args], *(cfg[:flags] || [])]
    cmd += ['--mn', cfg[:mn]] if cfg[:mn]

    opts[:reps].times do |rep|
      out = IO.popen(cmd, err: File::NULL, &:read)
      row =
        begin
          JSON.parse(out.lines.last.to_s)
        rescue StandardError => e
          { 'error' => "run failed (#{e.class})" }
        end
      row['scenario'] = name
      row['label'] = lbl
      row['rep'] = rep
      rows << row
      File.open(outfile, 'a') { |f| f.puts JSON.generate(row) }

      # Let the previous run's sockets drain out of TIME_WAIT before the next
      # one starts, so a sweep does not end up measuring its own wake.
      sleep 5
    end
  end
end

render(rows, opts[:scenarios])
puts
puts "raw rows: #{outfile}"
