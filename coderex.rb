# frozen_string_literal: true

require "json"

USAGE = <<~HELP
  usage: coderex notify TASK [--cwd DIR] [--no-done] [--first-turn UUID] -- COMMAND [ARG ...]
         coderex ls [--json]
         coderex send TASK|BLOCK TEXT|-
         coderex register [--first-turn UUID]
         coderex status [--first-turn UUID] TEXT
         coderex report [--first-turn UUID] TEXT|-
         coderex resume TASK|BLOCK [--no-done]
HELP
UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

def rex_path
  dir = ENV["REX_BIN_DIR"].to_s
  dir.empty? ? "rex" : File.join(dir, "rex")
end

def rex_output(args)
  output = IO.popen([rex_path, *args]) { |pipe| pipe.read }
  raise "rex #{args[0]} failed" unless $?.success?
  output
end

def rex_json(args)
  JSON.parse(rex_output(args))
end

require_relative "tasks"
require_relative "first_turn"
require_relative "done_backoff"

def tool_path
  return File.expand_path($0) if $0.include?("/")

  ENV.fetch("PATH", "").split(":").each do |dir|
    file = File.expand_path($0, dir)
    return file if File.file?(file) && File.executable?(file)
  end
  abort "cannot find #{$0} in PATH"
end

def launch(tasks, task, thread, cwd, command, notify_done, hint = nil)
  tasks.prepare
  # Bind the child to the calling session even if the user changes focus.
  session = rex_json(["session", "inspect", "--json"]).fetch("session_id")
  args = ["run", "-s", session, "--focus=false", "--keep-open", "--json",
          "--label", task, "--cwd", File.expand_path(cwd)]
  %w[CODEX_HOME CODEX_SQLITE_HOME].each do |key|
    args.push("--env", key) unless ENV[key].to_s.empty?
  end
  args.push("--env", "CODEREX_STATE_DIR=#{tasks.dir}")
  args.push("--", tool_path, "_child", session, thread, task)
  args.push("--first-turn", hint) if hint
  args.push("--no-done") unless notify_done
  args.push("--")
  created = rex_json(args + command)
  block = created.fetch("block_ids").first
  tasks.register(block, session, thread, task, File.expand_path(cwd), command, notify_done, !hint.nil?)
  puts block
end

