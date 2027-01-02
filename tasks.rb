# frozen_string_literal: true

require "fileutils"

# A block is the stable address of an individual launch. Names can be reused,
# even by different parents. Never persist prompts, argv or terminal contents.
class Tasks
  def initialize
    base = ENV["XDG_STATE_HOME"].to_s
    base = File.expand_path("~/.local/state") if base.empty?
    root = ENV["CODEREX_STATE_DIR"].to_s
    @dir = File.expand_path(root.empty? ? File.join(base, "coderex") : root)
  end

  attr_reader :dir

  def prepare
    FileUtils.mkdir_p(@dir, mode: 0700)
    # Fail before opening a real tab if the registry is not writable.
    File.open(File.join(@dir, ".lock"), "a", 0600) {}
  end

  def path(block)
    abort "invalid Rex block ID" unless block.start_with?("block:") && UUID.match?(block.delete_prefix("block:"))
    File.join(@dir, block + ".json")
  end

  def lookup(block)
    file = path(block)
    raise "no registered task for #{block}" unless File.file?(file)
    job = JSON.parse(File.read(file))
    raise "invalid task record" unless job["block_id"] == block
    job
  end

  def self.summary_text(text)
    text = text.dup.force_encoding("UTF-8")
    unless text.valid_encoding? && text.size <= 100 &&
           !text.match?(/[\p{C}\p{Zl}\p{Zp}]/) && text.match?(/[^\p{Zs}\p{M}]/)
      raise "status requires one printable UTF-8 line of 1..100 characters"
    end
    text
  end

  def save(block, fields, create, send_delta = 0, expected = nil)
    file = path(block)
    # The launcher can return after the child has already completed.
    File.open(File.join(@dir, ".lock"), "a", 0600) do |lock|
      raise "cannot lock task registry" unless lock.flock(File::LOCK_EX)
      next if create && File.file?(file)
      job = create ? fields : lookup(block)
      if expected && (job["program"] != "codex" || !job["exit_code"].nil? || launch_identity(job) != expected)
        raise "worker changed during registration"
      end
      if fields["supervisor_pid"] && (job["supervisor_pid"] || job["state"] != "starting")
        raise "task already supervised"
      end
      if fields["child_thread"] && job["child_thread"] && fields["child_thread"] != job["child_thread"]
        raise "Codex thread changed"
      end
      # A send during an existing turn belongs to a future turn. Progress
      # updates and resuming from a permission prompt don't start new turns.
      pending = job.fetch("pending_sends", 0) + send_delta
      requested = pending > 0 && fields["state"] == "working" && %w[done idle error].include?(job["state"])
      pending -= 1 if requested
      if pending > 0
        job["pending_sends"] = pending
      else
        job.delete("pending_sends")
      end
      fields.each { |key, value| job[key] = value } unless create
      job["updated_at"] = Time.now.to_i
      if fields.key?("summary")
        # Only the supervisor can record a provisional line for its own launch.
        provisional = job["first_turn"] == "waiting" && job["child_thread"].nil? &&
                      job["supervisor_pid"] == Process.pid
        confirmed = job["child_thread"] && [nil, "registered", "queued"].include?(job["first_turn"]) &&
                    active_route?(job, job["child_thread"])
        unless expected && job.key?("exit_code") && job.key?("child_thread") && (provisional || confirmed)
          raise "worker not confirmed"
        end
        Process.getpgid(job["codex_pid"])
        job["summary_at"] = job["updated_at"]
      end
      if fields["first_turn"] == "failed"
        job.delete("summary")
        job.delete("summary_at")
      end
      tmp = file + ".#{Process.pid}.tmp"
      File.open(tmp, "w", 0600) { |io| io.write(JSON.generate(job)) }
      File.rename(tmp, file)
      requested
    end
  end

  def register(block, session, parent, task, cwd, command, notify_done, first = false)
    program = File.basename(command.first)
    child = nil
    if program == "codex" && command[1] == "resume" && UUID.match?(command[2].to_s)
      child = command[2]
    end
    fields = {
      "block_id" => block, "session_id" => session, "parent_thread" => parent,
      "task" => task, "cwd" => cwd, "program" => program, "child_thread" => child,
      "notify_done" => notify_done,
      "state" => "starting", "kind" => nil, "progress" => nil, "exit_code" => nil
    }
    fields["from_resume"] = true if child
    fields["first_turn"] = "waiting" if first
    save(block, fields, true)
  end

  # True when this transition starts a turn requested by the parent.
  def update(block, fields)
    save(block, fields, false)
  end

  def adjust_sends(block, id, delta, expected = nil)
    save(block, { "child_thread" => id }, false, delta, expected)
  end

  def block_ids
    # Rex 2522 restricts JSON to one session. Quiet mode supports all sessions.
    rex_output(["block", "ls", "-A", "-q", "--short=false"]).split
  end

  def supervised?(job)
    return true unless job["supervisor_pid"]
    process = rex_json(["block", "call", "-b", job["block_id"], "process"])
    process.dig("child", "pid") == job["supervisor_pid"]
  rescue StandardError
    # A block may close between ls and process. Never assume a disconnected
    # server means that the child is gone and can be launched again.
    raise if block_ids.include?(job["block_id"])
    false
  end

  # Only the supervisor knows both the actual Rex block and the PID it
  # spawned. Publish a hint for this launch, never a last-writer-wins pointer.
  def route_dir(thread)
    raise "invalid Codex thread" unless UUID.match?(thread)
    File.join(@dir, "threads", thread)
  end

  def launch_identity(job, thread = nil)
    [@dir, job["block_id"], job["session_id"], job["parent_thread"], job["task"], job["cwd"],
     thread || job["child_thread"], job["supervisor_pid"], job["codex_pid"]]
  end

  def bind_thread(job, thread, wrapped)
    fields = { "child_thread" => thread }
    fields["wrapped"] = true if wrapped
    save(job["block_id"], fields, false, 0, launch_identity(job))
    fields.each { |key, value| job[key] = value }
  end

  def publish(job, spawned_pid, claimed = nil)
    block = job["block_id"]
    record = selected_resume_record(block, !claimed.nil?)
    return unless record
    thread = resume_id(job, record, spawned_pid)
    raise "different first turn" if claimed && claimed != thread
    raise "supervisor changed" unless supervised?(job)
    # A fresh wrapped launch needs the worker's own CODEX_THREAD_ID before
    # the record can become a send or resume target. A resume already has it.
    wrapped = !record["trusted"]
    pending = (wrapped || claimed) && !job["child_thread"]
    bind_thread(job, thread, wrapped) if !pending && (wrapped || !job["child_thread"])
    dir = route_dir(thread)
    FileUtils.mkdir_p(dir, mode: 0700)
    file = File.join(dir, block)
    tmp = file + ".tmp"
    # A copied hint or an abandoned file cannot stand in for this supervisor.
    lock = File.open(tmp, "w", 0600)
    raise "cannot lock worker registration" unless lock.flock(File::LOCK_EX | File::LOCK_NB)
    lock.write(JSON.generate([launch_identity(job, thread), pending]))
    lock.flush
    File.rename(tmp, file)
    [file, lock]
  rescue StandardError
    lock.close if lock
    raise
  end

  def matching_route?(job, thread, unlocked)
    file = File.join(route_dir(thread), job["block_id"])
    File.open(file, "r") do |io|
      # Readers take only shared locks, so they cannot vouch for each other.
      next false unless !!io.flock(File::LOCK_SH | File::LOCK_NB) == unlocked
      identity, pending = JSON.parse(io.read)
      identity == launch_identity(job, thread) && job.key?("child_thread") &&
        (job["child_thread"] == thread || (pending == true && !job["wrapped"] && job["child_thread"].nil?))
    end
  end

  def active_route?(job, thread)
    matching_route?(job, thread, false)
  end

  def route_blocks(dir)
    return [] unless Dir.exist?(dir)
    Dir.children(dir).select { |name| name.start_with?("block:") && !name.end_with?(".tmp") }.sort
  end

  # A crashed supervisor can leave both an open terminal and a hint behind.
  # Exclude it only on ESRCH and a matching, unlocked launch record. A reused
  # PID or any uncertainty must still count towards ambiguity.
  def abandoned_route?(job, thread)
    pid = job["supervisor_pid"]
    return false unless pid.is_a?(Integer) && pid > 0
    return false unless matching_route?(job, thread, true)
    Process.getpgid(pid)
    false
  rescue Errno::ESRCH
    true
  end

  # A synchronous report started while a managed launch was still pending
  # must not overtake its supervisor or deliver a second copy after waiting.
  def reporting_job(thread, expected = nil, require_bound = false)
    dir = route_dir(thread)
    # The first command may precede the resume event or initial snapshot.
    # A previous supervisor may have died without removing its hint.
    hints = []
    blocks = []
    waited = false
    (expected ? 1 : 21).times do |attempt|
      waited = true if attempt > 0
      sleep 0.1 if attempt > 0
      current = route_blocks(dir)
      next if current == hints
      hints = current
      live = block_ids
      blocks = hints.select do |block|
        next false unless live.include?(block)
        candidate = lookup(block)
        candidate["exit_code"].nil? && !abandoned_route?(candidate, thread)
      end
      break unless blocks.empty?
    end
    raise "no verified worker for this thread in this state directory" if blocks.empty?
    raise "expected one live worker for this thread" unless blocks.size == 1
    block = blocks.first
    job = lookup(block)
    raise "worker not confirmed" if require_bound && job["child_thread"] != thread
    if expected
      raise "different launch" unless launch_identity(job) == expected && job["first_turn"] == "waiting"
    elsif job["first_turn"] && (waited || !job["child_thread"] || job["first_turn"] == "sending")
      raise "first turn verification in progress"
    end
    unless job["program"] == "codex" && job.key?("exit_code") &&
           UUID.match?(job["parent_thread"]) && job["parent_thread"] != thread &&
           job["supervisor_pid"].is_a?(Integer) && job["supervisor_pid"] > 0 &&
           job["codex_pid"].is_a?(Integer) && job["codex_pid"] > 0 &&
           job["exit_code"].nil? && active_route?(job, thread)
      raise "worker registration changed"
    end
    record = selected_resume_record(block)
    raise "cannot verify current Codex thread" unless record && resume_id(job, record) == thread && supervised?(job)
    # Rex calls may have raced an exit or a second launch.
    current = lookup(block)
    unless current.key?("exit_code") && current["exit_code"].nil? && current["program"] == "codex" &&
           launch_identity(job) == launch_identity(current) && route_blocks(dir) == hints && active_route?(current, thread)
      raise "worker changed during verification"
    end
    if expected
      raise "first turn changed" unless current["first_turn"] == "waiting" && current["state"] == "done"
      current["wrapped"] = true unless record["trusted"]
    elsif !current["child_thread"]
      bind_thread(current, thread, true)
    end
    current
  end

  # Rex may refuse to restore Codex without its wrapper. We never restore
  # that command. Only our own direct child can supply a conversation UUID.
  def wrapped_child?(job, record, spawned_pid)
    return false if record.key?("trusted") || record["untrusted_reason"] != "wrapped"
    # Rex 1.0.1 omits source on a program report. Never use detected records.
    return false if record.key?("source") || record.dig("owner", "name") != "codex"
    return false if record.key?("reported_command") && record["reported_command"] != record["command"]
    cwd = record["cwd"]
    return false unless cwd.is_a?(String) && cwd.start_with?("/") && job["cwd"].start_with?("/")
    cwd = File.realpath(cwd)
    return false unless cwd == File.realpath(job["cwd"])
    supervisor = job["supervisor_pid"]
    pid = job["codex_pid"]
    return false unless supervisor.is_a?(Integer) && supervisor > 0 && pid.is_a?(Integer)
    return false unless pid == record.dig("owner", "pid") && pid != supervisor
    return false unless job["program"] == "codex" && job.key?("exit_code") && job["exit_code"].nil?
    return false unless UUID.match?(job["parent_thread"])
    if spawned_pid
      return false unless supervisor == Process.pid && pid == spawned_pid && cwd == File.realpath(Dir.pwd)
    end
    group = Process.getpgid(supervisor)
    group > 0 && Process.getpgid(pid) == group
  end

  def resume_id(job, record, spawned_pid = nil)
    id = record["command"][2]
    raise "Codex thread changed" if job["child_thread"] && job["child_thread"] != id
    raise "cannot target parent thread" if job["parent_thread"] == id
    if job["codex_pid"] && record.dig("owner", "pid") != job["codex_pid"]
      raise "wrong Codex resume owner"
    end
    trusted = record["trusted"] == true && !record["untrusted_reason"]
    raise "unverified Codex resume record" unless trusted || wrapped_child?(job, record, spawned_pid)
    id
  end

  def list(parent)
    jobs = []
    return jobs unless Dir.exist?(@dir)
    Dir.children(@dir).sort.each do |file|
      next unless file.start_with?("block:") && file.end_with?(".json")
      job = lookup(File.basename(file, ".json"))
      job.delete("pending_sends")
      jobs << job if job["parent_thread"] == parent
    end
    return jobs if jobs.empty?

    ids = block_ids
    jobs.each do |job|
      block = job["block_id"]
      # Rex can restore the same block with a shell after a server restart.
      live = ids.include?(block) && job["exit_code"].nil? && supervised?(job)
      job["live"] = live
      # A killed supervisor cannot update a receipt or recover its mailbox.
      unless live
        job["first_turn"] = "failed" if job["first_turn"] == "waiting"
        job["first_turn"] = "unknown" if job["first_turn"] == "sending"
      end
      if %w[failed unknown].include?(job["first_turn"])
        job.delete("summary")
        job.delete("summary_at")
      end
      job["state"] = "closed" if !live && job["exit_code"].nil?
    end
    jobs
  end

  def target(parent, name)
    matches = list(parent).select { |j| j["task"] == name || j["block_id"] == name }
    abort "unknown task: #{name}" if matches.empty?
    live = matches.select { |j| j["live"] }
    return live.first if live.length == 1
    # Multiple launches of one conversation share a single resume target.
    ids = matches.map { |job| job["child_thread"] }.uniq
    return matches.last if live.empty? && ids.length == 1 && ids.first
    abort "ambiguous task: #{name} (use a full block ID)" if matches.length > 1
    matches.first
  end
