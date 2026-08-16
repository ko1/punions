# frozen_string_literal: true

# Reading resource usage out of a server process *tree*, shared by bench.rb and
# memory.rb. A tree rather than a process because falcon always supervises
# workers and puma/pumany do in cluster mode.
module Sampler
  HZ = 100 # Linux USER_HZ

  module_function

  def pid_tree(pid)
    seen = [pid]
    queue = [pid]
    until queue.empty?
      p = queue.shift
      Dir.glob("/proc/#{p}/task/*/children").each do |f|
        File.read(f).split.map(&:to_i).each do |c|
          next if seen.include?(c)
          seen << c
          queue << c
        end
      rescue Errno::ENOENT, Errno::ESRCH
        next
      end
    end
    seen
  end

  # Cheap: no per-thread walk. Safe to call repeatedly while a server holds
  # thousands of threads, where the full sample would mean thousands of reads.
  #
  # RSS is summed over the tree, which double counts pages shared copy-on-write
  # between a supervisor and its workers.
  def light(pid)
    rss = hwm = threads = 0
    pid_tree(pid).each do |p|
      status = File.read("/proc/#{p}/status") rescue next
      rss     += status[/VmRSS:\s*(\d+)/, 1].to_i
      # VmHWM is the peak RSS the kernel has ever seen for the process, so
      # reading it once at the end beats sampling for a peak and cannot miss a
      # spike between ticks. Summed over a tree it is an upper bound, since the
      # workers' peaks need not coincide.
      hwm     += status[/VmHWM:\s*(\d+)/, 1].to_i
      threads += status[/Threads:\s*(\d+)/, 1].to_i
    end
    { rss_kb: rss, hwm_kb: hwm, threads: threads }
  end

  # Adds CPU time and context switches. The switch counters in
  # /proc/<pid>/status are per *thread* (the main one), not process-wide, so
  # they have to be summed over the task dir -- which also means a delta across
  # two samples is only meaningful while the thread set is stable. Threads that
  # exit between samples take their counts with them and can make a delta
  # negative; callers should treat that as "not measurable here".
  def full(pid)
    rss = hwm = threads = vol = nonvol = ticks = 0
    found = false

    pid_tree(pid).each do |p|
      begin
        status = File.read("/proc/#{p}/status")
        stat   = File.read("/proc/#{p}/stat").split
      rescue Errno::ENOENT, Errno::ESRCH
        next
      end
      found = true
      rss     += status[/VmRSS:\s*(\d+)/, 1].to_i
      hwm     += status[/VmHWM:\s*(\d+)/, 1].to_i
      threads += status[/Threads:\s*(\d+)/, 1].to_i
      ticks   += stat[13].to_i + stat[14].to_i

      Dir.children("/proc/#{p}/task").each do |tid|
        t = File.read("/proc/#{p}/task/#{tid}/status")
        vol    += t[/voluntary_ctxt_switches:\s*(\d+)/, 1].to_i
        nonvol += t[/nonvoluntary_ctxt_switches:\s*(\d+)/, 1].to_i
      rescue Errno::ENOENT, Errno::ESRCH
        next
      end
    end

    found ? { rss_kb: rss, hwm_kb: hwm, threads: threads, vol_ctxt: vol,
              nonvol_ctxt: nonvol, cpu_ticks: ticks } : nil
  end

  def kill_tree(pid)
    victims = pid_tree(pid)
    victims.each { |p| Process.kill('TERM', p) rescue nil }

    reaped = false
    50.times do
      begin
        break (reaped = true) if Process.waitpid(pid, Process::WNOHANG)
      rescue Errno::ECHILD
        reaped = true
        break
      end
      sleep 0.1
    end

    unless reaped
      victims.each { |p| Process.kill('KILL', p) rescue nil }
      Process.wait(pid) rescue nil
    end
  end
end
