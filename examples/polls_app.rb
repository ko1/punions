# frozen_string_literal: true

# Polls: live voting, built on MiniDB. This is the app whose job is to use the
# database -- no room actor at all: **channels talk to the DB directly**, and
# every MiniDB primitive earns its place:
#
#   insert/trim   polls persist across restarts, newest 100 kept
#   incr          tallies are atomic counters; concurrent votes cannot race
#                 because they serialize through the DB actor
#   setnx + ex    the vote lock: one vote per user per poll, atomically,
#                 expiring after VOTE_LOCK seconds so you can change your mind
#   ttl           tells the client how long until it may revote
#
# Streams: 'polls:lobby' announces new polls; 'polls:<id>' carries live
# tallies for one poll. A client holds two subscriptions of the same channel
# class -- the lobby one and the currently open poll -- distinguished by the
# subscription identifier.
require 'json'
require_relative 'mini_db'

MDB = MiniDB.start(File.expand_path('data/playground.marshal', __dir__)) unless defined?(MDB)

class PollChannel < Punions::Cable::Channel
  VOTE_LOCK = 60 # seconds until a vote may be changed
  MAX_POLLS = 100

  def subscribed
    if pid
      stream_from "polls:#{pid}"
      poll = find_poll
      return reject unless poll

      transmit('t' => 'state', 'poll' => poll, 'tallies' => tallies(poll),
               'voted' => MDB.get(lock_key), 'ttl' => MDB.ttl(lock_key))
    else
      stream_from 'polls:lobby'
      transmit('t' => 'list', 'polls' => MDB.all('polls').last(30).reverse)
    end
  end

  # Lobby action: create a poll.
  def create(data)
    q = data['q'].to_s.strip[0, 120]
    opts = Array(data['opts']).map { |o| o.to_s.strip[0, 40] }.reject(&:empty?).uniq.first(6)
    return if q.empty? || opts.size < 2

    poll = { 'id' => MDB.incr('polls:seq'), 'q' => q, 'opts' => opts,
             'at' => Process.clock_gettime(Process::CLOCK_REALTIME).to_i }
    MDB.insert('polls', poll)
    MDB.trim('polls', 'id', MAX_POLLS) # a feed, not a log: newest 100 by id
    broadcast 'polls:lobby', 't' => 'new', 'poll' => poll
  end

  # Poll action: cast (or fail to re-cast) a vote.
  def vote(data)
    poll = pid && find_poll
    return unless poll

    opt = data['opt'].to_i
    return unless opt.between?(0, poll['opts'].size - 1)

    if MDB.setnx(lock_key, opt, ex: VOTE_LOCK)
      MDB.incr("polls:votes:#{pid}:#{opt}")
      broadcast "polls:#{pid}", 't' => 'tally', 'tallies' => tallies(poll)
      transmit('t' => 'accepted', 'voted' => opt, 'ttl' => VOTE_LOCK)
    else
      transmit('t' => 'already', 'voted' => MDB.get(lock_key), 'ttl' => MDB.ttl(lock_key))
    end
  end

  private

  def pid
    v = params['poll'].to_i
    v.positive? ? v : nil
  end

  def uid
    u = params['id'].to_s.gsub(/[^a-zA-Z0-9]/, '')[0, 16]
    u.empty? ? "anon#{object_id}" : u
  end

  def lock_key = "polls:voted:#{pid}:#{uid}"

  # The polls table is capped at MAX_POLLS rows, so a scan is fine. (A `where`
  # can't close over `pid` -- shareable lambdas capture nothing -- which is
  # exactly the kind of query a scan on a bounded table sidesteps.)
  def find_poll
    MDB.all('polls').find { |p| p['id'] == pid }
  end

  def tallies(poll)
    poll['opts'].each_index.map { |i| MDB.get("polls:votes:#{pid}:#{i}") || 0 }
  end
end