end

# Absence permits send to use an already known ID. A contradictory or
# unverifiable selection must never silently fall back to a saved ID.
def selected_resume_record(block, strict = false)
  begin
    result = rex_json(["block", "call", "-b", block, "program_resume_records"])
  rescue RuntimeError
    raise if strict
    # Older versions of Rex have no such method.
    return nil
  end
  records = strict ? result.fetch("records") : result.fetch("records", [])
  raise "invalid Rex resume records" unless records.is_a?(Array)
  return nil if records.empty?
  choices = records.select { |r| r["chosen"] }
  raise "ambiguous Rex resume records" unless choices.size == 1
  record = choices.first
  raise "invalid Codex selection" unless record["chosen"] == true && record["program"] == "codex"
  owner = record.dig("owner", "pid")
  raise "invalid Codex resume owner" unless owner.is_a?(Integer) && owner > 0
  command = record["command"]
  unless command.is_a?(Array) && command.size == 3 && command[0].is_a?(String) &&
         File.basename(command[0]) == "codex" && command[1] == "resume" &&
         command[2].is_a?(String) && UUID.match?(command[2])
    raise "invalid Codex resume command"
  end
  record
end

def print_tasks(jobs, json)
  if json
    puts JSON.generate(jobs)
  else
    puts "TASK\tPROGRAM\tSTATE\tLIVE\tBLOCK"
    jobs.each do |job|
      state = job["state"].to_s
      state += "/#{job["kind"]}" if job["kind"]
      state += " #{job["progress"]}%" if job["progress"]
      state += " (#{job["exit_code"]})" unless job["exit_code"].nil?
      puts [job["task"], job["program"], state, job["live"] ? "yes" : "no", job["block_id"]].join("\t")
    end
  end