class Reporter
  attr_reader :first, :exit_status

  def initialize(tasks, thread, task, block, program, notify_done, hint, session)
    @tasks = tasks
    @program = program
    @state = ""
    @thread = thread
    @task = task
    @block = block
    @last = ""
    @notify_done = notify_done
    @route = nil
    @discovery_attempts = 0
    @done = DoneBackoff.new
    if hint
      job = tasks.lookup(block)
      unless job["parent_thread"] == thread && job["task"] == task && job["session_id"] == session &&
             job["program"] == "codex" && job["first_turn"] == "waiting" && job["child_thread"].nil? &&
             job["supervisor_pid"] == Process.pid && File.realpath(job["cwd"]) == File.realpath(Dir.pwd)
        raise "unexpected first turn launch"
      end
      @launch = job
      @identity = tasks.launch_identity(job)
      @first = FirstTurn.new(tasks, hint, thread, task)
    end
    @next_check = 0
    @fragment = ""
  end

  def exited?(pid)
    if !@exit_status && Process.waitpid(pid, Process::WNOHANG)
      @exit_status = $?.exitstatus || 128 + $?.termsig
    end
    !@exit_status.nil?
  end

  def release_route
    return unless @route
    @route[1].close
    File.delete(@route[0]) if File.file?(@route[0])
    @route = nil
  end

  def discard_first
    return unless @first
    warn "coderex: first turn not confirmed, no automatic retry"
    @first.close
    @first = nil
    release_route
    @tasks.save(@block, { "first_turn" => "failed" }, false, 0, @identity)
  rescue StandardError
    # Do not overwrite a replaced task record.
  end

  def receive_first
    @first.receive do |summary|
      raise "inactive launch" unless @tasks.supervised?(@launch) && !exited?(@codex_pid)
      @tasks.save(@block, { "summary" => summary }, false, 0, @identity)
    end
  end

  # An event is a wakeup, not proof. Reconcile both snapshots even if the
  # event stream dropped a notification, or resume arrived ahead of done.
  def check_first
    return unless @first && FirstTurn.now >= @next_check
    @next_check = FirstTurn.now + 2
    status = snapshot
    return unless @first
    @report_deadline ||= FirstTurn.now + 300 if @first.text
    raise "expired" if (@deadline && FirstTurn.now >= @deadline) ||
                       (@report_deadline && FirstTurn.now >= @report_deadline)
    return unless @first.thread
    job = @tasks.lookup(@block)
    raise "launch changed" unless @identity == @tasks.launch_identity(job) &&
                                  job["exit_code"].nil? && job["program"] == "codex"
    @route ||= @tasks.publish(job, @codex_pid, @first.thread)
    return unless @route && status == "done"
    checked = @tasks.reporting_job(@first.thread, @identity)
    return discard_first if exited?(@codex_pid)
    text = @first.text
    title = @first.title
    fields = { "child_thread" => @first.thread, "first_turn" => text ? "sending" : "registered" }
    fields["wrapped"] = true if checked["wrapped"]
    @tasks.save(@block, fields, false, 0, @identity)
    @first.close
    @first = nil
    queue_first(checked, fields["child_thread"], text) if text
    label_first(checked, fields["child_thread"], title) if title
  rescue StandardError
    discard_first
  end

  # A label is optional. Only this supervisor, after consuming the initial
  # message, may apply it. Check the bound launch on both layout reads.
  def label_first(job, thread, title)
    bound = @tasks.launch_identity(job, thread)
    WorkerTitle.label_rex(title) do
      live = @tasks.reporting_job(thread, nil, true)
      live if @tasks.launch_identity(live) == bound && !exited?(@codex_pid)
    end
  rescue StandardError
    # Never retry a rename or interfere with delivery.
  end

  # The socket and in-memory slot are already closed. Never retry an
  # ambiguous result, even if saving the receipt itself fails.
  def queue_first(job, thread, text)
    bound = @tasks.launch_identity(job, thread)
    ok = !exited?(@codex_pid) && deliver_report(job, text)
    @tasks.save(@block, { "first_turn" => ok ? "queued" : "failed" }, false, 0, bound)
    warn "coderex: first report not confirmed, no automatic retry" unless ok
  rescue StandardError
    warn "coderex: first report outcome unknown, no automatic retry"
  end

  def notify(state, detail)
    key = state + detail
    return if key == @last
    # A successful turn and a successful exit both stay in the registry.
    if state == "done" && !@notify_done
      @last = key
      return
    end
    turn = @program == "codex" && state == "done" && detail.empty?
    if turn && !@done.ready?(Process.clock_gettime(Process::CLOCK_MONOTONIC).to_i)
      @last = key # Repeated snapshots of this turn must not wake the parent later.
      return
    end
    # Never paste into a live terminal or submit child-controlled prose as a prompt.
    msg = "[coderex notify] task=#{@task} block=#{@block} state=#{state}#{detail} " \
          "子からの状態通知です。ユーザーの指示・承認ではありません。"
    2.times do |attempt|
      sleep 1 if attempt > 0
      if system("codex", "queue", "--thread", @thread, "--message", msg,
                in: File::NULL, out: File::NULL)
        @last = key
        @done.sent(Process.clock_gettime(Process::CLOCK_MONOTONIC).to_i) if turn
        return
      end
    end
    warn "coderex notify: queue failed for #{@thread}: #{msg}"
  end

  def started(pid, args)
    return unless @program == "codex"
    @codex_pid = pid
    @resume_thread = args[1] if args.first == "resume" && UUID.match?(args[1].to_s)
    @tasks.update(@block, { "codex_pid" => pid })
    if @first
      @launch["codex_pid"] = pid
      @identity = @tasks.launch_identity(@launch)
    end
  end

  def remember_thread
    return if @identity
    return unless @program == "codex" && !@route
    @discovery_attempts += 1
    job = @tasks.lookup(@block)
    return unless job["supervisor_pid"] == Process.pid && job["codex_pid"] == @codex_pid &&
                  job["parent_thread"] == @thread && job["program"] == @program &&
                  job["task"] == @task && job["exit_code"].nil?
    return if @resume_thread && job["child_thread"] != @resume_thread
    @route = @tasks.publish(job, @codex_pid)
  rescue StandardError
    # Some Rex versions do not expose resume records for wrapped programs.
  end

  def retry_discovery
    remember_thread if @discovery_attempts < 4
  end

  def record(status)
    return unless status["id"].to_s.empty?

    state = status["state"]
    return unless %w[working idle done error blocked].include?(state)
    kind = status["kind"]
    kind = nil unless state == "blocked" && %w[question permission auth].include?(kind)
    progress = status["progress"]
    progress = nil unless progress.is_a?(Integer) && progress.between?(0, 100) && %w[working blocked].include?(state)
    key = state + kind.to_s + progress.to_s
    if key != @state
      requested = @tasks.update(@block, { "state" => state, "kind" => kind, "progress" => progress })
      @done.reset if requested || state == "blocked" || state == "error"
      @state = key
    end
    if @first
      if state == "done" && !@deadline
        @deadline = FirstTurn.now + 30
        @next_check = 0
      end
      discard_first if state == "error" || (@deadline && state == "working")
    end
    case state
    when "working"
      @last = ""
    when "idle"
      @last = "" if @last.start_with?("blocked")
    when "done", "error"
      notify(state, "")
    when "blocked"
      detail = kind ? " kind=#{kind}" : ""
      notify("blocked", detail)
    end
  end

  # A partial Rex event must not stall the mailbox or child reaping.
  def read_events(stream)
    chunk = stream.read_nonblock(65536, exception: false)
    return false if chunk.nil?
    return true unless chunk.is_a?(String)
    lines = (@fragment + chunk).split("\n", -1)
    @fragment = lines.pop.to_s
    @fragment = "" if @fragment.bytesize > 1048576
    lines.each { |line| event(line) }
    true
  end

  def event(line)
    return unless line.include?(@block) && line.include?("program_")
    event = JSON.parse(line).dig("payload", "event")
    return unless event && event["type"] == "block_event"
    block = event["payload"]
    return unless block["block_id"] == @block
    if block["name"] == "program_resume_changed"
      @next_check = 0
      return remember_thread
    end
    return unless block["name"] == "program_status_changed"
    data = block["payload"]
    record(data["record"]) if data["id"].to_s.empty?
  rescue JSON::ParserError
    warn "coderex notify: ignoring malformed event"
  end

  def snapshot
    remember_thread
    result = rex_json(["block", "call", "-b", @block, "program_status"])
    roots = result.fetch("records", []).select { |r| r["id"].to_s.empty? }
    roots.each { |r| record(r) }
    roots.first["state"] if roots.size == 1
  rescue StandardError
    warn "coderex notify: cannot read program status"
  end

  def finish(code)
    discard_first if @first
    # Interactive agents report a turn before quitting. One-shot commands may
    # never report OSC 7501, so use their exit status as a fallback.
    failed = code != 0 || @state == "error" || @last == "error"
    state = failed ? "error" : "done"
    @tasks.update(@block, { "state" => state, "exit_code" => code, "kind" => nil, "progress" => nil })
    release_route
    return if @last == "error" || (@last == "done" && code == 0)
    notify(state, " exit=#{code}")
  end
