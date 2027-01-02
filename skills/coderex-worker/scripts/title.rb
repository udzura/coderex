#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "open3"
require "tmpdir"

module WorkerTitle
  module_function

  TASK = /\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/
  UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/

  def read_json(*command)
    output, status = Open3.capture2(*command, err: File::NULL)
    JSON.parse(output) if status.success?
  rescue SystemCallError, JSON::ParserError
    nil
  end

  def records(object, key)
    list = object[key]
    raise TypeError unless list.is_a?(Array) && list.all? { |item| item.is_a?(Hash) }
    list
  end

  def rename_target(rex, job)
    session, block, task = job.values_at("session_id", "block_id", "task")
    view = read_json(rex, "api", "call", "-s", session, "session.view")
    return unless view.is_a?(Hash) && view["session_id"] == session

    # Count all layers, including floating and minimized panes. Never use focus.
    windows = records(view, "windows")
    matches = windows.map do |window|
      panes = records(window, "layers").flat_map { |layer| records(layer, "blocks") }
      ids = panes.map { |pane| pane["block_id"] }
      next unless ids.include?(block)
      return unless ids.uniq == ids && ids.all? { |id| /\Ablock:#{UUID}\z/.match?(id) }
      return unless panes[ids.index(block)]["label"] == task

      id = window["window_id"]
      return unless /\Awindow:#{UUID}\z/.match?(id) && windows.count { |w| w["window_id"] == id } == 1
      if panes.one?
        return unless window["label"] == "Window #{id[-8..]}"
        ["window", "rename", "-s", session, id]
      else
        ["block", "rename", "-s", session, "-w", id, block]
      end
    end.compact
    matches.first if matches.one?
  rescue TypeError
    nil
  end

  def title_for(task, summary)
    return unless TASK.match?(task)
    return if summary.match?(/\A[[:space:]]*\z/) || summary.match?(%r{[[:cntrl:]\p{Cf}\p{Zl}\p{Zp}/\\｜]})

    title = "#{task}｜#{summary.strip}"
    title if title.size <= 128
  end

  # The caller must verify the live launch on each call. No target IDs come
  # from the proposed title, the shell's Rex context or a parent-supplied flag.
  def label_rex(title)
    task, summary = title.split("｜", 2)
    return "skipped" unless summary && title_for(task, summary) == title

    job = yield
    return "skipped" unless job.is_a?(Hash) && job["task"] == task &&
                            /\Asession:#{UUID}\z/.match?(job["session_id"]) &&
                            /\Ablock:#{UUID}\z/.match?(job["block_id"])
    dir = ENV["REX_BIN_DIR"].to_s
    rex = dir.empty? ? "rex" : File.join(dir, "rex")
    target = rename_target(rex, job)
    return "skipped" unless target

    # Rex has no conditional rename. Recheck ownership and layout just before it.
    return "skipped" unless yield == job && rename_target(rex, job) == target

    ok = system(rex, *target, title, in: File::NULL, out: File::NULL, err: File::NULL)
    ok ? target.first : "failed"
  end

  # Codex CLI 0.180.0 stores both automatic and manual names in name.
  # Only accept an initial sample near creation. Never return the name or prompt.
  def fingerprint(thread, task, initial: false)
    root = [ENV["CODEX_SQLITE_HOME"], ENV["CODEX_HOME"]].find { |dir| !dir.to_s.empty? }
    db = File.join(root || File.expand_path("~/.codex"), "state_5.sqlite")
    now = (Time.now.to_f * 1000).to_i
    sql = <<~SQL
      SELECT json_quote(hex(sha3(json_array(id, created_at_ms, name, '#{task}'), 256)))
      FROM threads WHERE id = '#{thread}' AND archived = 0
        AND (title = '' OR title = first_user_message)
        #{"AND created_at_ms BETWEEN #{now - 60_000} AND #{now}" if initial}
    SQL
    digest = read_json("sqlite3", "-init", File::NULL, "-readonly", db, sql)
    digest if digest.is_a?(String) && /\A[0-9A-F]{64}\z/.match?(digest)
  end

  # An empty marker also prevents restarting after an inconclusive check.
  def initial_name(thread, task, start: false, first_turn: false)
    path = File.join(Dir.tmpdir, "coderex-worker-title-#{thread}")
    if start
      File.open(path, "wx", 0600) do |file|
        digest = fingerprint(thread, task, initial: true)
        file.write(digest) if digest
        !digest.nil?
      end
    else
      File.open(path, File::RDWR | File::NOFOLLOW) do |file|
        stat = file.stat
        return false unless stat.file? && stat.owned? && stat.nlink == 1 && (stat.mode & 0o077).zero?
        return false unless file.flock(File::LOCK_EX) && file.size == 64
        digest = file.read
        file.truncate(0)
        first_turn && digest == fingerprint(thread, task)
      end
    end
  rescue SystemCallError
    false
  end

  def main(args)
    mode = args.shift
    if mode == "rex"
      tool, title = args
      abort "usage: title.rb rex CODEREX TITLE" unless args.size == 2 && tool.start_with?("/")
      return { rex: label_rex(title) { read_json(tool, "_worker_identity") } }
    end

    # Only the worker knows whether this is still the original request.
    first_turn = mode == "candidate" && args.first == "--first-turn"
    args.shift if first_turn
    task, summary = args
    thread = ENV["CODEX_THREAD_ID"].to_s
    abort "invalid thread" unless /\A#{UUID}\z/.match?(thread)
    abort "invalid task" unless TASK.match?(task)
    if mode == "start" && args.size == 1
      return { recorded: initial_name(thread, task, start: true) }
    end
    abort "usage: title.rb candidate [--first-turn] TASK SUMMARY" unless mode == "candidate" && args.size == 2
    title = title_for(task, summary) or abort "invalid title"
    safe = initial_name(thread, task, first_turn: first_turn)
    { candidate: title, codex_title: safe ? title : nil }
  end
end

puts JSON.generate(WorkerTitle.main(ARGV)) if $PROGRAM_NAME == __FILE__
