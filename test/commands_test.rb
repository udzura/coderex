# frozen_string_literal: true

require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "shellwords"
require "tmpdir"

class CommandsTest < Minitest::Test
  TOOL = File.expand_path("../coderex", __dir__)
  PARENT = "11111111-1111-7111-8111-111111111111"
  CHILD = "22222222-2222-7222-8222-222222222222"
  SESSION = "session:33333333-3333-7333-8333-333333333333"
  BLOCK = "block:44444444-4444-7444-8444-444444444444"
  OTHER = "block:55555555-5555-7555-8555-555555555555"

  def setup
    @dir = Dir.mktmpdir("coderex-cli")
    @cwd = File.join(@dir, "checkout with spaces")
    Dir.mkdir(@cwd)
    @env = {
      "HOME" => @dir, "PATH" => @dir, "REX_BIN_DIR" => @dir,
      "REX_BLOCK" => "block:66666666-6666-7666-8666-666666666666",
      "CODEX_THREAD_ID" => PARENT, "CODEREX_STATE_DIR" => "#{@dir}/state",
      "SESSION" => SESSION, "NEW_BLOCK" => BLOCK,
      "BLOCKS" => [BLOCK, OTHER].join("\n"),
      "RECORDS" => JSON.generate(records: [{ program: "codex", owner: { pid: 123, name: "codex" },
                                             chosen: true, trusted: true, command: ["codex", "resume", CHILD] }]),
      "PROCESS" => '{"child":{"name":"coderex","pid":100},"foreground":{"name":"codex","pid":123}}'
    }
    stub("rex", <<~'SH')
      case "$1 $2" in
        "session inspect") echo "{\"session_id\":\"$SESSION\"}" ;;
        "run "*) printf '%s\0' "$@" >> "$HOME/run"; echo "{\"block_ids\":[\"$NEW_BLOCK\"]}" ;;
        "block ls") test "$*" = "block ls -A -q --short=false" || exit 53; echo "$BLOCKS" ;;
        "block call")
          case "$*" in
            *program_resume_records*) echo "$RECORDS" ;;
            *program_status*) echo '{"records":[{"state":"working"}]}' ;;
            *process*) echo "$PROCESS" ;;
            *) exit 54 ;;
          esac ;;
        "block focus"|"focus "*) printf '%s\0' "$@" >> "$HOME/focus" ;;
        *) exit 55 ;;
      esac
    SH
    stub("codex", <<~'SH')
      test "$1" = queue && test "$2" = --thread || exit 56
      case "$4" in
        --message) body=$5 ;;
        --message=*) body=${4#--message=} ;;
        *) exit 56 ;;
      esac
      printf '%s\0' "$3" "$body" >> "$HOME/queue"
    SH
  end

  def stub(name, body)
    path = File.join(@dir, name)
    File.write(path, "#!/bin/sh\n" + body)
    File.chmod(0o700, path)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def cli(*args, stdin: "", ok: true)
    out, err, status = Open3.capture3(@env, TOOL, *args, stdin_data: stdin,
                                     unsetenv_others: true, chdir: @dir)
    assert_equal ok, status.success?, "#{args.inspect}: #{out} #{err}"
    out
  end

  def log(name)
    path = File.join(@dir, name)
    File.exist?(path) ? File.read(path).split("\0") : []
  end

  def seed(*cmd)
    cli("notify", "review", "--cwd", @cwd, "--", "codex", *cmd)
    File.delete(File.join(@dir, "run"))
  end

  def delegate(tool, brief, ok: true)
    script = File.expand_path("../skills/chief-of-staff/scripts/delegate.rb", __dir__)
    env = @env.merge("LANG" => "en_US.UTF-8")
    out, err, status = Open3.capture3(env, RbConfig.ruby, script, tool, "review", @cwd,
                                      stdin_data: brief, unsetenv_others: true, chdir: @dir)
    assert_equal ok, status.success?, err
    out
  end

  def test_chief_delegates_one_literal_worker_prompt
    tool = File.join(@dir, "bin with spaces", "coderex")
    Dir.mkdir(File.dirname(tool))
    File.symlink(TOOL, tool)
    brief = "レビューのみ\n$(touch unexpected) 'quoted' $HOME"
    assert_equal BLOCK, delegate(tool, brief).strip
    args = log("run")
    assert_equal @cwd, args.fetch(args.index("--cwd") + 1)
    assert_equal ["review", "--no-done", "--", "codex"], args.last(5).first(4)
    refute JSON.parse(cli("ls", "--json")).first.fetch("notify_done")
    prompt = args.last
    assert_includes prompt, "$coderex-worker"
    assert_includes prompt, brief
    assert_equal [tool, "register"], Shellwords.split(prompt.lines.find { |l| l.end_with?(" register\n") })
    refute_includes prompt, "report '開始'"
    refute File.exist?(File.join(@dir, "unexpected"))
    delegate(tool, "same assignment", ok: false)
    assert_equal args, log("run")
  end

  def test_chief_does_not_delegate_without_a_brief_or_when_listing_fails
    delegate(TOOL, " \n", ok: false)
    assert_empty log("run")
    seed
    stub("rex", "if test \"$1\" = block; then exit 4; fi\necho unexpected >> \"$HOME/run\"")
    delegate(TOOL, "review", ok: false)
    assert_empty log("run")
  end

  def test_notify_finds_itself_on_path_from_another_directory
    @env["PATH"] = "#{@dir}:#{File.dirname(TOOL)}"
    _, err, status = Open3.capture3(@env, "coderex", "notify", "review", "--", "codex",
                                    unsetenv_others: true, chdir: @cwd)
    assert status.success?, err
    args = log("run")
    assert_equal TOOL, args.fetch(args.index("_child") - 1)
  end

  def test_list_and_send_to_live_child
    seed("original prompt")
    rows = JSON.parse(cli("ls", "--json"))
    assert_equal 1, rows.size
    assert_equal ["review", BLOCK, SESSION, PARENT, nil, @cwd, "codex", "starting"],
                 rows.first.values_at(*%w[task block_id session_id parent_thread child_thread cwd program state])
    assert_includes cli("ls"), "review"
    text = "調査\n$(echo untouched) 'quoted'"
    cli("send", "review", "-", stdin: text)
    assert_equal CHILD, JSON.parse(cli("ls", "--json")).first["child_thread"]
    @env["RECORDS"] = '{"records":[]}'
    cli("send", BLOCK, "--more")
    assert_equal [CHILD, text, CHILD, "--more"], log("queue")
  end

  def test_no_done_is_forwarded_and_survives_resume
    cli("notify", "review", "--no-done", "--cwd", @cwd, "--", "codex", "resume", CHILD)
    assert_equal ["review", "--no-done", "--", "codex", "resume", CHILD], log("run").last(6)
    refute JSON.parse(cli("ls", "--json")).first.fetch("notify_done")
    cli("send", BLOCK, "follow up")
    assert_equal [CHILD, "follow up"], log("queue")
    record = File.join(@env.fetch("CODEREX_STATE_DIR"), "#{BLOCK}.json")
    refute JSON.parse(File.read(record)).key?("pending_sends")
    @env.update("BLOCKS" => "", "NEW_BLOCK" => OTHER)
    cli("resume", BLOCK)
    assert_equal ["review", "--no-done", "--", "codex", "resume", CHILD], log("run").last(6)
  end

  def test_send_never_uses_a_conflicting_or_untrusted_selection
    seed("resume", CHILD)
    record = File.join(@env.fetch("CODEREX_STATE_DIR"), "#{BLOCK}.json")
    job = JSON.parse(File.read(record)).merge("supervisor_pid" => 100, "codex_pid" => 123)
    before = JSON.generate(job)
    File.write(record, before)
    valid = JSON.parse(@env["RECORDS"]).fetch("records").first
    [
      [valid.except("trusted")], [valid.merge("trusted" => false)], [valid.merge("trusted" => "true")],
      [valid.merge("untrusted_reason" => "wrapped")], [valid.merge("chosen" => 1)],
      [valid.merge("owner" => { pid: 999 })], [valid.except("owner")],
      [valid.merge("command" => ["codex", "resume", CHILD, "--extra"])],
      [valid.merge("program" => "other")], [valid, valid], [valid, valid.merge("trusted" => false)]
    ].each do |records|
      @env["RECORDS"] = JSON.generate(records: records)
      cli("send", BLOCK, "do not deliver", ok: false)
      assert_equal before, File.read(record)
    end
    assert_empty log("queue")
    @env["RECORDS"] = JSON.generate(records: [valid.merge("chosen" => false), valid])
    cli("send", BLOCK, "only the selected record")
    assert_equal [CHILD, "only the selected record"], log("queue")
  end

  def test_legacy_record_keeps_completion_notifications_and_literal_argv
    seed("resume", CHILD)
    file = File.join(@env.fetch("CODEREX_STATE_DIR"), "#{BLOCK}.json")
    File.write(file, JSON.generate(JSON.parse(File.read(file)).except("notify_done")))
    @env.update("BLOCKS" => "", "NEW_BLOCK" => OTHER)
    cli("resume", BLOCK)
    assert_equal ["review", "--", "codex", "resume", CHILD], log("run").last(5)
    refute_includes log("run"), "--no-done"
  end

  def test_resume_can_silence_an_old_task_only_after_it_closes
    seed("resume", CHILD)
    cli("resume", BLOCK, "--no-done", ok: false)
    assert_empty log("focus")
    assert_empty log("run")
    @env.update("BLOCKS" => "", "NEW_BLOCK" => OTHER)
    cli("resume", BLOCK, "--no-done")
    assert_equal ["review", "--no-done", "--", "codex", "resume", CHILD], log("run").last(6)
  end

  def test_no_done_is_only_an_option_before_the_separator
    cli("notify", "review", "--no-done", "--no-done", "--", "codex", ok: false)
    cli("notify", "review", "--no-done", "--", ok: false)
    assert_empty log("run")
    cli("notify", "review", "--", "codex", "--no-done")
    assert_equal ["review", "--", "codex", "--no-done"], log("run").last(4)
  end

  def test_ambiguous_task_requires_block_id
    seed
    @env["NEW_BLOCK"] = OTHER
    seed
    cli("send", "review", "stop", ok: false)
    cli("resume", "review", ok: false)
    assert_empty log("focus")
    assert_empty log("run")
    cli("send", OTHER, "continue")
    assert_equal [CHILD, "continue"], log("queue")
  end

  def test_reject_unknown_or_foreign_targets
    seed("resume", CHILD)
    cli("report", "not a child", ok: false)
    cli("send", OTHER, "unknown", ok: false)
    cli("resume", "unknown", ok: false)
    @env["CODEX_THREAD_ID"] = "77777777-7777-7777-8777-777777777777"
    assert_empty JSON.parse(cli("ls", "--json"))
    cli("send", BLOCK, "foreign", ok: false)
    cli("resume", BLOCK, ok: false)
    %w[queue run focus].each { |name| assert_empty log(name) }
  end

  def test_child_report_quotes_untrusted_text
    seed("resume", CHILD)
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD)
    text = "結果\n\"よろしく\"\e[31m"
    cli("report", "-", stdin: text)
    target, message = log("queue")
    assert_equal PARENT, target
    assert_match(/\A\[coderex report\]/, message)
    body = message.lines.last
    refute_match(/[\x00-\x1f]/, body)
    assert_equal ["review", BLOCK, text], JSON.parse(body).values_at("task", "block_id", "text")
  end

  def test_child_report_registers_id_for_send_and_resume
    seed("a private prompt")
    @env["RECORDS"] = '{"records":[]}'
    cli("send", "review", "too early", ok: false)
    cli("send", "review", "-", stdin: " ", ok: false)
    assert_empty log("queue")
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD)
    cli("report", "a private report")
    @env["CODEX_THREAD_ID"] = PARENT
    cli("send", "review", "an additional request")
    assert_equal [CHILD, "an additional request"], log("queue").last(2)
    row = JSON.parse(cli("ls", "--json")).first
    assert_equal CHILD, row["child_thread"]
    record = Dir[File.join(@env["CODEREX_STATE_DIR"], "*.json")].fetch(0)
    assert_equal 0o600, File.stat(record).mode & 0o777
    refute_match(/private prompt|private report|additional request/, File.read(record))
    @env.update("BLOCKS" => '', "NEW_BLOCK" => OTHER)
    cli("resume", "review")
    assert_equal ["codex", "resume", CHILD], log("run").last(3)
  end

  def test_register_binds_the_child_without_queueing_a_message
    seed("private prompt")
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD, "RECORDS" => '{"records":[]}')
    2.times { assert_empty cli("register") }
    assert_empty log("queue")
    @env["CODEX_THREAD_ID"] = PARENT
    assert_equal CHILD, JSON.parse(cli("ls", "--json")).first.fetch("child_thread")
    cli("send", BLOCK, "follow up")
    assert_equal [CHILD, "follow up"], log("queue")
  end

  def test_register_rejects_invalid_identity_and_inactive_blocks
    seed("resume", CHILD)
    @env["REX_BLOCK"] = BLOCK
    [nil, PARENT, "not-a-uuid", "77777777-7777-7777-8777-777777777777"].each do |thread|
      @env["CODEX_THREAD_ID"] = thread
      cli("register", ok: false)
    end
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register", "unexpected text", ok: false)
    file = File.join(@env.fetch("CODEREX_STATE_DIR"), "#{BLOCK}.json")
    job = JSON.parse(File.read(file))
    assert_equal CHILD, job.fetch("child_thread")
    File.write(file, JSON.generate(job.merge("exit_code" => 0)))
    cli("register", ok: false)
    File.write(file, JSON.generate(job.merge("program" => "sh", "child_thread" => nil)))
    cli("register", ok: false)
    assert_nil JSON.parse(File.read(file)).fetch("child_thread")
    assert_empty log("queue")
  end

  def test_no_routing_to_changed_or_parent_thread
    seed("resume", CHILD)
    @env["RECORDS"] = @env["RECORDS"].sub(CHILD, PARENT)
    cli("send", BLOCK, "reject mismatched id", ok: false)
    @env["REX_BLOCK"] = BLOCK
    cli("report", "cannot send to self", ok: false)
    @env["CODEX_THREAD_ID"] = "77777777-7777-7777-8777-777777777777"
    cli("report", "changed agent", ok: false)
    @env["CODEX_THREAD_ID"] = nil
    cli("report", "missing thread ID", ok: false)
    assert_empty log("queue")
  end

  def test_unknown_closed_task_cannot_replay_the_command
    seed("do not repeat this work")
    @env["BLOCKS"] = ''
    assert_equal "closed", JSON.parse(cli("ls", "--json")).first["state"]
    cli("resume", BLOCK, ok: false)
    assert_empty log("run")
  end

  def test_queue_failure_is_reported
    seed("resume", CHILD)
    stub("codex", "exit 1\n")
    cli("send", BLOCK, "question", ok: false)
    record = File.join(@env["CODEREX_STATE_DIR"], "#{BLOCK}.json")
    refute JSON.parse(File.read(record)).key?("pending_sends")
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD)
    cli("report", "answer", ok: false)
  end

  def test_resume_live_child_only_focuses_its_block
    seed
    cli("resume", "review")
    assert_includes log("focus"), BLOCK
    assert_empty log("run")
    assert_empty log("queue")
  end

  def test_send_rejects_exited_agent_in_open_tab
    seed("resume", CHILD)
    @env["PROCESS"] = "{}"
    cli("send", "review", "stale", ok: false)
    assert_empty log("queue")
  end

  def test_block_restored_as_shell_cannot_rebind_itself
    seed
    file = Dir[File.join(@env["CODEREX_STATE_DIR"], "*.json")].first
    job = JSON.parse(File.read(file))
    File.write(file, JSON.generate(job.merge("supervisor_pid" => 999)))
    @env["PROCESS"] = '{"child":{"name":"zsh","pid":101},"foreground":{"name":"zsh","pid":101}}'
    assert_equal "closed", JSON.parse(cli("ls", "--json")).first["state"]
    cli("resume", BLOCK, ok: false)
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD)
    cli("report", "unrelated", ok: false)
    assert_empty log("queue")
    assert_nil JSON.parse(File.read(file))["child_thread"]
  end

  def test_resume_closed_child_reuses_thread_and_cwd_without_replaying_prompt
    seed("resume", CHILD, "never replay")
    @env.update("BLOCKS" => '', "NEW_BLOCK" => OTHER)
    cli("send", BLOCK, "stale", ok: false)
    assert_empty log("queue")
    cli("resume", BLOCK)
    args = log("run")
    assert_equal @cwd, args.fetch(args.index("--cwd") + 1)
    assert_includes args, "_child"
    assert_equal ["--", "codex", "resume", CHILD], args.last(4)
    refute_includes args, "never replay"
    assert_empty log("focus")
    @env["BLOCKS"] = OTHER
    cli("resume", BLOCK)
    assert_equal args, log("run")
    assert_includes log("focus"), OTHER
  end
end
