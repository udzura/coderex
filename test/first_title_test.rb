# frozen_string_literal: true

require_relative "commands_test"

class CommandsTest
  WINDOW = "window:33333333-3333-7333-8333-333389abcdef"
  TITLE = "review｜初回報告の検証"

  def title_worker(shared: false, manual: false, fail_rename: false)
    pane = { block_id: BLOCK, label: "review" }
    window = { window_id: WINDOW, label: manual || shared ? "manual" : "Window 89abcdef",
               layers: [{ blocks: [pane] }] }
    window[:layers] << { blocks: [{ block_id: OTHER }] } if shared
    @env["VIEW"] = JSON.generate(session_id: SESSION, windows: [window])
    @env["RENAME_STATUS"] = fail_rename ? "1" : "0"
    @env["TMPDIR"] = @dir
    @env["CODEX_SQLITE_HOME"] = @dir
    stub("sqlite3", %Q{echo '"#{"A" * 64}"'})
    @env["LANG"] = "en_US.UTF-8"
    rex = File.join(@dir, "rex")
    actions = <<~'SH'
      "api call")
        test "$*" = "api call -s $SESSION session.view" || exit 51
        echo check >> "$HOME/views"
        echo "$VIEW" ;;
      "window rename"|"block rename")
        test -e "$HOME/queue" || echo "too early" >> "$HOME/early"
        printf '%s\0' "$@" >> "$HOME/rename" || exit 52
        echo recorded > "$HOME/rename.done"
        exit "$RENAME_STATUS" ;;
    SH
    File.write(rex, File.read(rex).sub('"session inspect"') { actions + '"session inspect"' })
    record = first_worker
    assert_includes cli("register", "--first-turn", @hint), "pending"
    record
  end

  def propose_title
    prompt = log("run").last
    start = Shellwords.split(prompt.lines.grep(/title\.rb start /).fetch(0))
    assert_equal "ruby", start.shift
    assert_equal ["start", "review"], start.last(2)
    out, err, status = Open3.capture3(@env, RbConfig.ruby, *start, unsetenv_others: true, chdir: @dir)
    assert status.success?, err
    assert JSON.parse(out).fetch("recorded")
    args = Shellwords.split(prompt.lines.grep(/ candidate --first-turn /).fetch(0))
    assert_equal "ruby", args.shift
    args[4] = "初回報告の検証"
    out, err, status = Open3.capture3(@env, RbConfig.ruby, *args, unsetenv_others: true, chdir: @dir)
    assert status.success?, err
    result = JSON.parse(out)
    assert_equal TITLE, result.fetch("candidate")
    assert_equal TITLE, result.fetch("codex_title")
    assert_equal "pending", result.fetch("rex")
    assert_empty log("views")
    assert_empty log("rename")
    assert_nil first_state["child_thread"]
  end

  def finish_title(*records, expected: "queued", expect_rename: false)
    assert_includes cli("report", "--first-turn", @hint, "private result"), "pending"
    assert_empty log("queue")
    first_done(*records)
    await_first(expected)
    if expected == "queued"
      # Stopping at the first view can invalidate the second ownership check.
      marker = File.join(@dir, expect_rename ? "rename.done" : "views")
      Timeout.timeout(5) { sleep 0.02 until File.size?(marker) }
      assert_operator File.readlines(File.join(@dir, "views")).size, :>=, 2 if expect_rename
    end
    stop_worker(BLOCK)
    assert_empty log("early")
    assert_empty log("focus")
    state_snapshot.each_value do |raw, _|
      refute_includes raw, TITLE.b
      refute_includes raw, "private result"
    end
  end

  def test_first_title_is_applied_once_by_the_confirmed_supervisor
    record = title_worker
    cli("_worker_title", @hint, "wrong｜別の担当", ok: false)
    cli("_worker_title", @hint, "review｜line\nbreak", ok: false)
    @env["CODEX_THREAD_ID"] = PARENT
    cli("_worker_title", @hint, TITLE, ok: false)
    @env["CODEX_THREAD_ID"] = CHILD
    cli("status", "--first-turn", @hint, "調査中")
    propose_title
    cli("status", "--first-turn", @hint, "検証中")
    cli("_worker_title", @hint, TITLE, ok: false)
    finish_title(record, expect_rename: true)
    assert_equal "検証中", first_state["summary"]
    assert_equal ["window", "rename", "-s", SESSION, WINDOW, TITLE], log("rename")
    assert_equal [PARENT], log("queue").each_slice(2).map(&:first)
    assert_equal "private result", JSON.parse(log("queue")[1].lines.last)["text"]
    cli("_worker_title", @hint, TITLE, ok: false)
  end

  def test_first_title_preserves_manual_window
    record = title_worker(manual: true)
    propose_title
    finish_title(record)
    assert_empty log("rename")
    assert_equal PARENT, log("queue").first
  end

  def test_first_title_shared_pane_failure_cannot_suppress_report
    record = title_worker(shared: true, fail_rename: true)
    propose_title
    finish_title(record, expect_rename: true)
    assert_equal ["block", "rename", "-s", SESSION, "-w", WINDOW, BLOCK, TITLE], log("rename")
    assert_equal [PARENT], log("queue").each_slice(2).map(&:first)
  end

  def test_first_title_never_applied_on_ambiguous_resume
    record = title_worker
    propose_title
    finish_title(record, record, expected: "failed")
    assert_empty log("queue")
    assert_empty log("views")
    assert_empty log("rename")
    assert_nil first_state["child_thread"]
  end

  def test_first_report_without_title_does_not_inspect_layout
    record = title_worker
    cli("report", "--first-turn", @hint, "result")
    cli("_worker_title", @hint, TITLE, ok: false)
    first_done(record)
    await_first("queued")
    cli("_worker_identity", ok: false)
    stop_worker(BLOCK)
    assert_equal [PARENT], log("queue").each_slice(2).map(&:first)
    assert_empty log("views")
    assert_empty log("rename")
  end
end
