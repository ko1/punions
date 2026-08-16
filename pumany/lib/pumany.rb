# frozen_string_literal: true

require 'rbconfig'

# PuMaNy -- a Rack server with no worker thread pool and no Reactor.
#
# See README.md for the why. The short version: Puma's ThreadPool and Reactor
# both exist because a Ruby Thread is too expensive to spend on waiting. Ruby's
# M:N thread scheduler is a bet that it no longer is. PuMaNy takes that bet by
# giving every connection its own Ruby Thread and deleting both mechanisms,
# while reusing the rest of Puma unchanged so the two can be compared directly.
module PuMaNy
  VERSION = '0.1.0'

  # The Puma checkout PuMaNy builds on. Pinned rather than resolved through
  # RubyGems so the C extension can be rebuilt against whichever ruby is under
  # test (see tools/build_puma_ext.sh).
  PUMA_ROOT = File.expand_path('../../puma', __dir__)

  # Linux only; -1 elsewhere. Reported in Puma's stats hash, since "how many
  # native threads did all these Ruby Threads actually cost" is the number the
  # whole experiment turns on.
  def self.native_thread_count
    File.read('/proc/self/status')[/Threads:\s*(\d+)/, 1].to_i
  rescue SystemCallError
    -1
  end
end

[
  # puma's C extension, built per ruby ABI by tools/build_puma_ext.sh so that
  # several rubies can be benchmarked without rebuilding between runs
  File.expand_path("../../build/#{RUBY_ENGINE}-#{RbConfig::CONFIG['ruby_version']}", __dir__),
  File.join(PuMaNy::PUMA_ROOT, 'lib')
].each do |dir|
  $LOAD_PATH.unshift dir if File.directory?(dir) && !$LOAD_PATH.include?(dir)
end

require 'puma'
require 'puma/runner'
require_relative 'pumany/server'

module PuMaNy
  # `Puma::Runner#start_server` is the one place where both `Puma::Single` and
  # `Puma::Cluster` build their server, which makes it the only seam needed to
  # run the entire Puma CLI -- config DSL, binder, signal handling, cluster
  # mode, phased restart, control app -- on top of PuMaNy::Server.
  module RunnerPatch
    def start_server
      server = PuMaNy::Server.new(app, @events, @options)
      server.inherit_binder(@launcher.binder)
      server
    end

    # Puma warns when it detects RUBY_MN_THREADS, because M:N regresses its own
    # architecture (puma#3720). PuMaNy is built for M:N, so report the setting
    # instead of warning about it.
    def warn_ruby_mn_threads
      log "* Scheduler: RUBY_MN_THREADS=#{ENV['RUBY_MN_THREADS'].inspect} " \
          "RUBY_MAX_CPU=#{ENV['RUBY_MAX_CPU'].inspect}, " \
          "native threads at boot: #{PuMaNy.native_thread_count}"
      log "*    Threads: one Ruby Thread per connection (no pool, no reactor)"
    end
  end
end

Puma::Runner.prepend PuMaNy::RunnerPatch

# Opt-in Action Cable support (Punicorn's cable layer over the Ractor->Thread
# shim). Environment-gated so plain PuMaNy runs load none of it.
require_relative 'pumany/cable' if ENV['PUMANY_CABLE']
