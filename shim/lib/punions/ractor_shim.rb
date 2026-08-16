# frozen_string_literal: true

# Maps the Ractor API onto Thread + Queue, so code written against Ractors --
# the cable layer and every game in examples/ -- runs unmodified on a backend
# that has no Ractors: pumany's thread-per-connection server, or plain Puma
# with its pool. It lives beside cable/ rather than inside one server because
# every non-Ractor backend needs exactly this.
#
# This file is the experiment: the claim is that message-passing code written
# under Ractor's constraints ports DOWN to shared-memory threads for free,
# because the actor discipline (own your state, communicate by message) is a
# strict subset of what threads allow. The reverse port -- thread code with
# shared state moving up to Ractors -- is the direction that costs (see the
# 149-constants freeze in punicorn/lib/punicorn.rb).
#
# The mapping, one line each:
#
#   Ractor.new(*a) { }        Thread with a per-thread inbox Queue
#   Ractor.receive            pop the current thread's inbox
#   ractor.send(msg)          push to that actor's inbox
#   Ractor::Port              a Queue anyone can push to, the creator pops
#   Ractor.shareable_lambda   the lambda itself
#   Ractor.make_shareable     the object itself (one heap; nothing to freeze)
#   Ractor.atomically         just yield (single GVL is the atomicity)
#
# What is lost is exactly one thing: parallelism. Every actor and every
# connection now shares one GVL -- which is invisible to the I/O-bound games
# and fatal to /fractal, whose whole purpose is to show the difference.
module Punions
  module RactorShim
    # Raised-into-real-classes: shim code raises Ractor::ClosedError so the
    # rescue clauses in the unmodified cable/game code keep working.
    class Port
      def initialize(name: nil)
        @q = Queue.new
      end

      def send(msg)
        @q.push(msg)
        self
      rescue ClosedQueueError
        raise Ractor::ClosedError
      end
      alias << send

      def receive
        v = @q.pop
        raise Ractor::ClosedError if v.nil? && @q.closed?

        v
      end

      def close = @q.close
      def closed? = @q.closed?
    end

    class Actor
      INBOX_KEY = :pumany_ractor_shim_inbox

      def initialize(*args, name: nil, &block)
        @inbox = Queue.new
        inbox = @inbox
        @thread = Thread.new do
          Thread.current[INBOX_KEY] = inbox
          Thread.current.name = name if name
          block.call(*args)
        end
        @thread.report_on_exception = true
      end

      def send(msg)
        @inbox.push(msg)
        self
      rescue ClosedQueueError
        raise Ractor::ClosedError
      end
      alias << send

      def value = @thread.value
      def name = @thread.name

      def self.current_inbox
        Thread.current[INBOX_KEY] or
          raise "Ractor.receive outside a shim actor (thread #{Thread.current.name.inspect})"
      end
    end

    def self.install!
      Ractor.singleton_class.class_eval do
        define_method(:new) do |*args, name: nil, &block|
          Actor.new(*args, name: name, &block)
        end
        define_method(:receive) do
          q = Actor.current_inbox
          v = q.pop
          raise Ractor::ClosedError if v.nil? && q.closed?

          v
        end
        define_method(:shareable_lambda) { |&b| b }
        define_method(:shareable_proc) { |&b| b }
        define_method(:make_shareable) { |obj, copy: false| obj }
        define_method(:shareable?) { |_obj| true }
        define_method(:atomically) { |&b| b.call }
      end
      Ractor.send(:remove_const, :Port) if Ractor.const_defined?(:Port, false)
      Ractor.const_set(:Port, Port)
    end
  end
end
