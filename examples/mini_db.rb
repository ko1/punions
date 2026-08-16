# frozen_string_literal: true

# MiniDB: a database as a Ractor.
#
# Where does persistent, queryable, cross-connection state live in a
# one-Ractor-per-connection server? Not in ActiveRecord (Rails is out by
# design) and not in shared objects (Ractors forbid them). It lives here: one
# Ractor owns the data, everyone else queries it by message.
#
# Three properties fall out of the actor shape for free:
#
#   read-your-writes  messages from one sender arrive in order (confirmed as an
#                     intended property of Ractor sends), so a write followed by
#                     a read is serialized without any ack -- writes are
#                     fire-and-forget. Measured: 40k write->read pairs, zero
#                     stale, with a racing writer
#   zero-copy reads   values are deep-frozen on insert; a frozen object is
#                     shareable, so replies pass references, not copies
#   queries as code   a Ractor-shareable lambda crosses into the DB Ractor and
#                     runs there, next to the data -- a stored procedure:
#                       db.where('runs') { |r| r['kills'] > 3 }
#
# Keys can expire (set(k, v, ex: seconds) / expire / ttl), Redis-style: checked
# lazily on read, swept periodically so unread dead keys do not accumulate.
# Deadlines are absolute wall-clock times, so they survive a restart.
#
# Persistence is snapshotting (Redis-RDB style, not a journal): a save writes
# the *entire* in-memory state to one file via Marshal -- temp file then
# rename, so a torn write can never eat the previous snapshot -- and boot is
# just loading that file. Saves happen on demand and every 30 s when dirty;
# the cost of the model is that a crash loses at most the writes since the
# last snapshot.
require 'json'

