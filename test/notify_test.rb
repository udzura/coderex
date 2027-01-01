# frozen_string_literal: true

require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "timeout"
require "tmpdir"

# Exercise the compiled CLI without connecting to real Rex or Codex sessions.
class NotifyTest < Minitest::Test
  TOOL = File.expand_path("../coderex", __dir__)
  THREAD = "11111111-1111-7111-8111-111111111111"
  SESSION = "session:22222222-2222-7222-8222-222222222222"
  BLOCK = "block:33333333-3333-7333-8333-333333333333"

  def setup
    @dir = Dir.mktmpdir("coderex")
    @env = {
      "PATH" => "#{@dir}:/bin:/usr/bin", "REX_BIN_DIR" => @dir,
      "REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => THREAD, "REX_SERVER" => nil,
      "LOG" => "#{@dir}/log", "EVENTS" => "#{@dir}/events",
      "SNAPSHOT" => '{"records":[]}', "CODEREX_STATE_DIR" => "#{@dir}/state"
    }
    File.write(@env["EVENTS"], "")
    stub("rex", <<~'SH')
      case "$1" in
        session) echo '{"session_id":"session:22222222-2222-7222-8222-222222222222"}' ;;
        run) printf '%s\0' "$@" > "$LOG"; echo '{"block_ids":["block:44444444-4444-7444-8444-444444444444"]}' ;;
        events) cat "$EVENTS"; exec sleep 8 ;;
        block) echo "$SNAPSHOT" ;;
        *) exit 55 ;;
      esac
    SH
    stub("codex", <<~'SH')
      test "$1" = queue && test "$2" = --thread && test "$4" = --message || exit 56
      printf '%s %s\n' "$3" "$5" >> "$LOG"
    SH
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def stub(name, body)
    path = File.join(@dir, name)
    File.write(path, "#!/bin/sh\n" + body)
    File.chmod(0o700, path)
  end

  def invoke(*args)
    Timeout.timeout(10) { Open3.capture3(@env, TOOL, *args) }
  end

  def child(*args)
    invoke("_child", SESSION, THREAD, "test-1", "--", *args)
  end

  def report(state, block: BLOCK, id: "", kind: "", progress: nil)
    record = { state: state, kind: kind, progress: progress, title: "SECRET", msg: "SECRET" }
    payload = { block_id: block, name: "program_status_changed", payload: { id: id, record: record } }
    event = { type: "block_event", payload: payload }
    File.open(@env["EVENTS"], "a") { |f| f.puts JSON.generate(type: "session_event", payload: { event: event }) }
  end

  def notifications
    File.readlines(@env["LOG"], chomp: true).map do |line|
      prefix = "#{THREAD} [coderex notify] task=test-1 block=#{BLOCK} state="
      assert line.start_with?(prefix), line
      refute_includes line, "SECRET"
      line.delete_prefix(prefix).split(" 子").first
    end
  end

  def test_spawn_preserves_argv_and_focus
    command = ["codex", "exec", "it's a string\n$(echo untouched)"]
    out, err, status = invoke("notify", "test-1", "--cwd", @dir, "--", *command)
    assert status.success?, err
    assert_equal "block:44444444-4444-7444-8444-444444444444\n", out
    args = File.binread(@env["LOG"]).split("\0")
    assert_includes args, "--focus=false"
    assert_includes args, "--keep-open"
    assert_equal @dir, args[args.index("--cwd") + 1]
    assert_equal [TOOL, "_child", SESSION, THREAD, "test-1", "--", *command],
                 args.drop(args.index("--") + 1)
  end

  def test_no_implicit_target_or_free_form_task
    refute invoke("notify", "bad\ninput", "--", "true").last.success?
    @env["CODEX_THREAD_ID"] = nil
    refute invoke("notify", "good", "--", "true").last.success?
    refute File.exist?(@env["LOG"])
  end

  def test_root_only_and_once_per_transition
    report("blocked", block: "block:unrelated")
    report("done", id: "subagent")
    report("working")
    2.times { report("blocked", kind: "question") }
    report("working")
    report("blocked", kind: "permission")
    report("working")
    report("done")
    report("done")
    report("idle")
    _, err, status = child("/bin/sleep", "0.25")
    assert status.success?, err
    assert_equal ["blocked kind=question", "blocked kind=permission", "done"], notifications
  end

  def test_progress_is_visible_until_process_exits
    report("working", progress: 40)
    file = File.join(@env["CODEREX_STATE_DIR"], "#{BLOCK}.json")
    release = File.join(@dir, "release")
    @env["RELEASE"] = release
    script = 'while ! test -f "$RELEASE"; do sleep 0.05; done'
    pid = Process.spawn(@env, TOOL, "_child", SESSION, THREAD, "test-1", "--", "/bin/sh", "-c", script)
    begin
      Timeout.timeout(5) do
        sleep 0.05 until File.file?(file) && JSON.parse(File.read(file))["progress"] == 40
      end
      assert_equal "working", JSON.parse(File.read(file))["state"]
    ensure
      File.write(release, "")
      Process.wait(pid)
    end
    assert_nil JSON.parse(File.read(file))["progress"]
  end

  def test_exit_without_program_status
    _, _, status = child("/bin/sh", "-c", "exit 17")
    assert_equal 17, status.exitstatus
    assert_equal ["error exit=17"], notifications
    # A late launcher cannot overwrite the terminal status of a fast child.
    stub("rex", <<~'SH')
      case "$1" in
        session) echo '{"session_id":"session:22222222-2222-7222-8222-222222222222"}' ;;
        run) echo "{\"block_ids\":[\"$REX_BLOCK\"]}" ;;
        block) echo "$REX_BLOCK" ;;
      esac
    SH
    assert invoke("notify", "test-1", "--", "/bin/sh", "-c", "exit 17").last.success?
    row = JSON.parse(invoke("ls", "--json").first).first
    assert_equal ["error", 17, false], row.values_at("state", "exit_code", "live")
    refute invoke("report", "late report").last.success?
  end

  def test_running_child_can_report_without_parent_environment
    script = <<~'SH'
      unset CODEX_THREAD_ID
      export SNAPSHOT="{\"child\":{\"pid\":$PPID}}"
      "$1" report "tests passed"
    SH
    _, err, status = child("/bin/sh", "-c", script, "test", TOOL)
    assert status.success?, err
    messages = File.read(@env["LOG"])
    assert_includes messages, "#{THREAD} [coderex report]"
    assert_includes messages, '"text":"tests passed"'
    assert_includes messages, "state=done exit=0"
  end

  def test_success_without_program_status
    assert child("/usr/bin/true").last.success?
    assert_equal ["done exit=0"], notifications
  end

  def test_preserves_error_even_if_shell_returns_zero
    @env["SNAPSHOT"] = '{"records":[{"state":"error"},{"id":"nested","state":"done"}]}'
    assert child("/usr/bin/true").last.success?
    assert_equal ["error"], notifications
  end

  def test_missing_executable
    assert_equal 127, child("/no/such/executable").last.exitstatus
    assert_equal ["error exit=127"], notifications
  end
end