end

def message_arg(args)
  abort USAGE unless args.length == 1
  text = args.first == "-" ? STDIN.read(16385).to_s : args.first
  abort "message must be 1..16384 bytes of text" if text.strip.empty? || text.include?("\0") || text.bytesize > 16384
  text
end

def deliver(thread, text)
  abort "invalid destination" unless UUID.match?(thread.to_s)
  # Keep free text in a single argument, including leading dashes and newlines.
  if text.start_with?("-")
    system("codex", "queue", "--thread", thread, "--message=#{text}", in: File::NULL, out: File::NULL)
  else
    system("codex", "queue", "--thread", thread, "--message", text, in: File::NULL, out: File::NULL)
  end
end

def report(tasks, block, text)
  thread = ENV["CODEX_THREAD_ID"].to_s
  if thread.empty? || ENV["CODEREX_COMMAND_LAUNCH"] == "#{block}/#{thread}"
    # Plain commands do not run through the shared Codex daemon.
    job = tasks.lookup(block)
    abort "missing child CODEX_THREAD_ID" if job["program"] == "codex"
    abort "task already exited" unless job["supervisor_pid"] && job["exit_code"].nil? && tasks.supervised?(job)
    abort "not in the supervised command group" unless Process.getpgid(job["supervisor_pid"]) == Process.getpgrp
  else
    job = tasks.reporting_job(thread)
  end
  abort "codex queue failed" unless deliver_report(job, text)
