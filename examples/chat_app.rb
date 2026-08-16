# frozen_string_literal: true

# Chat with rooms, presence, whispers and typing indicators. The boring app,
# deliberately included: it carries the sharing patterns the flashy ones do not.
#
# Three distinct shapes of "users sharing information" live here:
#
#   remembered state   the history + roster actor. It never touches the broker;
#                      it is only the memory, replayed to joiners via transmit.
#   room-wide          ordinary broadcast on the room stream ("chat:lobby"),
#                      made up on the fly per room name.
#   user-to-user       each connection also subscribes to its own private
#                      stream ("chat:user:<id>"); a whisper is a broadcast to a
#                      stream with exactly one subscriber. No actor involved --
#                      routing by stream name is the delivery mechanism.
#   ephemeral          typing notices: broadcast, never stored. Presence of a
#                      pattern is also the absence of one -- not everything
#                      needs the actor.
require 'json'

CHAT_HISTORY = 50

CHAT = Ractor.new(name: 'chat-history') do
  rooms  = Hash.new { |h, k| h[k] = [] } # room -> last messages
  roster = Hash.new { |h, k| h[k] = {} } # room -> { id -> [name, color] }
  loop do
    msg = Ractor.receive
    case msg[0]
    when :log
      _, room, entry = msg
      log = rooms[room]
      log << entry
      log.shift(log.size - CHAT_HISTORY) if log.size > CHAT_HISTORY
    when :join
      _, room, id, name, color = msg
      roster[room][id] = [name, color]
    when :leave
      _, room, id = msg
      roster[room].delete(id)
      roster.delete(room) if roster[room].empty?
    when :hello
      # One reply carrying everything a joiner needs; frozen so it crosses
      # back without a copy.
      _, room, port = msg
      port.send(JSON.generate(
        'log' => rooms.fetch(room, []),
        'roster' => roster.fetch(room, {}).map { |id, (n, c)| { 'id' => id, 'name' => n, 'color' => c } }
      ).freeze)
    end
  end
end

class ChatChannel < Punions::Cable::Channel
  def subscribed
    stream_from stream
    stream_from inbox # private stream: whispers to this user land here

    CHAT.send([:join, room, uid, handle, color])
    port = Ractor::Port.new
    CHAT.send([:hello, room, port])
    transmit(JSON.parse(port.receive).merge('t' => 'hello', 'you' => uid))

    broadcast stream, 't' => 'join', 'id' => uid, 'name' => handle, 'color' => color
  end

  def unsubscribed
    CHAT.send([:leave, room, uid])
    broadcast stream, 't' => 'leave', 'id' => uid, 'name' => handle
  end

  def speak(data)
    body = data['body'].to_s.strip[0, 500]
    return if body.empty?

    entry = { 't' => 'msg', 'name' => handle, 'color' => color, 'body' => body, 'at' => epoch }
    broadcast stream, entry
    CHAT.send([:log, room, entry])
  end

  # User-to-user: broadcast to the target's private stream. The sender gets a
  # transmit echo so both ends see the exchange; nobody else can, because
  # nobody else subscribes to that stream.
  def whisper(data)
    to = data['to'].to_s[0, 16]
    body = data['body'].to_s.strip[0, 500]
    return if to.empty? || body.empty?

    broadcast "chat:user:#{to}",
              't' => 'dm', 'from' => handle, 'fromId' => uid, 'color' => color,
              'body' => body, 'at' => epoch
    transmit('t' => 'dm_echo', 'to' => to, 'body' => body, 'at' => epoch)
  end

  def typing(_data)
    broadcast stream, 't' => 'typing', 'id' => uid, 'name' => handle
  end

  private

  def room
    r = params['room'].to_s.downcase.gsub(/[^a-z0-9_-]/, '')
    r.empty? ? 'lobby' : r[0, 24]
  end

  def stream = "chat:#{room}"
  def inbox = "chat:user:#{uid}"

  def uid
    u = params['id'].to_s.gsub(/[^a-zA-Z0-9]/, '')[0, 16]
    u.empty? ? "anon#{object_id}" : u
  end

  def handle
    n = params['name'].to_s.strip[0, 14]
    n.empty? ? 'anon' : n
  end

  def color = params['color'].to_s[0, 20]

  def epoch = Process.clock_gettime(Process::CLOCK_REALTIME).to_i
end
