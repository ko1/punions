# frozen_string_literal: true

module Punicorn
  # One Ractor owns the log streams; every connection sends it strings.
  #
  # Puma logs through a LogWriter that a whole worker shares, and its error path
  # drains `Puma::ErrorLogger::LOG_QUEUE` -- a constant holding a Thread::Queue.
  # A non-main Ractor may not read a constant holding a mutable object, so that
  # path raises Ractor::IsolationError *from inside the logger*, which replaces
  # whatever exception was being reported. Every masked backtrace ending at
  # error_logger.rb:101 is that.
  #
  # The queue is not the problem -- Ractor.send is a queue. Reaching one through
  # shared mutable state is. So the queue moves into a Ractor of its own: a
  # Ractor handle is shareable, strings are copied on send, and one writer means
  # lines from N connections cannot interleave mid-line.
  module Logger
    # Sent to stop the logger; anything else is a [stream, string] pair.
    STOP = :__punicorn_stop__

    def self.start
      Ractor.new(name: 'logger') do
        loop do
          msg = Ractor.receive
          break if msg == STOP

          stream, text = msg
          io = stream == :err ? $stderr : $stdout
          begin
            io.write("#{text}\n")
            io.flush unless io.sync
          rescue Errno::EPIPE, Errno::EBADF, IOError, Errno::EINVAL
            # the stream is gone; keep serving connections regardless
          end
        end
        :stopped
      end
    end
  end

  # The LogWriter substitute a connection hands to Puma::Response.
  #
  # Only the methods Puma::Response actually calls are implemented -- `log`,
  # `write`, `debug`, `debug_error`, `unknown_error`. Formatting happens here, in
  # the connection's own Ractor, so the logger Ractor is never the bottleneck and
  # never needs to see an exception object (which would not be shareable anyway).
  class RactorLogWriter
    def initialize(sink, debug: ENV.key?('PUMA_DEBUG'))
      @sink = sink
      @debug = debug
    end

    def log(str)     = emit(:out, str)
    def write(str)   = emit(:out, str)
    def debug(str)   = @debug ? emit(:err, "% #{str}") : nil
    def debug_error(err, req = nil, text = '') = @debug ? error(err, req, text) : nil
    def unknown_error(err, req = nil, text = '') = error(err, req, text)

    # Puma::LogWriter exposes these; nothing on the connection path calls them,
    # but Response may touch them on hijack paths.
    def error(err, req = nil, text = '')
      emit(:err, format_error(err, req, text))
    end

    def format_error(err, req, text)
      where = req.respond_to?(:env) && req.env ? " (#{req.env['REQUEST_METHOD']} #{req.env['PATH_INFO']})" : ''
      trace = err.backtrace ? err.backtrace.join("\n") : '<no backtrace available>'
      "#{text}#{where}: #{err.message} (#{err.class})\n#{trace}"
    end

    private

    def emit(stream, text)
      @sink.send([stream, text.to_s].freeze)
      nil
    rescue Ractor::ClosedError
      # the logger stopped first, during shutdown
      nil
    end
  end
end
