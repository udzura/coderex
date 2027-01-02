#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "shellwords"

abort "usage: delegate.rb CODEREX TASK DIR < brief" unless ARGV.size == 3
tool, task, dir = ARGV
abort "specify an absolute coderex path" unless tool.start_with?("/") && File.executable?(tool) && File.file?(tool)
abort "invalid working directory" unless File.directory?(dir)
abort "invalid task name" unless /\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/.match?(task)
brief = STDIN.read.strip
abort "empty brief" if brief.empty?

# A repeated request after compaction may already have a worker.
output = IO.popen([tool, "ls", "--json"], &:read)
abort "cannot check existing tasks" unless $?.success?
jobs = JSON.parse(output)
if jobs.any? { |job| job.fetch("task") == task && job.fetch("live") }
  abort "task #{task} already active. Check coderex ls --json before sending a follow-up."
end

# Keep the skill mention literal. Do not run the brief through a shell.
prompt = <<~PROMPT
  $coderex-worker として、この Rex タブで以下の依頼を担当してください。
  coderex の実行ファイルは #{tool.shellescape} です。
  初回は作業開始時に次のコマンドを一度実行し、親に会話を登録してください。
  #{tool.shellescape} register
  判断待ちと最終結果も同じ実行ファイルの report で親に伝えてください。
  下記の範囲を守り、再委譲しないでください。報告に秘密情報を含めないでください。

  #{brief}
PROMPT

exec(tool, "notify", task, "--cwd", File.expand_path(dir), "--no-done", "--", "codex", prompt)
