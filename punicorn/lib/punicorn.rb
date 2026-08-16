# frozen_string_literal: true

require 'rbconfig'

# Punicorn -- one Ractor per connection.
#
# PuMaNy asked whether M:N threads let a Rack server drop its thread pool. It
# does, but a process still serves about one core's worth of Ruby, because every
# thread shares one GVL. Punicorn asks the next question: a Ractor has its own
# GVL, so does the same one-per-connection shape scale across cores?
#
# What made this buildable rather than theoretical is that Puma's HTTP layer is
# already Ractor-clean. Its C parser declares rb_ext_ractor_safe(true), and of
# the 149 constants reachable from Puma only four resist freezing -- two log
# queues, a LogWriter holding STDOUT, and a mutable configuration hash. None is
# on the connection path. See README for what was verified and what it costs.
module Punicorn
  VERSION = '0.1.0'

  PUMA_ROOT = File.expand_path('../../puma', __dir__)

  def self.native_thread_count
    File.read('/proc/self/status')[/Threads:\s*(\d+)/, 1].to_i
  rescue SystemCallError
    -1
  end

  def self.ractor_count
    Ractor.count
  rescue StandardError
    -1
  end
end

[
  # Native extensions, built per ruby ABI by tools/ into the shared build dir:
  # puma's parser and ws_mask, used by the cable layer.
  File.expand_path("../../build/#{RUBY_ENGINE}-#{RbConfig::CONFIG['ruby_version']}", __dir__),
  File.join(Punicorn::PUMA_ROOT, 'lib'),
  # The WebSocket/Cable protocol layer, shared with the thread backend.
  File.expand_path('../../cable/lib', __dir__)
].each do |dir|
  $LOAD_PATH.unshift dir if File.directory?(dir) && !$LOAD_PATH.include?(dir)
end

# Load eagerly and in dependency order.
#
# Not because a connection Ractor cannot require -- it can, and it can trigger an
# autoload too; Ractor._require delegates to the main Ractor. The reason is the
# freeze pass below: it can only freeze constants that exist when it runs. A file
# loaded later, by a connection, brings in constants nobody has frozen, and the
# next Ractor to read one gets Ractor::IsolationError. Loading everything first
# is what makes that pass complete.
require 'puma'
require 'puma/null_io'
require 'puma/io_buffer'
require 'puma/const'
require 'puma/client'
require 'puma/client_env'
require 'puma/response'
require 'puma/log_writer'

module Punicorn
  # Freeze the Puma constants a connection touches.
  #
  # A non-main Ractor may not read a constant holding a mutable object, and Puma
  # has a handful: a NullIO used as the empty request body, a header lookup
  # table, a couple of version strings. Freezing them at boot is enough.
  #
  # Four constants cannot be frozen -- two log queues, a LogWriter holding
  # STDOUT, and Configuration::DEFAULTS. Nothing on the connection path reads
  # them; logging goes through a Ractor of its own (see punicorn/logger.rb).
  #
  # This runs before the rackup file is loaded and so cannot see the Puma files
  # that loading pulls in -- Configuration, Cluster and Plugins are all defined
  # later. bin/punicorn calls this again once the app is up, which is what makes
  # the warning below able to fire at all.
  UNSHAREABLE_LOG_CONSTANTS = %w[
    Puma::ErrorLogger::LOG_QUEUE
    Puma::LogWriter::LOG_QUEUE
    Puma::LogWriter::DEFAULT
    Puma::Configuration::DEFAULTS
  ].freeze

  # Private constants are invisible to Module#constants, so the scan below
  # cannot find them and they have to be named. A string module_eval is what
  # gives the constant lookup the right lexical scope to see them at all.
  # `grep -rn private_constant` over puma/lib finds the current set.
  PRIVATE_CONSTANTS = {
    'Puma::ClientEnv' => %w[HTTP_ON_VALUES],
    'Puma::Client' => %w[IPV4_MAPPED_IPV6_PREFIX]
  }.freeze

  def self.make_private_constants_shareable!
    PRIVATE_CONSTANTS.each do |mod_name, names|
      mod = Object.const_get(mod_name)
      names.each do |const|
        mod.module_eval("Ractor.make_shareable(#{const})", __FILE__, __LINE__)
      rescue StandardError => e
        warn "punicorn: could not freeze #{mod_name}::#{const}: #{e.class}"
      end
    end
  end

  def self.make_puma_shareable!
    make_private_constants_shareable!
    skipped = []
    walk = lambda do |mod, seen|
      next if seen.include?(mod)
      seen << mod

      mod.constants(false).each do |name|
        value = begin
          mod.const_get(name, false)
        rescue StandardError
          next
        end

        if value.is_a?(Module)
          walk.call(value, seen) if value.name&.start_with?('Puma')
        elsif !Ractor.shareable?(value)
          begin
            Ractor.make_shareable(value)
          rescue Ractor::Error, Ractor::IsolationError
            skipped << "#{mod}::#{name}"
          end
        end
      end
    end
    walk.call(Puma, [])

    unexpected = skipped - UNSHAREABLE_LOG_CONSTANTS
    unless unexpected.empty?
      warn "punicorn: these Puma constants could not be frozen and may break a " \
           "connection Ractor if reached: #{unexpected.join(', ')}"
    end
    skipped
  end
end

Punicorn.make_puma_shareable!

require_relative 'punicorn/server'
