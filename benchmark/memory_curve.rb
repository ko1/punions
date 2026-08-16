# frozen_string_literal: true
#
# Memory against concurrency, for the low-memory question.
#
#   ruby benchmark/memory_curve.rb
#
# Per-connection cost (benchmark/memory.rb) answers "what does holding a connection
# cost". This answers the different question a small box actually asks: at a
# given amount of concurrent work, which server fits? Two numbers move in
# opposite directions -- a server can have a low floor and a steep slope, or the
# reverse -- so the ranking depends entirely on where you sit on the curve.
require 'json'
require 'rbconfig'

ROOT = File.expand_path('..', __dir__)
MASTER = '/home/ko1/ruby/install/mnfixrel/bin/ruby'

CONFIGS = [
  ['pumany M:N',   %w[--server pumany --mn 1]],
  ['pumany 1:1',   %w[--server pumany]],
  ['puma 0:2048',  %w[--server puma --mn 1 --puma-threads 0:2048]],
  ['puma 8:8',     %w[--server puma --mn 1 --puma-threads 8:8]],
  ['falcon',       %w[--server falcon]]
]
LEVELS = [1, 8, 64, 256, 512]

rows = []
CONFIGS.each do |name, flags|
  LEVELS.each do |c|
    cmd = ['ruby', File.join(ROOT, 'benchmark/bench.rb'), '--json', '--ruby', MASTER,
           '--taskset', '0-7', '--load-host', '192.168.2.78', '--self-ip', '192.168.2.76',
           '--path', '/sleep?s=0.1', '--conns', c.to_s, '--duration', '6', *flags]
    warn "#{name} c=#{c}"
    out = IO.popen(cmd, err: File::NULL, &:read)
    r = JSON.parse(out.lines.last.to_s) rescue {}
    rows << { name: name, conns: c, hwm: r['hwm_mb'], rss: r['rss_mb'],
              base: r['rss_mb_idle'], rps: r['rps'], native: r['native_threads'] }
    sleep 3
  end
end

File.write(File.join(ROOT, 'tmp', 'memory_curve.json'), JSON.generate(rows))

puts
hdr = format('%-14s %s', 'config', LEVELS.map { |c| format('%10s', "c=#{c}") }.join)
puts hdr
puts '-' * hdr.size
CONFIGS.each do |name, _|
  cells = LEVELS.map do |c|
    r = rows.find { |x| x[:name] == name && x[:conns] == c }
    format('%10s', r && r[:hwm] ? "#{r[:hwm].round}MB" : '-')
  end
  puts format('%-14s %s', name, cells.join)
end
puts
puts 'peak RSS (VmHWM) under I/O-bound load at each concurrency level, single process'
