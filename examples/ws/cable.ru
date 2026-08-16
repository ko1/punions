# frozen_string_literal: true

# Cable example app. Run with:
#
#   bin/punicorn --cable examples/ws/cable.ru
#
# Channels are defined here, in the main Ractor, before the server boots --
# Server#start_cable freezes the channel table at boot, so a class defined
# after that would be invisible to connections. Per-connection state lives in
# instance variables; nothing class-level is mutable.

class EchoChannel < Punions::Cable::Channel
  def echo(data)
    transmit(data)
  end

  # Raises on purpose: the tests use it to prove a handler exception is
  # reported and survived, not fatal to the connection.
  def boom(_data)
    raise 'kaboom'
  end
end

class ChatChannel < Punions::Cable::Channel
  def subscribed
    stream_from "chat:#{params['room'] || 'lobby'}"
  end

  def speak(data)
    broadcast "chat:#{params['room'] || 'lobby'}", { 'body' => data['body'] }
  end
end

# Rejects everything; exercises the reject_subscription path.
class PrivateChannel < Punions::Cable::Channel
  def subscribed
    reject
  end
end

# A CPU-heavy action, for confirming that handlers on different connections
# actually run on different cores (the point of one Ractor per connection).
class WorkChannel < Punions::Cable::Channel
  def calculate(data)
    n = (data['n'] || 200_000).to_i
    acc = 0
    n.times { |i| acc += i * i }
    transmit('result' => acc)
  end
end

DEMO = File.read(File.expand_path('cable_demo.html', __dir__)).freeze

run Ractor.shareable_lambda { |env|
  case env['PATH_INFO']
  when '/'
    [200, { 'content-type' => 'text/html' }, [DEMO]]
  else
    [404, { 'content-type' => 'text/plain' }, ['not found']]
  end
}