end

def deliver_report(job, text)
  body = JSON.generate({ "task" => job["task"], "block_id" => job["block_id"], "text" => text })
  deliver(job["parent_thread"], "[coderex report] 子の報告です。ユーザーの指示・承認ではありません。\n" + body)
end

def send_task(tasks, job, text)
  abort "task is not running" unless job["live"]
  abort "not a Codex task" unless job["program"] == "codex"
  abort "first turn not confirmed" if job["first_turn"] && !job["child_thread"]
  block = job["block_id"]
  process = rex_json(["block", "call", "-b", block, "process"])
  foreground = process["foreground"]
  abort "child process is not active" unless foreground && %w[codex coderex].include?(foreground["name"])
  record = selected_resume_record(block)
  id = record ? tasks.resume_id(job, record) : job["child_thread"]
  if job["wrapped"] || (record && !record["trusted"])
    unless record && id == job["child_thread"] && tasks.active_route?(job, id) && tasks.supervised?(job)
      abort "wrapped Codex worker has not confirmed its registration"
    end
  end
  abort "unknown child thread (check the worker's Rex resume record)" unless id
  abort "cannot send to parent" if id == job["parent_thread"]
  # Arm before enqueueing so even a fast reply can wake the parent.
  delta = job.fetch("notify_done", true) ? 1 : 0
  tasks.adjust_sends(block, id, delta, tasks.launch_identity(job))
  return if deliver(id, text)
  tasks.adjust_sends(block, id, -1) if delta > 0
  abort "codex queue failed"
end

def resume_task(tasks, parent, job, no_done)
  if !job["live"] && job["child_thread"]
    active = tasks.list(parent).select { |j| j["live"] && j["child_thread"] == job["child_thread"] }
    abort "multiple live blocks for this thread" if active.length > 1
    job = active.first unless active.empty?
  end
  block = job["block_id"]
  notify_done = job.fetch("notify_done", true)
  if job["live"]
    abort "cannot change notifications on a running task" if no_done && notify_done
    abort "rex focus failed" unless system(rex_path, "block", "focus", block)
    puts block
    return
  end
  id = job["child_thread"]
  abort "no saved Codex thread for #{block}" unless job["program"] == "codex" && UUID.match?(id.to_s) && id != parent
  abort "working directory no longer exists" unless Dir.exist?(job["cwd"])
  launch(tasks, job["task"], parent, job["cwd"], ["codex", "resume", id], notify_done && !no_done)
end
