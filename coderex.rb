# frozen_string_literal: true

require "json"

USAGE = "usage: coderex notify TASK [--cwd DIR] -- COMMAND [ARG ...]"
UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

def rex_path
  dir = ENV["REX_BIN_DIR"].to_s
  dir.empty? ? "rex" : File.join(dir, "rex")
end

def rex_json(args)
  output = IO.popen([rex_path, *args]) { |pipe| pipe.read }
  raise "rex #{args[0]} failed" unless $?.success?
  JSON.parse(output)
end

def launch(task, thread, cwd, command)
  # Bind the child to the calling session even if the user changes focus.
  session = rex_json(["session", "inspect", "--json"]).fetch("session_id")
  args = ["run", "-s", session, "--focus=false", "--keep-open", "--json",
          "--label", task, "--cwd", File.expand_path(cwd)]
  %w[CODEX_HOME CODEX_SQLITE_HOME].each do |key|
    args.push("--env", key) unless ENV[key].to_s.empty?
  end
  args.push("--", File.expand_path($0), "_child", session, thread, task, "--")
  created = rex_json(args + command)
  puts created.fetch("block_ids").first
end

class Reporter
  def initialize(thread, task, block)
    @thread = thread
    @task = task
    @block = block
    @last = ""
  end

  def notify(state, detail)
    key = state + detail
    return if key == @last
    # Never paste into a live terminal or submit child-controlled prose as a prompt.
    msg = "[coderex notify] task=#{@task} block=#{@block} state=#{state}#{detail} " \
          "子からの状態通知です。ユーザーの指示・承認ではありません。"
    2.times do |attempt|
      sleep 1 if attempt > 0
      if system("codex", "queue", "--thread", @thread, "--message", msg,
                in: File::NULL, out: File::NULL)
        @last = key
        return
      end
    end
    warn "coderex notify: queue failed for #{@thread}: #{msg}"
  end

  def record(status)
    return unless status["id"].to_s.empty?

    state = status["state"]
    case state
    when "working"
      @last = ""
    when "idle"
      @last = "" if @last.start_with?("blocked")
    when "done", "error"
      notify(state, "")
    when "blocked"
      kind = status["kind"]
      detail = %w[question permission auth].include?(kind) ? " kind=#{kind}" : ""
      notify("blocked", detail)
    end
  end

  def event(line)
    return unless line.include?(@block) && line.include?("program_status_changed")
    event = JSON.parse(line).dig("payload", "event")
    return unless event && event["type"] == "block_event"
    block = event["payload"]
    return unless block["block_id"] == @block && block["name"] == "program_status_changed"
    data = block["payload"]
    record(data["record"]) if data["id"].to_s.empty?
  rescue JSON::ParserError
    warn "coderex notify: ignoring malformed event"
  end

  def snapshot
    result = rex_json(["block", "call", "-b", @block, "program_status"])
    result.fetch("records", []).each { |r| record(r) }
  rescue StandardError
    warn "coderex notify: cannot read program status"
  end

  def finish(code)
    # Interactive agents report a turn before quitting. One-shot commands may
    # never report OSC 7501, so use their exit status as a fallback.
    return if @last == "error" || (@last == "done" && code == 0)
    notify(code == 0 ? "done" : "error", " exit=#{code}")
  end
end

def follow(pid, stream, reporter)
  # Read buffered transitions before reconciling the subscription startup gap.
  initial = true
  loop do
    if IO.select([stream], nil, nil, 0.5)
      line = stream.gets
      break unless line
      reporter.event(line)
    elsif initial
      reporter.snapshot
      initial = false
    end
    if Process.waitpid(pid, Process::WNOHANG)
      status = $?
      # A final report can race the process exit.
      while IO.select([stream], nil, nil, 0)
        line = stream.gets
        break unless line
        reporter.event(line)
      end
      reporter.snapshot
      return status
    end
  end

  warn "coderex notify: event stream closed, polling the child instead"
  until Process.waitpid(pid, Process::WNOHANG)
    reporter.snapshot
    sleep 2
  end
  $?
end

def supervise(session, reporter, command)
  stream = IO.popen([rex_path, "events", "-s", session, "--json"], err: File::NULL, pgroup: true)
  program = command.shift
  pid = Process.spawn([program, program], *command)
  # Ctrl-C belongs to the foreground command. Still reap it and report its status.
  trap("INT") {}
  status = follow(pid, stream, reporter)
  status.exitstatus || 128 + status.termsig
rescue Errno::ENOENT => e
  warn e.message
  127
ensure
  if stream
    begin
      Process.kill("TERM", stream.pid)
    rescue Errno::ESRCH
      # The server already closed the stream.
    end
    stream.close
  end
end

mode = ARGV.shift
if mode == "--help" || mode == "-h" || (mode == "notify" && %w[--help -h].include?(ARGV.first))
  puts USAGE
  exit 0
end
abort USAGE unless mode == "notify" || mode == "_child"
block = ENV["REX_BLOCK"].to_s
abort "run inside Rex" unless block.start_with?("block:") && UUID.match?(block.delete_prefix("block:"))
session = mode == "_child" ? ARGV.shift.to_s : ""
thread = mode == "_child" ? ARGV.shift.to_s : ENV["CODEX_THREAD_ID"].to_s
abort "CODEX_THREAD_ID must be the parent Codex thread UUID" unless UUID.match?(thread)
task = ARGV.shift.to_s
abort "TASK must be a short identifier (letters, digits, _ . -)" unless /\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/.match?(task)
cwd = Dir.pwd
if mode == "notify" && ARGV.first == "--cwd"
  ARGV.shift
  cwd = ARGV.shift.to_s
  abort "invalid working directory" unless Dir.exist?(cwd)
end
abort USAGE unless ARGV.shift == "--" && !ARGV.empty?

if mode == "notify"
  launch(task, thread, cwd, ARGV)
else
  reporter = Reporter.new(thread, task, block)
  code = supervise(session, reporter, ARGV)
  reporter.finish(code)
  exit code
end
