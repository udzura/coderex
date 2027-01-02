#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "shellwords"
require "securerandom"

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
# This locates one supervisor socket, never a Codex thread or queue target.
hint = SecureRandom.uuid
title = File.expand_path("../../coderex-worker/scripts/title.rb", __dir__).shellescape
prompt = <<~PROMPT
  $coderex-worker として、この Rex タブで以下の依頼を担当してください。
  coderex の実行ファイルは #{tool.shellescape} です。
  担当 ID は #{task} です。初回ターンの作業開始時に次の登録だけを一度実行してください。
  #{tool.shellescape} register --first-turn #{hint}
  登録直後に初期名を確認してください。
  ruby #{title} start #{task}
  約5分後の区切りか短い仕事の完了時に、短い作業名を実際の要約に置き換え、スキルの手順で一度だけ命名してください。
  ruby #{title} candidate --first-turn #{task} '短い作業名' --defer #{tool.shellescape} #{hint}
  初期名の記録に成功し codex_title があれば、手動名を尊重して自分だけを set_thread_title（threadId なし）で更新してください。
  Rex の反映は監督が行います。命名できなくても作業と報告を続け、タブの再作成・追加指示・再開では命名を省いてください。
  登録の仮受理後は作業の節目に、同じシェルで milestone に実際の現況を1行だけ設定して記録してください。短い仕事は報告前の1回で十分です。
  #{tool.shellescape} status --first-turn #{hint} "${milestone:?}"
  判断待ちや完了時は最後の status の成否にかかわらず、次のコマンドの標準入力で一度だけ報告してください。
  #{tool.shellescape} report --first-turn #{hint} -
  pending は仮受理です。登録後は作業を進め、報告後は再送や確定待ちをせず応答を終えてください。
  起動用 UUID は表示せず、次のターン以降は status と report の両方から --first-turn と UUID を外してください。
  下記の範囲を守り、再委譲しないでください。報告に秘密情報を含めないでください。

  #{brief}
PROMPT

exec(tool, "notify", task, "--cwd", File.expand_path(dir), "--first-turn", hint, "--no-done", "--", "codex", prompt)
