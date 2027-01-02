#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "io/console"
require "json"
require "rbconfig"
require_relative "display"
require_relative "input"

UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
THREAD = ENV["CODEX_THREAD_ID"].to_s
LABEL = "coderex-watch"

def output(*args)
  text = IO.popen(args, err: File::NULL, &:read)
  raise "command failed" unless $?.success?
  text
end

def rex_path
  dir = ENV["REX_BIN_DIR"].to_s
  dirs = dir.empty? ? ENV.fetch("PATH", "").split(":") : [dir]
  dirs.each do |base|
    file = File.expand_path("rex", base)
    return file if File.file?(file) && File.executable?(file)
  end
  abort "rex not found"
end

# Use the resume record only to locate this conversation. Never run its command.
def parent_pid(record)
  return unless record["chosen"] == true && record["program"] == "codex"
  command = record["command"]
  return unless command.is_a?(Array) && command.size == 3 && command.drop(1) == ["resume", THREAD]
  path = command.first
  return unless path.is_a?(String) && (path == "codex" || path.end_with?("/codex"))
  owner = record["owner"]
  return unless owner.is_a?(Hash) && owner["pid"].is_a?(Integer) && owner["pid"] > 0

  if record.key?("trusted")
    return unless record["trusted"] == true && !record["untrusted_reason"]
    return if owner.key?("name") && owner["name"] != "codex"
  else
    # Rex 1.0.1 can omit trusted when it has no rule for a resumed Codex.
    return unless record["untrusted_reason"] == "no_rule" && path.start_with?("/") && owner["name"] == "codex"
  end
  owner["pid"]
end

# A shared daemon's REX_BLOCK can point to a previous session or a closed tab.
def parent_session(rex)
  blocks = output(rex, "block", "ls", "-A", "-q", "--short=false").split
  matches = blocks.select do |block|
    next unless /\Ablock:#{UUID}\z/.match?(block)
    begin
      data = JSON.parse(output(rex, "block", "call", "-b", block, "program_resume_records"))
    rescue RuntimeError, JSON::ParserError
      next false # Closed or non-terminal block.
    end
    next unless data.is_a?(Hash) && data["records"].is_a?(Array)
    chosen = data["records"].select { |record| record.is_a?(Hash) && record["chosen"] }
    next unless chosen.size == 1
    pid = parent_pid(chosen.first)
    next unless pid
    process = JSON.parse(output(rex, "block", "call", "-b", block, "process"))
    foreground = process["foreground"]
    foreground.is_a?(Hash) && foreground["name"] == "codex" && pid.eql?(foreground["pid"])
  end
  abort "cannot identify a unique parent Codex in Rex" unless matches.size == 1
  session = JSON.parse(output(rex, "session", "inspect", matches.first, "--json"))["session_id"]
  abort "cannot identify parent Rex session" unless /\Asession:#{UUID}\z/.match?(session)
  session
end

def state_dir
  base = ENV["XDG_STATE_HOME"].to_s
  base = "~/.local/state" if base.empty?
  root = ENV["CODEREX_STATE_DIR"].to_s
  File.expand_path(root.empty? ? File.join(base, "coderex") : root)
end

def with_lock(file)
  File.open(file, "a", 0600) do |io|
    abort "#{LABEL} already running or starting" unless io.flock(File::LOCK_EX | File::LOCK_NB)
    yield io
  end
end

def launch(tool, seconds, lock)
  rex = rex_path
  session = parent_session(rex)
  # TERM and tty capability belong to the new Rex pane, not the launcher.
  color_env = ENV.key?("NO_COLOR") ? ["--env", "NO_COLOR=1"] : []
  created = JSON.parse(output(rex, "run", "-s", session, "--focus=false", "--shell=none", "--json",
                              "--label", LABEL, "--cwd", Dir.pwd, "--env", "CODEX_THREAD_ID",
                              "--env", "CODEREX_STATE_DIR=#{state_dir}", "--env", "REX_BIN_DIR=#{File.dirname(rex)}",
                              *color_env, "--", RbConfig.ruby, File.expand_path(__FILE__), "--view", tool, seconds.to_s))
  block = created.fetch("block_ids").first
  window = created.fetch("window_id")
  raise unless /\Ablock:#{UUID}\z/.match?(block) && /\Awindow:#{UUID}\z/.match?(window)
  100.times do
    break if File.read(lock) == block
    sleep 0.05
  end
  abort "cannot confirm startup. Check #{block} before retrying" unless File.read(lock) == block
  # --label names the block. Rename only the window returned by run.
  unless system(rex, "window", "rename", "-s", session, window, LABEL, out: File::NULL, err: File::NULL)
    warn "watch started but window rename failed"
  end
  puts "#{LABEL} #{block} (#{seconds}秒ごと)"
