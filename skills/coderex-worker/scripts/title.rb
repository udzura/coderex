#!/usr/bin/env ruby
# frozen_string_literal: true

require "tmpdir"
require_relative "rex_label"

module WorkerTitle
  module_function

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

  def defer_rex(tool, hint, title)
    ok = system(tool, "_worker_title", hint, title, in: File::NULL, out: File::NULL, err: File::NULL)
    ok ? "pending" : "skipped"
  rescue SystemCallError
    "skipped"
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
    if first_turn && args.size == 5 && args[2] == "--defer"
      tool, hint = args.pop(2)
      args.pop
      abort "invalid launch" unless tool.start_with?("/") && /\A#{UUID}\z/.match?(hint)
    end
    abort "usage: title.rb candidate [--first-turn] TASK SUMMARY [--defer CODEREX UUID]" unless mode == "candidate" && args.size == 2
    title = title_for(task, summary) or abort "invalid title"
    safe = initial_name(thread, task, first_turn: first_turn)
    result = { candidate: title, codex_title: safe ? title : nil }
    result[:rex] = defer_rex(tool, hint, title) if tool
    result
  end
end

puts JSON.generate(WorkerTitle.main(ARGV)) if $PROGRAM_NAME == __FILE__