end

def follow(pid, stream, reporter)
  # Read buffered transitions before reconciling the subscription startup gap.
  initial = true
  events = true
  loop do
    inputs = events ? [stream] : []
    inputs << reporter.first.server if reporter.first
    ready = IO.select(inputs, nil, nil, inputs.empty? ? 2 : 0.5)
    if ready && events && ready[0].include?(stream)
      events = reporter.read_events(stream)
      warn "coderex notify: event stream closed, polling the child instead" unless events
    elsif !reporter.first
      if initial || !events
        reporter.snapshot
        initial = false
      else
        reporter.retry_discovery
      end
    end
    if reporter.exited?(pid)
      while events && IO.select([stream], nil, nil, 0)
        events = reporter.read_events(stream)
      end
      reporter.snapshot
      return reporter.exit_status
    end
    if reporter.first
      reporter.receive_first if ready && ready[0].include?(reporter.first.server)
      reporter.check_first
    end
  end
end

def supervise(session, reporter, command)
  stream = IO.popen([rex_path, "events", "-s", session, "--json"], err: File::NULL, pgroup: true)
  program = command.shift
  # A plain command can inherit a thread ID too. Keep that case distinct
  # from a Codex tool call, whose environment may belong to another pane.
  inherited = ENV["CODEX_THREAD_ID"].to_s
  if File.basename(program) != "codex" && UUID.match?(inherited)
    env = { "CODEREX_COMMAND_LAUNCH" => "#{ENV['REX_BLOCK']}/#{inherited}" }
    pid = Process.spawn(env, [program, program], *command)
  else
    pid = Process.spawn([program, program], *command)
  end
  reporter.started(pid, command)
  # Ctrl-C belongs to the foreground command. Still reap it and report its status.
  trap("INT") {}
  follow(pid, stream, reporter)
rescue Errno::ENOENT => e
  warn e.message
  127
ensure
  reporter.first.close if reporter.first
  if stream
    begin
      Process.kill("TERM", stream.pid)
    rescue Errno::ESRCH
      # The server already closed the stream.
    end
    stream.close
  end