module MiniDB
  # Everything the client needs; frozen so the handle itself is shareable and
  # can be stored in a constant read from any Ractor.
  class Handle
    def initialize(ractor)
      @db = ractor
      freeze
    end

    # -- writes: fire-and-forget (FIFO makes them visible to later reads) -----

    def set(key, value, ex: nil) = @db.send([:set, key, value, ex, nil])
    def del(key)          = @db.send([:del, key, nil])
    def expire(key, secs) = @db.send([:expire, key, secs, nil])
    def insert(table, row) = @db.send([:insert, table, row, nil])
    # Synchronous save: returns after the snapshot is on disk. start() hooks
    # this into at_exit, because a graceful shutdown that loses the last 30
    # seconds of writes is not graceful -- found the hard way, by a restart
    # test eating a freshly created poll.
    def flush = ask([:save])
    # Keep only the best n rows by a numeric field -- the retention policy for
    # append-only tables like leaderboards, so they cannot grow without bound.
    def trim(table, field, keep) = @db.send([:trim, table, field, keep, nil])
    def save            = @db.send([:save, nil])

    # -- reads ----------------------------------------------------------------

    def get(key)     = ask([:get, key])
    def ttl(key)     = ask([:ttl, key])
    # Set only if the key is absent (or expired); true if we won. The atomic
    # form of check-then-act -- two racers cannot both win, because both race
    # through this actor's queue.
    def setnx(key, value, ex: nil) = ask([:setnx, key, value, ex])
    def incr(key, by = 1) = ask([:incr, key, by])
    def all(table)   = ask([:all, table])
    def count(table) = ask([:count, table])

    # Rows matching a predicate. The block must be Ractor-shareable -- capture
    # nothing mutable -- because it executes inside the DB Ractor.
    def where(table, &blk)
      ask([:where, table, Ractor.shareable_lambda(&blk)])
    end

    # Top n rows by a numeric field, descending.
    def top(table, field, n = 5)
      ask([:top, table, field, n])
    end

    private

    def ask(msg)
      port = Ractor::Port.new
      @db.send(msg + [port])
      port.receive
    end
  end

  def self.start(path)
    # Test seam: lets two servers (e.g. the Ractor one and the thread-shim one)
    # run the same apps without fighting over one snapshot file.
    path = ENV['MINIDB_PATH'] || path
    dir = File.dirname(path)
    require 'fileutils'
    FileUtils.mkdir_p(dir)

    db = Ractor.new(path, name: 'mini-db') do |path|
      data =
        begin
          File.exist?(path) ? Marshal.load(File.binread(path)) : nil
        rescue StandardError
          nil # corrupt snapshot: start fresh rather than refuse to boot
        end
      data ||= { 'kv' => {}, 'tables' => {} }
      data['exp'] ||= {}
      dirty = false

      table = ->(t) { data['tables'][t.to_s] ||= [] }
      reply = ->(port, value) { port&.send(value) }
      now   = -> { Process.clock_gettime(Process::CLOCK_REALTIME) }
      # Lazy expiry: consult before any read of a key; delete if past due.
      alive = lambda do |k|
        deadline = data['exp'][k]
        return true unless deadline
        return true if deadline > now.call

        data['kv'].delete(k)
        data['exp'].delete(k)
        dirty = true
        false
      end

      loop do
        op, *args, port = Ractor.receive
        case op
        when :set
          key, value, ex = args
          k = key.to_s
          data['kv'][k] = Ractor.make_shareable(value)
          ex ? data['exp'][k] = now.call + ex : data['exp'].delete(k)
          dirty = true
          reply.call(port, true)
        when :get
          k = args[0].to_s
          reply.call(port, alive.call(k) ? data['kv'][k] : nil)
        when :setnx
          key, value, ex = args
          k = key.to_s
          if alive.call(k) && data['kv'].key?(k)
            reply.call(port, false)
          else
            data['kv'][k] = Ractor.make_shareable(value)
            ex ? data['exp'][k] = now.call + ex : data['exp'].delete(k)
            dirty = true
            reply.call(port, true)
          end
        when :ttl
          k = args[0].to_s
          d = alive.call(k) ? data['exp'][k] : nil
          reply.call(port, d ? (d - now.call).round(1) : nil)
        when :expire
          k, secs = args
          k = k.to_s
          if data['kv'].key?(k) && alive.call(k)
            secs ? data['exp'][k] = now.call + secs : data['exp'].delete(k)
            dirty = true
          end
          reply.call(port, true)
        when :del
          k = args[0].to_s
          dirty = true if data['kv'].delete(k)
          data['exp'].delete(k)
          reply.call(port, true)
        when :incr
          key, by = args
          k = key.to_s
          v = (alive.call(k) ? data['kv'][k] || 0 : 0) + by
          data['kv'][k] = v
          dirty = true
          reply.call(port, v)
        when :sweep
          data['exp'].keys.each { |k| alive.call(k) }
          reply.call(port, true)
        when :insert
          t, row = args
          table.call(t) << Ractor.make_shareable(row)
          dirty = true
          reply.call(port, true)
        when :trim
          t, field, keep = args
          tbl = table.call(t)
          if tbl.size > keep
            data['tables'][t.to_s] = tbl.sort_by { |row| -(row[field] || 0) }.first(keep)
            dirty = true
          end
          reply.call(port, true)
        when :all
          reply.call(port, Ractor.make_shareable(table.call(args[0]).dup))
        when :count
          reply.call(port, table.call(args[0]).size)
        when :where
          t, pred = args
          reply.call(port, Ractor.make_shareable(table.call(t).select { |row| pred.call(row) }))
        when :top
          t, field, n = args
          rows = table.call(t).sort_by { |row| -(row[field] || 0) }.first(n)
          reply.call(port, Ractor.make_shareable(rows))
        when :save
          if dirty
            tmp = "#{path}.tmp"
            File.binwrite(tmp, Marshal.dump(data))
            File.rename(tmp, path)
            dirty = false
          end
          reply.call(port, true)
        end
      end
    end

    # Sweep and autosave, from the main Ractor -- the same one-ticker-thread
    # pattern as the game rooms.
    Thread.new do
      i = 0
      loop do
        sleep 5
        db.send([:sweep, nil])
        db.send([:save, nil]) if (i += 1) % 6 == 0
      end
    end

    handle = Handle.new(db)
    at_exit { handle.flush rescue nil }
    handle
  end
end