end

def current_jobs(tool)
  jobs = JSON.parse(output(tool, "ls", "--json"))
  raise unless jobs.is_a?(Array)
  jobs.each do |job|
    raise unless job["parent_thread"] == THREAD && /\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/.match?(job["task"]) &&
                 /\Ablock:#{UUID}\z/.match?(job["block_id"]) && [true, false].include?(job["live"]) &&
                 job["state"].is_a?(String) && job["updated_at"].is_a?(Integer)
  end
  jobs.group_by { |job| job["task"] }.values.flat_map do |history|
    live = history.select { |job| job["live"] }
    live.empty? ? [history.max_by { |job| job["updated_at"] }] : live
  end
rescue StandardError
  nil # Distinguish a failed query from a successful empty result.
end

# Return a page offset, zero for a redraw, or nil at the fetch deadline.
def wait_for_change(resized, deadline, input)
  readers = [resized]
  readers << input if input
  loop do
    remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return unless remaining.positive?
    ready = IO.select(readers, nil, nil, remaining)
    return unless ready
    if ready.first.include?(resized)
      resized.read_nonblock(4096) # Coalesce a burst of resize events.
      return 0
    end
    # getbyte buffers the rest of a burst across raw-mode changes on older Ruby.
    if (byte = input.getbyte)
      change = yield byte.chr
      return change if change
    else
      readers.delete(input)
    end
  end
end

def view(tool, seconds)
  STDOUT.sync = true
  tty = STDOUT.tty?
  page = 0 if tty && STDIN.tty?
  keys = WatchInput.new if page
  color = tty && ENV["TERM"] != "dumb" && !ENV.key?("NO_COLOR")
  reset = color ? "\e[0m" : ""
  print "\e[?1049h", reset
  IO.pipe do |resized, wake|
    # Wake the wait even if WINCH arrives between drawing and entering select.
    previous = Signal.trap("WINCH") { wake.write_nonblock(".", exception: false) } if tty
    loop do
      jobs = current_jobs(tool)
      fetched_at = Time.now
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      loop do
        rows, columns = tty ? STDOUT.winsize : [0, 0]
        display = WatchDisplay.new(rows.zero? ? 24 : rows, columns.zero? ? 80 : columns, color: color)
        lines = display.lines(jobs, seconds, fetched_at, page: page, mouse: keys&.mouse)
        print "\e[H\e[2J\e[?7l", lines.join("\n"), reset, "\e[?7h"
        page = display.page if page
        change = if page && display.page_count > 1
                   keys.read(display) do |input|
                     wait_for_change(resized, deadline, input) { |byte| keys.feed(byte, display) }
                   end
                 else
                   wait_for_change(resized, deadline, nil)
                 end
        break unless change
        page += change if page
      end
    end
  ensure
    Signal.trap("WINCH", previous) if previous
  end
rescue Interrupt
  # Ctrl-C closes the foreground view.
ensure
  print reset, "\e[?7h\e[?1049l"
end

viewing = ARGV.first == "--view"
ARGV.shift if viewing
tool, interval = ARGV
abort "usage: watch.rb CODEREX [SECONDS]" unless (1..2).cover?(ARGV.size)
abort "specify an absolute coderex path" unless tool.start_with?("/") && File.file?(tool) && File.executable?(tool)
abort "expected positive seconds" if interval && !/\A[1-9]\d*\z/.match?(interval)
seconds = (interval || "60").to_i
abort "run from the parent Codex" unless /\A#{UUID}\z/.match?(THREAD)

begin
  dir = File.join(state_dir, "watch")
  FileUtils.mkdir_p(dir, mode: 0700)
  lock = File.join(dir, THREAD)
  if viewing
    with_lock(lock) do |file|
      file.write(ENV.fetch("REX_BLOCK"))
      file.flush
      view(tool, seconds)
    ensure
      file.truncate(0)
    end
  else
    # Serialize launchers until the foreground view holds its own lock.
    with_lock("#{lock}.start") do
      with_lock(lock) { |file| file.truncate(0) }
      launch(tool, seconds, lock)
    end
  end
rescue StandardError
  abort "cannot start #{LABEL}. Check Rex and the state directory before retrying"
end
