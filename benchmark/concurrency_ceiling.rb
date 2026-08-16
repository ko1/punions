# frozen_string_literal: true

# Where does each server stop keeping up as concurrency rises?
#
#   ruby benchmark/concurrency_ceiling.rb
#
# The service time is deliberately long (2 s) so that the CPU is not the binding
# constraint at high concurrency: 20 000 connections against a 2 s endpoint is an
# ideal 10 000 req/s, which one Ruby process can serve. What is being tested is
# how many requests a server can hold *in flight*, not how fast it is.
#
# The diagnostic is therefore latency, not throughput. A server keeping every
# connection in flight answers in ~2 s no matter how many there are. One that has
# hit a ceiling queues, and p50 rises in proportion to how far past the ceiling
# it is -- a pool of N against C connections gives 2 s x C/N. Throughput saturates
# at N/2 either way, so throughput alone hides where the wall is.

require 'json'
require 'fileutils'
require 'rbconfig'

ROOT = File.expand_path('..', __dir__)
MASTER = '/home/ko1/ruby/install/mnfixrel/bin/ruby'
SLEEP_S = 2.0

CONFIGS = [
  ['pumany M:N',   %w[--server pumany --mn 1]],
  ['pumany 1:1',   %w[--server pumany]],
  ['puma 0:2048',  %w[--server puma --mn 1 --puma-threads 0:2048]],
  ['puma 0:20000', %w[--server puma --mn 1 --puma-threads 0:20000]],
  ['falcon',       %w[--server falcon]]
]
LEVELS = [1024, 2048, 4096, 8192, 16_384, 20_000]

rows = []
CONFIGS.each do |name, flags|
  LEVELS.each do |c|
    warn "#{name} c=#{c}"
    cmd = ['ruby', File.join(ROOT, 'benchmark/bench.rb'), '--json', '--ruby', MASTER,
           '--taskset', '0-7', '--load-host', '192.168.2.78', '--self-ip', '192.168.2.76',
           '--path', "/sleep?s=#{SLEEP_S}", '--conns', c.to_s,
           '--threads', '8', '--duration', '15', *flags]
    out = IO.popen(cmd, err: File::NULL, &:read)
    r = (JSON.parse(out.lines.last.to_s) rescue {})
    rows << r.merge('name' => name, 'level' => c)
    File.open(File.join(ROOT, 'tmp', 'concurrency_ceiling.jsonl'), 'a') { |f| f.puts JSON.generate(rows.last) }
    sleep 5
  end
end

def cell(r)
  return '    fail' if r.nil? || r['rps'].to_f.zero?
  p50 = r['p50'].to_s
  # flag the point where the server stops holding everything in flight
  secs = p50.end_with?('ms') ? p50.to_f / 1000 : p50.to_f
  mark = secs > SLEEP_S * 1.25 ? '!' : ' '
  format('%8s%s', p50, mark)
end

puts
%w[p50 rps native].each do |metric|
  hdr = format('%-14s %s', metric, LEVELS.map { |c| format('%9s', "c=#{c}") }.join)
  puts
  puts hdr
  puts '-' * hdr.size
  CONFIGS.each do |name, _|
    cells = LEVELS.map do |c|
      r = rows.find { |x| x['name'] == name && x['level'] == c }
      case metric
      when 'p50'    then cell(r)
      when 'rps'    then format('%9s', r && r['rps'].to_f > 0 ? r['rps'].round.to_s : 'fail')
      when 'native' then format('%9s', r ? r['native_threads'].to_s : '-')
      end
    end
    puts format('%-14s %s', name, cells.join)
  end
end
puts
puts "service time #{SLEEP_S}s: p50 near #{SLEEP_S}s means every connection is in flight."
puts "'!' marks a p50 more than 25% above the service time -- the server is queueing."
