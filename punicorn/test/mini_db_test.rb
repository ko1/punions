# frozen_string_literal: true

# MiniDB: the database-as-a-Ractor. No server involved; the DB actor and its
# client handle are the whole system under test.
#
#   ruby test/mini_db_test.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
Warning[:experimental] = false
require_relative '../../examples/ws/mini_db'
require 'fileutils'

DIR = File.expand_path('tmp_minidb_test', __dir__)
FileUtils.rm_rf(DIR)
PATH = File.join(DIR, 'db.marshal')

$failures = 0

def check(name)
  ok, detail = yield
  puts "  #{ok ? 'ok  ' : 'FAIL'} #{name}#{detail ? "  (#{detail})" : ''}"
  $failures += 1 unless ok
rescue StandardError => e
  puts "  FAIL #{name}  #{e.class}: #{e.message}"
  $failures += 1
end

puts 'MiniDB tests'
db = MiniDB.start(PATH)

check 'set / get / del round-trip' do
  db.set('a', 'hello')
  db.set('h', { 'x' => [1, 2, 3] })
  got = db.get('h')
  db.del('a')
  [db.get('a').nil? && got == { 'x' => [1, 2, 3] } && got.frozen?, got.inspect]
end

check 'fire-and-forget write is visible to the next read' do
  stale = 0
  2000.times do |i|
    db.set('k', i)
    stale += 1 if db.get('k') != i
  end
  [stale.zero?, "#{stale} stale"]
end

check 'incr' do
  db.del('n')
  db.incr('n')
  [db.incr('n', 5) == 6, db.get('n').inspect]
end

check 'insert / count / where with a shareable-lambda predicate' do
  db.insert('runs', { 'name' => 'alice', 'r' => 30, 'kills' => 4 })
  db.insert('runs', { 'name' => 'bob',   'r' => 55, 'kills' => 1 })
  db.insert('runs', { 'name' => 'carol', 'r' => 12, 'kills' => 9 })
  hits = db.where('runs') { |row| row['kills'] > 3 }
  [db.count('runs') == 3 && hits.map { |h| h['name'] }.sort == %w[alice carol],
   hits.map { |h| h['name'] }.inspect]
end

check 'top n by field, descending' do
  top = db.top('runs', 'r', 2)
  [top.map { |t| t['name'] } == %w[bob alice], top.map { |t| t['r'] }.inspect]
end

check 'trim keeps the best n rows' do
  db.insert('scores', { 'v' => 1 })
  db.insert('scores', { 'v' => 9 })
  db.insert('scores', { 'v' => 5 })
  db.trim('scores', 'v', 2)
  left = db.all('scores').map { |r| r['v'] }.sort
  [left == [5, 9] && db.count('scores') == 2, left.inspect]
end

check 'setnx wins once, then loses until expiry' do
  first  = db.setnx('lock', 'a', ex: 0.3)
  second = db.setnx('lock', 'b', ex: 0.3)
  val = db.get('lock')
  sleep 0.5
  third = db.setnx('lock', 'c')
  [first == true && second == false && val == 'a' && third == true, "#{first}/#{second}/#{val}/#{third}"]
end

check 'ttl: set with ex expires; without ex it does not' do
  db.set('tmp', 'soon gone', ex: 0.4)
  db.set('perm', 'stays')
  before = db.get('tmp')
  ttl = db.ttl('tmp')
  sleep 0.6
  [before == 'soon gone' && ttl && ttl.between?(0.1, 0.4) &&
   db.get('tmp').nil? && db.get('perm') == 'stays' && db.ttl('perm').nil?,
   "ttl was #{ttl.inspect}"]
end

check 'expire adds a deadline to an existing key' do
  db.set('later', 1)
  db.expire('later', 0.3)
  had = !db.ttl('later').nil?
  sleep 0.5
  [had && db.get('later').nil?, "ttl set: #{had}"]
end

check 'incr on an expired key starts over' do
  db.set('cnt', 100, ex: 0.2)
  sleep 0.4
  [db.incr('cnt') == 1, db.get('cnt').inspect]
end

check 'persistence: a fresh actor on the same path sees the data' do
  db.set('durable', 'still here', ex: 60) # a live TTL must survive the restart
  db.flush # synchronous: returns only after the snapshot is on disk
  db2 = MiniDB.start(PATH)
  ttl = db2.ttl('durable')
  [db2.get('durable') == 'still here' && db2.count('runs') == 3 &&
   ttl && ttl > 50 && db2.get('tmp').nil?,
   "runs=#{db2.count('runs')} ttl=#{ttl.inspect}"]
end

FileUtils.rm_rf(DIR)
puts $failures.zero? ? "\nall checks passed" : "\n#{$failures} check(s) failed"
exit($failures.zero? ? 0 : 1)