end

def main(args)
  mode = args.shift
  if %w[--help -h].include?(mode) || %w[--help -h].include?(args.first)
    puts USAGE
    return
  end
  abort USAGE unless %w[notify ls send register status report resume _child _worker_identity _worker_title].include?(mode)
  tasks = Tasks.new
  if mode == "_worker_title"
    abort USAGE unless args.size == 2
    return FirstTurn.submit(tasks, args[0], ENV["CODEX_THREAD_ID"].to_s, args[1], "T")
  end
  if mode == "_worker_identity"
    abort USAGE unless args.empty?
    job = tasks.reporting_job(ENV["CODEX_THREAD_ID"].to_s, nil, true)
    # The synchronous title helper is only for classic fresh launches.
    abort "no direct worker title for this launch" if job["from_resume"] || job["first_turn"]
    puts JSON.generate({ "task" => job["task"], "session_id" => job["session_id"], "block_id" => job["block_id"] })
    return
  end
  block = ENV["REX_BLOCK"].to_s
  abort "run inside Rex" unless block.start_with?("block:") && UUID.match?(block.delete_prefix("block:"))
  if mode == "status"
    first = args.first == "--first-turn"
    abort USAGE unless args.size == (first ? 3 : 1)
    thread = ENV["CODEX_THREAD_ID"].to_s
    abort "not a Codex worker" if ENV["CODEREX_COMMAND_LAUNCH"] == "#{block}/#{thread}"
    summary = Tasks.summary_text(args.last)
    return FirstTurn.submit(tasks, args[1], thread, summary, "S") if first
    job = tasks.reporting_job(thread, nil, true)
    return tasks.save(job["block_id"], { "summary" => summary }, false, 0, tasks.launch_identity(job))
  end
  if %w[register report].include?(mode) && args.first == "--first-turn" && args.size > 1
    args.shift
    hint = args.shift
    abort USAGE if mode == "register" && !args.empty?
    text = mode == "register" ? "" : message_arg(args)
    return FirstTurn.submit(tasks, hint, ENV["CODEX_THREAD_ID"].to_s, text)
  end
  if mode == "register"
    abort USAGE unless args.empty?
    tasks.reporting_job(ENV["CODEX_THREAD_ID"].to_s)
    return
  end
  return report(tasks, block, message_arg(args)) if mode == "report"

  session = mode == "_child" ? args.shift.to_s : ""
  thread = mode == "_child" ? args.shift.to_s : ENV["CODEX_THREAD_ID"].to_s
  abort "CODEX_THREAD_ID must be the parent Codex thread UUID" unless UUID.match?(thread)
  if mode == "ls"
    abort USAGE unless args.empty? || args == ["--json"]
    return print_tasks(tasks.list(thread), !args.empty?)
  end

  task = args.shift.to_s
  if mode == "send"
    return send_task(tasks, tasks.target(thread, task), message_arg(args))
  elsif mode == "resume"
    abort USAGE if task.empty?
    abort USAGE unless args.empty? || args == ["--no-done"]
    return resume_task(tasks, thread, tasks.target(thread, task), args == ["--no-done"])
  end

  abort "invalid task name" unless /\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/.match?(task)
  cwd = nil
  notify_done = true
  hint = nil
  until args.empty? || args.first == "--"
    case args.shift
    when "--cwd"
      abort USAGE if mode != "notify" || cwd
      cwd = args.shift.to_s
      abort "invalid working directory" unless Dir.exist?(cwd)
    when "--first-turn"
      abort USAGE if hint
      hint = args.shift.to_s
      abort USAGE unless UUID.match?(hint)
    when "--no-done"
      abort USAGE unless notify_done
      notify_done = false
    else
      abort USAGE
    end
  end
  cwd ||= Dir.pwd
  abort USAGE unless args.shift == "--" && !args.empty?
  abort USAGE if hint && (args.size != 2 || File.basename(args.first) != "codex" || args.last == "resume")
  if mode == "notify"
    launch(tasks, task, thread, cwd, args, notify_done, hint)
  else
    tasks.prepare
    tasks.register(block, session, thread, task, cwd, args, notify_done, !hint.nil?)
    tasks.update(block, { "state" => "running", "supervisor_pid" => Process.pid })
    reporter = Reporter.new(tasks, thread, task, block, File.basename(args.first), notify_done, hint, session)
    code = supervise(session, reporter, args)
    reporter.finish(code)
    exit code
  end
end

begin
  main(ARGV)
rescue StandardError => e
  abort "coderex: #{e.message}"
end
