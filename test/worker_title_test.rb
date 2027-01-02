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
    @env = { "HOME" => @dir, "TMPDIR" => @dir, "PATH" => @dir, "REX_BIN_DIR" => @dir, "LANG" => "en_US.UTF-8",
             "CODEX_THREAD_ID" => THREAD, "REX_BLOCK" => OTHER, "CODEX_SQLITE_HOME" => @dir }
    @job = { task: "unspin-audit", session_id: SESSION, block_id: BLOCK }
    @pane = { block_id: BLOCK, label: @job[:task] }
    @window = { window_id: WINDOW, label: "Window 89abcdef", layers: [{ blocks: [@pane] }] }
    @view = { session_id: SESSION, windows: [@window] }
    # macOS system Ruby's tmpdir loads rbconfig, which runs uname.
    stub("uname", 'exec /usr/bin/uname "$@"')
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

  def invoke(title = TITLE, **options)
    run_title("rex", @tool, title, **options)
  end

  def run_title(*args, ok: true, next_view: @view, next_job: @job, rename_status: 0)
    %w[checked checked_view actions].each do |name|
      file = File.join(@dir, name)
      File.delete(file) if File.exist?(file)
    end
    env = @env.merge("SESSION" => SESSION, "JOB" => JSON.generate(@job), "NEXT_JOB" => JSON.generate(next_job),
                     "VIEW" => JSON.generate(@view), "NEXT_VIEW" => JSON.generate(next_view),
                     "RENAME_STATUS" => rename_status.to_s)
    out, err, status = Open3.capture3(env, RbConfig.ruby, "--disable-gems", SCRIPT, *args,
                                     unsetenv_others: true, chdir: @dir)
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
    assert_equal "skipped", invoke(next_job: @job.merge(block_id: OTHER)).fetch("rex")
    assert_empty actions
    @job[:block_id] = "block:444444"
    assert_equal "skipped", invoke.fetch("rex")
    assert_empty actions
  end

  def test_no_retry_or_fallback_on_failure
    assert_equal "failed", invoke(rename_status: 1).fetch("rex")
    assert_equal ["window", "rename", "-s", SESSION, WINDOW, TITLE], actions
    stub("coderex", "exit 1\n")
    assert_equal "skipped", invoke.fetch("rex")
    assert_empty actions
  end

  def test_invalid_titles
    [" ", "two\nlines", "a\u2028b", "/private/path", "a" * 129].each do |summary|
      run_title("candidate", @job[:task], summary, ok: false)
      assert_equal "skipped", invoke("#{@job[:task]}｜#{summary}").fetch("rex")
      assert_empty actions
    end
  end

  def test_title_must_match_the_verified_task
    assert_equal "skipped", invoke("other｜#{SUMMARY}").fetch("rex")
    refute File.exist?(File.join(@dir, "checked_view"))
    assert_empty actions
  end

  def sql(statement)
    system(@env, @env.fetch("SQLITE"), "-init", File::NULL, File.join(@dir, "state_5.sqlite"),
           statement, unsetenv_others: true, exception: true)
  end

  def create_thread(name: "'private generated'", age: 12, title: "'private prompt'")
    sqlite = ENV.fetch("PATH").split(":").map { |d| File.join(d, "sqlite3") }.find { |f| File.executable?(f) }
    skip "sqlite3 not installed" unless sqlite
    @env["SQLITE"] = sqlite
    stub("sqlite3", <<~'SH')
      test "$3" = "-readonly" && test "$4" = "$HOME/state_5.sqlite" || exit 52
      exec "$SQLITE" "$@"
    SH
    created = (Time.now.to_i - age) * 1000
    sql(<<~SQL)
      CREATE TABLE threads(id TEXT PRIMARY KEY, created_at_ms INTEGER, name TEXT,
                           title TEXT, first_user_message TEXT, archived INTEGER);
      INSERT INTO threads VALUES ('#{THREAD.succ}', #{created}, NULL, '', 'private prompt', 0);
      INSERT INTO threads VALUES ('#{THREAD}', #{created}, #{name}, #{title}, 'private prompt', 0);
    SQL
  end

  def start
    run_title("start", @job[:task]).fetch("recorded")
  end

  def candidate(task = @job[:task])
    run_title("candidate", "--first-turn", task, SUMMARY)
  end

  def test_short_first_turn_with_generated_name_and_unverified_rex
    create_thread
    stub("coderex", "exit 1\n")
    assert start
    marker = File.join(@dir, "coderex-worker-title-#{THREAD}")
    assert_equal 0o600, File.stat(marker).mode & 0o777
    assert_match(/\A[0-9A-F]{64}\z/, File.read(marker))
    result = candidate
    assert_equal TITLE, result.fetch("codex_title")
    assert_equal TITLE, result.fetch("candidate")
    assert_empty actions
    assert_empty File.read(marker)
    assert_equal "skipped", invoke(result.fetch("candidate")).fetch("rex")
    refute File.exist?(File.join(@dir, "checked_view"))
    assert_empty actions
  end

  def test_unchanged_blank_name_and_verified_rex_use_the_same_title
    create_thread(name: "NULL")
    assert start
    result = candidate
    assert_equal TITLE, result.fetch("codex_title")
    refute File.exist?(File.join(@dir, "checked"))
    assert_empty actions
    assert_equal "window", invoke(result.fetch("candidate")).fetch("rex")
    assert_equal result.fetch("codex_title"), actions.last
    refute start
    assert_nil candidate.fetch("codex_title")
  end

  def test_manual_name_change_even_between_two_nonempty_names
    create_thread
    assert start
    sql("UPDATE threads SET name = 'private manual' WHERE id = '#{THREAD}'")
    assert_nil candidate.fetch("codex_title")
    sql("UPDATE threads SET name = 'private generated' WHERE id = '#{THREAD}'")
    assert_nil candidate.fetch("codex_title")
    assert_empty actions
  end

  def test_late_name_after_blank_baseline_is_not_assumed_automatic
    create_thread(name: "NULL")
    assert start
    sql("UPDATE threads SET name = 'private manual' WHERE id = '#{THREAD}'")
    assert_nil candidate.fetch("codex_title")
  end

  def test_old_thread_and_follow_up_without_a_baseline
    create_thread(age: 600)
    assert_nil candidate.fetch("codex_title")
    refute start
    assert_nil candidate.fetch("codex_title")
  end

  def test_resume_cannot_use_an_unconsumed_sample
    create_thread
    assert start
    result = run_title("candidate", @job[:task], SUMMARY)
    assert_nil result.fetch("codex_title")
    assert_nil candidate.fetch("codex_title")
    assert_empty actions
  end

  def test_new_registration_does_not_replace_the_initial_sample_after_a_manual_rename
    create_thread
    assert start
    sql("UPDATE threads SET name = 'private manual' WHERE id = '#{THREAD}'")
    refute start
    assert_nil candidate.fetch("codex_title")
  end

  def test_nondefault_title_is_protected_from_the_start
    create_thread(title: "'private manual'")
    refute start
    assert_nil candidate.fetch("codex_title")
  end

  def test_mismatched_assignment_cannot_use_the_initial_sample
    create_thread
    assert start
    assert_nil candidate("another").fetch("codex_title")
  end

  def test_unavailable_database_does_not_disable_rex_candidate_or_rearm_the_check
    refute start
    create_thread
    refute start
    result = candidate
    assert_nil result.fetch("codex_title")
    assert_equal TITLE, result.fetch("candidate")
    assert_empty actions
  end

  def test_check_fails_closed_if_thread_is_archived
    create_thread
    assert start
    sql("UPDATE threads SET archived = 1 WHERE id = '#{THREAD}'")
    assert_nil candidate.fetch("codex_title")
  end
end
