# frozen_string_literal: true

# Benchmark app for Punicorn, deliberately kept parallel to pumany's so the two
# can be compared directly.
#
# The one difference is the constraint that shapes everything about Punicorn:
# **the app must be shareable between Ractors**. It runs inside the connection's
# Ractor, which may not see a mutable object belonging to anyone else. So it is
# built with Ractor.shareable_lambda and closes over nothing that is not frozen.
#
# That rules out Rails, and every gem holding mutable module state. Punicorn is
# an experiment about the concurrency model, not a server you can point at an
# existing application -- see README.
#
#   GET  /              "Hello, world!", no work at all: measures the server
#   GET  /sleep?s=0.1   sleeps: a request that is nearly all I/O wait
#   GET  /cpu?n=20000   burns CPU: where per-Ractor GVLs should show real gain
#   GET  /bytes?n=1024  N bytes of body
#   GET  /stats         Ractor and native thread counts

require 'json'
require 'digest'
# Loaded up front so /trim does not pay for it mid-request. A connection Ractor
# could require it itself -- Ractor._require delegates to main -- but it cannot
# then *call* Fiddle, which is not Ractor-safe. See /trim.
require 'fiddle'

run Ractor.shareable_lambda { |env|
  path = env['PATH_INFO']
  query = env['QUERY_STRING'].to_s

  case path
  when '/'
    [200, { 'content-type' => 'text/plain' }, ['Hello, world!']]

  when '/sleep'
    sleep((query[/s=([\d.]+)/, 1] || '0.1').to_f)
    [200, { 'content-type' => 'text/plain' }, ['slept']]

  when '/cpu'
    n = (query[/n=(\d+)/, 1] || '20000').to_i
    acc = 0
    n.times { |i| acc += i * i }
    [200, { 'content-type' => 'text/plain' }, [acc.to_s]]

  when '/bytes'
    n = (query[/n=(\d+)/, 1] || '1024').to_i
    [200, { 'content-type' => 'application/octet-stream' }, ['x' * n]]

  when '/stream'
    n = (query[/n=(\d+)/, 1] || '5').to_i
    [200, { 'content-type' => 'text/plain' }, Enumerator.new { |y| n.times { |i| y << "chunk #{i}\n" } }]

  when '/echo'
    # Also exercises the request-body paths inside a Ractor: StringIO under
    # MAX_BODY, Tempfile above it, and Puma's chunked decoder.
    data = env['rack.input'].read
    [200, { 'content-type' => 'application/json' },
     [JSON.generate(bytes: data.bytesize, sha1: Digest::SHA1.hexdigest(data))]]

  when '/alloc'
    # The counterpart to /cpu: the same order of CPU time, but spent allocating
    # rather than in the interpreter loop. /cpu deliberately allocates nothing,
    # which makes it a clean test of the GVL and a poor model of real Ruby work
    # -- rendering, serialising and building objects are what web applications
    # actually do with a core. This one goes through the GC, which is the part
    # that differs most between a shared heap and a heap per Ractor.
    # ballast=1 gives this Ractor a large live set, the way a real application
    # has one after booting. Heap size follows the live set and GC frequency
    # follows heap size, so a lean Ractor collects more often for the same
    # amount of garbage -- this flag tests whether that is the whole story.
    Ractor[:ballast] ||= Array.new(400_000) { |i| "ballast #{i}" } if query.include?('ballast=1')
    n = (query[/n=(\d+)/, 1] || '2000').to_i
    rows = Array.new(n) { |i| { id: i, name: "row #{i}", tags: %w[a b c] } }
    [200, { 'content-type' => 'text/plain' }, [rows.size.to_s]]

  when '/ensure'
    # A handler with cleanup in an ensure block, which is where an application
    # releases a database connection, a distributed lock, or a temporary file.
    #
    # Puma can force a thread that outlasts shutdown to unwind -- raise
    # ForceShutdown, then Thread#kill -- and both run ensure. A Ractor has
    # neither, so at shutdown_timeout the process simply leaves. Whether that
    # loses the ensure is the whole question of whether Ractors need a kill, and
    # this endpoint answers it: the marker file exists only if ensure ran.
    # spin=1 burns CPU instead of sleeping. sleep is interruptible and says
    # little on its own; the question is whether a Ractor that is not waiting on
    # anything can still be unwound.
    #
    # There is deliberately no probe here for a Ractor blocked inside a C call
    # with the GVL released. Two attempts failed the same way -- libc sleep(3)
    # and usleep(3) are both interrupted by Ruby's own timer signals and return
    # immediately, so the handler finished before the signal under test arrived.
    # A loop of short sleeps would be interruptible between iterations and prove
    # nothing. It would not distinguish anything anyway: a thread inside a
    # GVL-released C call is equally unreachable by Thread#kill, so Puma has no
    # answer for that case either.
    marker = query[/file=([^&]+)/, 1] || '/tmp/claude-1000/ensure-marker'
    secs = (query[/s=([\d.]+)/, 1] || '60').to_f
    begin
      if query.include?('spin=1')
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + secs
        acc = 0
        acc += 1 while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      else
        sleep secs
      end
      [200, { 'content-type' => 'text/plain' }, ['finished normally']]
    ensure
      File.write(marker, "ensure ran at #{Process.clock_gettime(Process::CLOCK_REALTIME)}\n") rescue nil
    end

  when '/boom'
    # Raises on purpose. Puma's own error logger drains a Thread::Queue held in
    # a constant, which a connection Ractor may not read, so routing errors
    # through it replaced every app exception with the logger's own
    # Ractor::IsolationError. This endpoint is how that stays fixed.
    raise ArgumentError, 'boom from the app'

  when '/trim'
    # RSS after a full collection, and again after handing glibc's free pages
    # back. The gap between the two is memory the Ruby heap has already released
    # but the process allocator is still holding, which is not the same thing as
    # memory the server needs -- and telling them apart is the whole question
    # when a peak-RSS column looks bad.
    #
    # The handle is opened inside this branch rather than held in a constant: a
    # Fiddle handle is not shareable, so a Ractor-shareable app cannot close
    # over one. Opening it here makes it this Ractor's own object.
    # Whatever fails here must be reported in the response body. Raising instead
    # reaches Puma's error logger, which is itself not Ractor-safe, and the
    # isolation error from the logger replaces the error that caused it.
    status = File.read('/proc/self/status')
    rss = ->(s) { s[/VmRSS:\s*(\d+)/, 1].to_i / 1024 }
    GC.start
    before = rss.call(File.read('/proc/self/status'))
    trimmed =
      begin
        libc = Fiddle.dlopen(nil)
        Fiddle::Function.new(libc['malloc_trim'], [Fiddle::TYPE_INT], Fiddle::TYPE_INT).call(0)
        rss.call(File.read('/proc/self/status'))
      rescue Exception => e # rubocop:disable Lint/RescueException
        "#{e.class}: #{e.message}"
      end
    [200, { 'content-type' => 'application/json' },
     [JSON.generate(hwm_mb: status[/VmHWM:\s*(\d+)/, 1].to_i / 1024,
                    rss_after_gc_mb: before, rss_after_trim_mb: trimmed)]]

  when '/lit'
    # Are this app's own string literals frozen? A literal whose file kept its
    # frozen_string_literal comment through to the compiler is frozen and costs
    # nothing to evaluate. One that did not is "chilled": every evaluation
    # allocates a fresh String and takes a slow path that checks an instance
    # variable. /alloc evaluates %w[a b c] six thousand times per request, so the
    # answer to this question is worth a measurable share of its runtime.
    [200, { 'content-type' => 'text/plain' },
     ["wliteral=#{%w[a b c].first.frozen?} plain=#{'x'.frozen?}"]]

  when '/gc'
    # Turn the collector off for a measurement window. Punicorn collects far more
    # often than Puma for the same work, and Ruby sweeps lazily during allocation,
    # so an unknown share of sweep cost is billed to the mutator rather than to
    # GC.stat[:time]. Running the same work with no collector at all is the only
    # way to see what remains when every collection cost is removed at once.
    off = query.include?('off')
    off ? GC.disable : GC.enable
    [200, { 'content-type' => 'text/plain' }, [off ? 'disabled' : 'enabled']]

  when '/gcstat'
    # The calling connection's own Ractor heap. Each Ractor has one, so asking
    # over a keep-alive connection that has just done work reports that work's
    # collections and nobody else's.
    # live vs available slots is what separates "this heap is sized for its live
    # set" from "this heap is pages the collector cannot give back". A heap whose
    # pages are mostly empty slots is fragmented or floored; one whose slots are
    # mostly live simply holds that much.
    #
    # The per-size-pool breakdown matters because Ruby allocates pages per pool,
    # so a Ractor holding a handful of objects in each of five pools pays a page
    # floor five times over rather than once.
    g = GC.stat
    heaps = (GC.stat_heap.map { |slot, h|
      [slot.to_s, { pages: h[:heap_eden_pages], slots: h[:heap_eden_slots],
                    live: h[:heap_live_slots], size: h[:slot_size] }]
    }.to_h rescue nil)
    [200, { 'content-type' => 'application/json' },
     [JSON.generate(time_ms: g[:time], count: g[:count], minor: g[:minor_gc_count],
                    major: g[:major_gc_count], pages: g[:heap_allocated_pages],
                    live_slots: g[:heap_live_slots], available_slots: g[:heap_available_slots],
                    empty_pages: g[:heap_empty_pages], eden_pages: g[:heap_eden_pages],
                    allocated: g[:total_allocated_objects], heaps: heaps)]]

  when '/stats'
    body = JSON.generate(
      ractors: (Ractor.count rescue -1),
      native_threads: (File.read('/proc/self/status')[/Threads:\s*(\d+)/, 1].to_i rescue -1),
      ruby_threads: Thread.list.size
    )
    [200, { 'content-type' => 'application/json' }, [body]]

  else
    [404, { 'content-type' => 'text/plain' }, ['not found']]
  end
}
