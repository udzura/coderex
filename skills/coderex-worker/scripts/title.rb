#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "open3"

UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/

def read_json(*command)
  output, status = Open3.capture2(*command, err: File::NULL)
  JSON.parse(output) if status.success?
rescue SystemCallError, JSON::ParserError
  nil
end

# Codex CLI 0.180.0. Read a boolean for this thread only. Treat a generated
# name that cannot be distinguished from a manual one as already named.
def unnamed?(thread)
  root = [ENV["CODEX_SQLITE_HOME"], ENV["CODEX_HOME"]].find { |dir| !dir.to_s.empty? }
  db = File.join(root || File.expand_path("~/.codex"), "state_5.sqlite")
  sql = <<~SQL
    SELECT 1 FROM threads
    WHERE id = '#{thread}' AND archived = 0 AND COALESCE(name, '') = ''
      AND (title = '' OR title = first_user_message)
  SQL
  read_json("sqlite3", "-init", File::NULL, "-readonly", db, sql) == 1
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

def label_rex(tool, job, title)
  dir = ENV["REX_BIN_DIR"].to_s
  rex = dir.empty? ? "rex" : File.join(dir, "rex")
  target = rename_target(rex, job)
  return "skipped" unless target

  # Rex has no conditional rename. Recheck ownership and layout just before it.
  abort "worker changed" unless read_json(tool, "_worker_identity") == job
  return "skipped" unless rename_target(rex, job) == target

  ok = system(rex, *target, title, in: File::NULL, out: File::NULL, err: File::NULL)
  ok ? target.first : "failed"
end

abort "usage: title.rb CODEREX SUMMARY" unless ARGV.size == 2
tool, summary = ARGV
abort "specify an absolute coderex path" unless tool.start_with?("/")
abort "invalid summary" if summary.match?(/\A[[:space:]]*\z/) || summary.match?(%r{[[:cntrl:]\p{Cf}\p{Zl}\p{Zp}/\\｜]})
thread = ENV["CODEX_THREAD_ID"].to_s
abort "invalid thread" unless /\A#{UUID}\z/.match?(thread)
job = read_json(tool, "_worker_identity")
unless job.is_a?(Hash) && /\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/.match?(job["task"]) &&
       /\Asession:#{UUID}\z/.match?(job["session_id"]) && /\Ablock:#{UUID}\z/.match?(job["block_id"])
  abort "cannot verify worker"
end
title = "#{job["task"]}｜#{summary.strip}"
abort "title too long" if title.size > 128
result = label_rex(tool, job, title)
puts JSON.generate(rex: result, codex_title: unnamed?(thread) ? title : nil)
