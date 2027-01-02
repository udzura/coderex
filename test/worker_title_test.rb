# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"

class WorkerTitleTest < Minitest::Test
  SCRIPT = File.expand_path("../skills/coderex-worker/scripts/title.rb", __dir__)
  THREAD = "11111111-1111-7111-8111-111111111111"
  SESSION = "session:22222222-2222-7222-8222-222222222222"
  WINDOW = "window:33333333-3333-7333-8333-333389abcdef"
  BLOCK = "block:44444444-4444-7444-8444-444444444444"
  OTHER = "block:55555555-5555-7555-8555-555555555555"
  SUMMARY = "execve 監査の設計"
  TITLE = "unspin-audit｜#{SUMMARY}"

  def setup
    @dir = Dir.mktmpdir("worker title")
    @tool = File.join(@dir, "coderex")
    @env = { "HOME" => @dir, "PATH" => @dir, "REX_BIN_DIR" => @dir, "LANG" => "en_US.UTF-8",
             "CODEX_THREAD_ID" => THREAD, "REX_BLOCK" => OTHER, "CODEX_SQLITE_HOME" => @dir }
    @job = { task: "unspin-audit", session_id: SESSION, block_id: BLOCK }
    @pane = { block_id: BLOCK, label: @job[:task] }
    @window = { window_id: WINDOW, label: "Window 89abcdef", layers: [{ blocks: [@pane] }] }
    @view = { session_id: SESSION, windows: [@window] }
    stub("coderex", <<~'SH')
      test "$*" = "_worker_identity" || exit 51
      if test -f "$HOME/checked"; then echo "$NEXT_JOB"; else echo "$JOB"; fi
      : > "$HOME/checked"
    SH
    stub("rex", <<~'SH')
      if test "$*" = "api call -s $SESSION session.view"; then
        if test -f "$HOME/checked_view"; then echo "$NEXT_VIEW"; else echo "$VIEW"; fi
        : > "$HOME/checked_view"
        exit 0
      fi
      printf '%s\0' "$@" >> "$HOME/actions"
      exit "$RENAME_STATUS"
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

  def invoke(summary = SUMMARY, ok: true, next_view: @view, next_job: @job, rename_status: 0)
    %w[checked checked_view actions].each do |name|
      file = File.join(@dir, name)
      File.delete(file) if File.exist?(file)
    end
    env = @env.merge("SESSION" => SESSION, "JOB" => JSON.generate(@job), "NEXT_JOB" => JSON.generate(next_job),
                     "VIEW" => JSON.generate(@view), "NEXT_VIEW" => JSON.generate(next_view),
                     "RENAME_STATUS" => rename_status.to_s)
    out, err, status = Open3.capture3(env, RbConfig.ruby, "--disable-gems", SCRIPT, @tool, summary, unsetenv_others: true, chdir: @dir)
    assert_equal ok, status.success?, err
    refute_includes out + err, "private"
    ok ? JSON.parse(out) : assert_empty(out)
  end

  def actions
    file = File.join(@dir, "actions")
    File.exist?(file) ? File.read(file).split("\0") : []
  end

  def test_only_the_owned_window_is_renamed_and_only_once
    other = WINDOW.sub("89abcdef", "01234567")
    @view[:windows] << { window_id: other, layers: [{ blocks: [{ block_id: OTHER }] }] }
    @view[:active_window_id] = other
    assert_equal "window", invoke.fetch("rex")
    assert_equal ["window", "rename", "-s", SESSION, WINDOW, TITLE], actions
    @window[:label] = TITLE
    assert_equal "skipped", invoke.fetch("rex")
    assert_empty actions
  end

  def test_shared_window_including_floating_layers_only_renames_our_original_block
    @window[:label] = "private window"
    @window[:focused_block_id] = OTHER
    @window[:layers] << { kind: "floating", state: "minimized", blocks: [{ block_id: OTHER }] }
    assert_equal "block", invoke.fetch("rex")
    assert_equal ["block", "rename", "-s", SESSION, "-w", WINDOW, BLOCK, TITLE], actions
    @pane[:label] = "private block"
    invoke
    assert_empty actions
  end

  def test_manual_window_names_and_uncertain_layouts_are_preserved
    ["Window 01234567", "private window", nil, @job[:task]].each do |label|
      @window[:label] = label
      invoke
      assert_empty actions
    end
    @window[:label] = "Window 89abcdef"
    @window[:layers] << { blocks: [@pane] }
    invoke
    assert_empty actions
    @window[:layers] = [{ blocks: [{ block_id: OTHER, label: @job[:task] }] }]
    invoke
    assert_empty actions
    @window.delete(:layers)
    invoke
    assert_empty actions
  end

  def test_ambiguous_or_short_window_ids_never_select_a_target
    @view[:windows] << @window.merge(window_id: WINDOW.sub("89abcdef", "01234567"))
    invoke
    assert_empty actions
    @view[:windows].pop
    @window[:window_id] = "window:89abcdef"
    invoke
    assert_empty actions
  end

  def test_changes_before_rename_and_invalid_identity
    invoke(next_view: @view.merge(session_id: SESSION.succ))
    assert_empty actions
    invoke(next_view: @view.merge(windows: [@window.merge(label: "private edit")]))
    assert_empty actions
    split = @window.merge(layers: [{ blocks: [@pane, { block_id: OTHER }] }])
    invoke(next_view: @view.merge(windows: [split]))
    assert_empty actions
    invoke(next_job: @job.merge(block_id: OTHER), ok: false)
    assert_empty actions
    @job[:block_id] = "block:444444"
    invoke(ok: false)
    assert_empty actions
  end

  def test_no_retry_or_fallback_on_failure
    assert_equal "failed", invoke(rename_status: 1).fetch("rex")
    assert_equal ["window", "rename", "-s", SESSION, WINDOW, TITLE], actions
    stub("coderex", "exit 1\n")
    invoke(ok: false)
    assert_empty actions
  end

  def test_invalid_titles
    [" ", "two\nlines", "a\u2028b", "/private/path", "a" * 129].each do |summary|
      invoke(summary, ok: false)
      assert_empty actions
    end
  end

  def test_only_an_unnamed_current_thread_gets_a_codex_title
    assert_nil invoke.fetch("codex_title")
    sqlite = ENV.fetch("PATH").split(":").map { |d| File.join(d, "sqlite3") }.find { |f| File.executable?(f) }
    skip "sqlite3 not installed" unless sqlite
    @env["SQLITE"] = sqlite
    stub("sqlite3", <<~'SH')
      test "$3" = "-readonly" && test "$4" = "$HOME/state_5.sqlite" || exit 52
      exec "$SQLITE" "$@"
    SH
    db = File.join(@dir, "state_5.sqlite")
    run_sql = ->(sql) { system(@env, sqlite, "-init", File::NULL, db, sql, unsetenv_others: true, exception: true) }
    run_sql.call(<<~SQL)
      CREATE TABLE threads(id TEXT PRIMARY KEY, name TEXT, title TEXT, first_user_message TEXT, archived INTEGER);
      INSERT INTO threads VALUES ('#{THREAD.succ}', NULL, '', 'private prompt', 0);
    SQL
    assert_nil invoke.fetch("codex_title")
    run_sql.call("INSERT INTO threads VALUES ('#{THREAD}', NULL, 'private prompt', 'private prompt', 0)")
    assert_equal TITLE, invoke.fetch("codex_title")
    run_sql.call("UPDATE threads SET name = 'private name' WHERE id = '#{THREAD}'")
    assert_nil invoke.fetch("codex_title")
    run_sql.call("UPDATE threads SET name = NULL, title = 'private title' WHERE id = '#{THREAD}'")
    assert_nil invoke.fetch("codex_title")
  end
end
