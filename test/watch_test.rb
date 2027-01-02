# frozen_string_literal: true

require "fileutils"
require "io/console"
require "json"
require "minitest/autorun"
require "open3"
require "pty"
require "rbconfig"
require "tmpdir"
require "timeout"
require_relative "../skills/coderex-watch/scripts/display"

class WatchTest < Minitest::Test
  SCRIPT = File.expand_path("../skills/coderex-watch/scripts/watch.rb", __dir__)
  THREAD = "11111111-1111-7111-8111-111111111111"
  STALE = "block:22222222-2222-7222-8222-222222222222"
  PARENT = "block:33333333-3333-7333-8333-333333333333"
  VIEW = "block:44444444-4444-7444-8444-444444444444"
  WINDOW = "window:55555555-5555-7555-8555-555555555555"
  SESSION = "session:66666666-6666-7666-8666-666666666666"

  def setup
    @dir = File.realpath(Dir.mktmpdir("watch"))
    @cwd = File.join(@dir, "work tree")
    Dir.mkdir(@cwd)
    @env = { "HOME" => @dir, "PATH" => @cwd, "LANG" => "en_US.UTF-8", "SECRET" => "PRIVATE",
             "REX_BIN_DIR" => "..", "CODEX_THREAD_ID" => THREAD, "REX_BLOCK" => STALE,
             "CODEREX_STATE_DIR" => "my state", "XDG_STATE_HOME" => "other state" }
    @env["SESSION"] = SESSION
    @env["PROCESS"] = JSON.generate(child: { name: "login" }, foreground: { name: "codex", pid: 123 })
    @tool = File.join(@dir, "fake coderex")
    @record = { program: "codex", chosen: true, trusted: true, owner: { pid: 123 },
                command: ["/bin/codex", "resume", THREAD] }
    @no_rule = @record.except(:trusted).merge(untrusted_reason: "no_rule", owner: { name: "codex", pid: 123 })
    records(PARENT => [@record], STALE => [@record.merge(command: ["codex", "resume", STALE.delete_prefix("block:")])])
    File.write("#{@dir}/created", JSON.generate(window_id: WINDOW, block_ids: [VIEW]))
    File.write("#{@dir}/jobs", "[]")
    stub("rex", <<~'RUBY')
      File.open("#{__dir__}/rex.log", "a") { |f| f.puts JSON.generate(ARGV) }
      blocks = JSON.parse(File.read("#{__dir__}/records"))
      case ARGV.take(2)
      when ["block", "ls"]
        abort unless ARGV.drop(2) == %w[-A -q --short=false]
        puts blocks.keys
      when ["block", "call"]
        abort unless ARGV[2] == "-b"
        case ARGV[4]
        when "program_resume_records" then puts JSON.generate(records: blocks.fetch(ARGV[3]))
        when "process" then puts ENV.fetch("PROCESS")
        else abort
        end
      when ["session", "inspect"] then puts JSON.generate(session_id: ENV.fetch("SESSION"))
      when ["run", "-s"] then puts File.read("#{__dir__}/created")
      when ["window", "rename"] then exit 0
      else abort "PRIVATE"
      end
    RUBY
    stub("fake coderex", <<~'RUBY')
      File.open("#{__dir__}/calls", "a") do |f|
        f.puts JSON.generate([ARGV, Dir.pwd, ENV.values_at("CODEX_THREAD_ID", "REX_BLOCK", "CODEREX_STATE_DIR", "REX_BIN_DIR")])
      end
      abort unless ARGV == %w[ls --json]
      puts File.read("#{__dir__}/jobs")
      abort "PRIVATE" if File.exist?("#{__dir__}/fail")
    RUBY
  end

  def stub(name, code)
    file = File.join(@dir, name)
    File.write(file, "#!#{RbConfig.ruby}\nrequire 'json'\n" + code)
    File.chmod(0700, file)
  end

  def records(blocks)
    File.write("#{@dir}/records", JSON.generate(blocks))
  end

  def teardown
    stop_view if @pid
    FileUtils.remove_entry(@dir)
  end

  def log(file = "rex.log")
    path = File.join(@dir, file)
    File.exist?(path) ? File.readlines(path).map { |line| JSON.parse(line) } : []
  end

  def reject_launch(*args)
    out, err, status = Open3.capture3(@env, RbConfig.ruby, SCRIPT, @tool, *args, unsetenv_others: true, chdir: @cwd)
    refute status.success?
    assert_empty out
    refute_includes err, "PRIVATE"
    err
  end

  def start_view(env = @env, command = [RbConfig.ruby, SCRIPT, "--view", @tool])
    @pid = Process.spawn(env, *command, unsetenv_others: true, chdir: @cwd,
                         out: "#{@dir}/screen", err: "#{@dir}/err")
    screen
  end

  def screen(frames = 1)
    Timeout.timeout(5) do
      loop do
        text = File.read("#{@dir}/screen")
        return text if text.scan("\e[?7h").size >= frames
        sleep 0.02
      end
    end
  end

  def stop_view
    Process.kill("INT", @pid)
    status = Timeout.timeout(5) { Process.wait2(@pid).last }
    @pid = nil
    assert status.success?, File.read("#{@dir}/err")
    assert_empty File.read("#{@dir}/err")
    assert_includes File.read("#{@dir}/screen"), "\e[?1049l"
  end

  # Emulate rex run with a fresh terminal environment, copying only --env.
  def launch(*args)
    Open3.popen3(@env, RbConfig.ruby, SCRIPT, @tool, *args, unsetenv_others: true, chdir: @cwd) do |_, out, err, child|
      run = nil
      Timeout.timeout(5) do
        until (run = log.find { |call| call.first == "run" })
          flunk err.read unless child.alive?
          sleep 0.02
        end
      end
      assert_includes log, ["session", "inspect", PARENT, "--json"]
      assert_equal SESSION, run[run.index("-s") + 1]
      assert_equal @cwd, run[run.index("--cwd") + 1]
      assert_includes run, "--focus=false"
      assert_includes run, "--shell=none"
      assert_empty run & %w[--wait --keep-open --split]
      env = { "HOME" => @dir, "PATH" => @cwd, "REX_BLOCK" => VIEW, "LANG" => "en_US.UTF-8" }
      run.each_cons(2) do |flag, spec|
        next unless flag == "--env"
        key, value = spec.split("=", 2)
        assert_includes %w[CODEX_THREAD_ID CODEREX_STATE_DIR REX_BIN_DIR NO_COLOR], key
        assert_nil value if key == "CODEX_THREAD_ID"
        env[key] = value || @env.fetch(key)
      end
      yield if block_given?
      start_view(env, run.drop(run.index("--") + 1))
      assert child.value.success?, err.read
      assert_includes out.read, VIEW
    end
  end

  def test_parent_session_environment_and_duplicate_launch
    @env["TERM"] = "dumb" # The launcher and the Rex terminal can have different capabilities.
    launch { assert_includes reject_launch, "already" }
    refute_includes log.flatten, "NO_COLOR=1"
    assert_includes screen, "60秒"
    assert_equal [[%w[ls --json], @cwd, [THREAD, VIEW, "#{@cwd}/my state", @dir]]], log("calls")
    assert_includes reject_launch, "already"
    assert_equal 1, log.count { |args| args.first == "run" }
    assert_equal [["window", "rename", "-s", SESSION, WINDOW, "coderex-watch"]],
                 log.reject { |args| %w[block session run].include?(args.first) }
    refute_includes log.flatten, "PRIVATE"
    stop_view
    File.truncate("#{@dir}/rex.log", 0)
    @env["NO_COLOR"] = "PRIVATE"
    launch("15")
    assert_includes screen, "15秒"
    assert_includes log.find { |args| args.first == "run" }, "NO_COLOR=1"
    refute_includes log.flatten, "PRIVATE"
  end

  def test_resumed_parent_without_a_rex_trust_rule
    records(PARENT => [@no_rule]) # The daemon's old REX_BLOCK no longer exists.
    launch
    assert_equal 1, log.count { |args| args.first == "run" }
    refute_includes log.flatten, @no_rule[:command].first
    assert_equal [THREAD, VIEW], log("calls").first.last.first(2)
  end

  def test_no_rule_requires_the_exact_parent_and_foreground_codex
    [
      { trusted: false }, { trusted: nil }, { untrusted_reason: "other" }, { untrusted_reason: nil },
      { chosen: false }, { program: "other" }, { owner: { pid: 123 } },
      { owner: { name: "sh", pid: 123 } }, { owner: { name: "codex", pid: 999 } },
      { command: ["codex", "resume", THREAD] }, { command: ["/bin/other", "resume", THREAD] },
      { command: ["/bin/codex", "resume", STALE.delete_prefix("block:")] },
      { command: @no_rule[:command] + ["extra"] }
    ].each do |change|
      records(PARENT => [@no_rule.merge(change)])
      reject_launch
    end
    records(PARENT => [@no_rule, @record])
    reject_launch
    records(PARENT => [@no_rule], STALE => [@record])
    reject_launch
    records(PARENT => [@no_rule])
    [nil, { pid: 123 }, { name: "sh", pid: 123 }, { name: "codex", pid: 999 }].each do |foreground|
      @env["PROCESS"] = JSON.generate(child: @no_rule[:owner], foreground: foreground)
      reject_launch
    end
    refute log.any? { |args| %w[session run window].include?(args.first) }
  end

  def test_no_fallback_if_session_lookup_fails
    @env["SESSION"] = ""
    reject_launch
    assert_includes log, ["session", "inspect", PARENT, "--json"]
    refute log.any? { |args| args.first == "run" }
  end

  def test_path_and_xdg_fallback_and_recovery
    @env.update("REX_BIN_DIR" => nil, "PATH" => @dir, "CODEREX_STATE_DIR" => "")
    File.write("#{@dir}/fail", "")
    launch("1")
    assert_equal [THREAD, VIEW, "#{@cwd}/other state/coderex", @dir], log("calls").first.last
    assert_includes screen, "取得失敗"
    refute_includes screen, "0件"
    File.delete("#{@dir}/fail")
    text = screen(2)
    assert_includes text, "担当 0件"
    assert_equal 2, text.scan("\e[H\e[2J").length
    assert_equal 1, text.scan("\e[?1049h").length
    refute_includes text, "PRIVATE"
  end

  def test_no_run_for_uncertain_parent_or_invalid_interval
    [[], [@record, @record], [@record.merge(trusted: false)], [@record.merge(owner: { pid: 999 })]].each do |list|
      records(PARENT => list)
      reject_launch
    end
    records(PARENT => [@record], STALE => [@record])
    reject_launch
    refute log.any? { |args| args.first == "run" }
    records(PARENT => [@record])
    calls = log
    %w[0 -1 1.5 bad].each { |interval| reject_launch(interval) }
    @env.delete("CODEX_THREAD_ID")
    reject_launch
    assert_equal calls, log
  end

  def test_failed_run_does_not_rename_or_retry
    File.write("#{@dir}/created", "PRIVATE")
    reject_launch
    assert_equal ["run"], log.reject { |args| %w[block session].include?(args.first) }.map(&:first)
  end

  def job(name, state, live = true, **fields)
    { task: name, parent_thread: THREAD, block_id: PARENT, state: state, live: live,
      updated_at: Time.now.to_i - 130, cwd: "PRIVATE", message: "PRIVATE" }.merge(fields)
  end

  def test_counts_current_jobs_and_only_displays_safe_fields
    jobs = [job("api", "working", progress: 30), job("api", "idle", block_id: STALE),
            job("api", "error", false, exit_code: 31), job("tests", "blocked", kind: "permission", progress: 0),
            job("db", "done"), job("docs", "closed", false), job("build", "error", false, exit_code: 7),
            job("build", "done", false, exit_code: 0, updated_at: 1), job("ci", "error"),
            job("task", "blocked", kind: "PRIVATE", progress: "PRIVATE")]
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    text = start_view
    assert_includes text, "担当 8件"
    assert_includes text, "判断待ち 2  エラー 1  作業中 1  待機 2  非稼働 2"
    assert_match(/tests +承認待ち +2分 +- 0%/, text)
    assert_match(/api \(333333\) +作業中 +2分 +- 30%/, text)
    assert_match(/api \(222222\) +待機 +2分 +-/, text)
    assert_match(/build +異常終了 +2分 +exit=7 -/, text)
    refute_match(/PRIVATE|exit=0|exit=31|#{THREAD}/, text)
  end

  def test_working_blocked_waiting_inactive_then_unrounded_display_age
    now = 10_000
    jobs = [
      job("api", "working", updated_at: now - 1, summary: "確認中", summary_at: now - 175),
      job("db", "done", updated_at: now - 1, summary: "完了", summary_at: now - 40),
      job("old", "working", false, updated_at: now - 6),
      job("cli", "starting", updated_at: now - 123),
      job("ask", "blocked", updated_at: now - 9, summary: "PRIVATE", summary_at: now - 2, first_turn: "failed"),
      job("web", "running", updated_at: now - 3, summary: "準備中", summary_at: now - 121, first_turn: "waiting"),
      job("bad", "error", updated_at: now - 8, summary: "\e[31mPRIVATE", summary_at: now - 1),
      job("ui", "idle", updated_at: now - 5),
      job("auth", "blocked", kind: "auth", updated_at: now - 7),
      job("stop", "error", false, exit_code: 7, updated_at: now - 1),
      job("other", "unknown", updated_at: now - 10)
    ]
    lines = WatchDisplay.new(14, 80).lines(JSON.parse(JSON.generate(jobs)), 60, Time.at(now))
    rows = lines.drop(3)
    assert_equal %w[web cli api auth bad ask ui other db stop old], rows.map { |row| row.split.first }
    assert_equal 3, rows.first(3).grep(/2分/).size
    assert_includes rows.first, "仮 準備中"
    assert_match(/stop +異常終了 +1秒 +exit=7/, rows[-2])
    assert_match(/old +非稼働 +6秒/, rows.last)
    refute_includes lines.join, "PRIVATE"
  end

  def test_same_timestamp_uses_task_then_full_block_id_across_pages
    jobs = [
      job("zzz", "blocked", block_id: STALE),
      job("ops", "done"),
      job("api", "done", block_id: PARENT.sub(/.{6}\z/, "000000")),
      job("api", "idle", block_id: STALE.sub(/.{6}\z/, "ffffff")),
      job("aaa", "done", false, block_id: VIEW)
    ]
    jobs.each { |job| job[:updated_at] = 900 }
    jobs = JSON.parse(JSON.generate(jobs))
    display = WatchDisplay.new(6, 80)
    pages = 3.times.map { |page| display.lines(jobs, 60, Time.at(1000), page: page) }
    assert_equal 3, display.page_count
    assert_match(/^zzz /, pages[0][3])
    assert_match(/^api \(ffffff\)/, pages[0][4])
    assert_match(/^api \(000000\)/, pages[1][3])
    assert_match(/^ops /, pages[1][4])
    assert_match(/^aaa /, pages[2][3])
  end

  def test_milestones_are_per_block_and_use_their_own_timestamp
    old = { summary: "境界値を確認", summary_at: Time.now.to_i - 90_000 }
    jobs = [job("api", "done", **old, first_turn: "queued"), job("db", "idle", **old, first_turn: "registered"),
            job("docs", "idle", false, **old), job("docs", "working", block_id: VIEW, from_resume: true),
            job("ui", "working", **old, first_turn: "waiting"), job("ci", "done", **old, first_turn: "sending"),
            job("ops", "working", **old), job("legacy", "idle")]
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    text = start_view.delete_suffix("\e[?7h")
    assert_includes text, "担当 7件"
    %w[api db ops].each { |task| assert_match(/#{task} +\S+ +1日 +境界値を確認/, text) }
    %w[ui ci].each { |task| assert_match(/#{task} +\S+ +1日 +仮 境界値を確認/, text) }
    %w[docs legacy].each { |task| assert_match(/#{task} +\S+ +2分 +-$/, text) }
    assert_equal 5, text.scan("境界値を確認").size
    refute_includes text, "PRIVATE"
  end

  def test_invalid_or_unconfirmed_milestones_are_omitted_without_losing_jobs
    at = Time.now.to_i - 600
    bad = ["", "　 ", nil, 1, ["PRIVATE"], "PRIVATE" + "x" * 94, "\u0301PRIVATE",
           "PRIVATE\n次", "PRIVATE\r", "PRIVATE\t", "\e[31mPRIVATE", "\e]52;c;PRIVATE\a",
           "\u009bPRIVATE", "PRIVATE\u007f", "PRIVATE\u2028", "\u202ePRIVATE", "PRIVATE\u200d", "\u3164"]
    jobs = bad.each_with_index.map { |value, i| job("job#{i}", "working", summary: value, summary_at: at) }
    %w[failed unknown unexpected].each do |phase|
      jobs << job(phase, "error", first_turn: phase, summary: "PRIVATE", summary_at: at)
    end
    [nil, "invalid", -1, Time.now.to_i + 600].each_with_index do |stamp, i|
      jobs << job("bad#{i}", "idle", summary: "PRIVATE", summary_at: stamp)
    end
    jobs = JSON.parse(JSON.generate(jobs))
    jobs << jobs.first.merge("summary" => "PRIVATE\xFF")
    lines = WatchDisplay.new(40, 80).lines(jobs, 60)
    assert_equal jobs.size, lines.grep(/2分 +-$/).size
    refute_match(/PRIVATE|\e/, lines.join)
  end

  def read_frame(master, mouse: false)
    raw = +"".b
    marker = mouse ? "\e[?1000h" : "\e[?7h"
    raw << master.readpartial(8192) until raw.include?(marker)
    raw.force_encoding("UTF-8")
  end

  def terminal(rows, columns, env = {}, *interval)
    PTY.open do |master, slave|
      slave.winsize = [rows, columns]
      pid = Process.spawn(@env.merge("TERM" => "xterm-256color").merge(env), RbConfig.ruby, SCRIPT, "--view", @tool, *interval,
                          unsetenv_others: true, chdir: @cwd, in: slave, out: slave, err: "#{@dir}/err")
      slave.close
      raw = nil
      Timeout.timeout(6) do
        raw = read_frame(master)
        yield master, pid, raw if block_given?
        Process.kill("INT", pid)
        raw << master.readpartial(8192) until raw.include?("\e[?1049l")
        status = Process.wait2(pid).last
        pid = nil
        assert status.success?, File.read("#{@dir}/err")
      end
      raw
    ensure
      if pid
        Process.kill("KILL", pid)
        Process.wait(pid)
      end
    end
  end

  def test_resize_redraws_cached_jobs_without_postponing_the_next_fetch
    jobs = [job("api", "working", summary: "確認中の項目は全部で五つ", summary_at: Time.now.to_i)]
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    raw = terminal(14, 80, { "NO_COLOR" => "1" }, "3") do |master, pid, first|
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_includes first, "確認中の項目は全部で五つ"
      File.write("#{@dir}/jobs", "[]")
      assert_nil IO.select([master], nil, nil, 1.5)
      master.winsize = [5, 32]
      Process.kill("WINCH", pid) # The isolated PTY is not the child's controlling terminal.
      assert IO.select([master], nil, nil, 1), "no immediate redraw"
      small = read_frame(master)
      assert_includes small, first[/\d\d:\d\d:\d\d/]
      assert_includes small, "担当 状態"
      assert_match(/確認中の項目\r?\n {19}は全部で五つ/, small)
      refute_match(/\e\[[\d;]*m/, small)
      assert_equal 1, log("calls").size

      assert_includes read_frame(master), "担当 0件"
      assert_in_delta 3, Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, 1
      assert_equal 2, log("calls").size
    end
    assert raw.end_with?("\e[?7h\e[?1049l")
    assert File.zero?("#{@cwd}/my state/watch/#{THREAD}")
  end

  def test_resize_keeps_an_unsuccessful_fetch_until_the_next_interval
    File.write("#{@dir}/fail", "")
    terminal(14, 80) do |master, pid, _|
      File.delete("#{@dir}/fail")
      master.winsize = [4, 32]
      Process.kill("WINCH", pid)
      small = read_frame(master)
      assert_includes small, "\e[31m取得失敗\e[0m"
      refute_includes small, "0件"
      assert_equal 1, log("calls").size
    end
  end

  def test_only_long_milestones_wrap_and_only_overflowing_second_lines_are_clipped
    first = "Aか\u3099👩🏽‍💻e\u0301🇯🇵!試" # 11 cells, leaving one cell before a wide glyph.
    second = "語CB👨‍👩‍👦確認中" # 12 cells.
    at = Time.now.to_i - 130
    jobs = ["確認中の項目", nil, first + second, first + second + "!"].map.with_index do |text, i|
      job("t#{i}", "idle", summary: text, summary_at: at, updated_at: at)
    end
    rows = WatchDisplay.new(14, 32).lines(JSON.parse(JSON.generate(jobs)), 60).drop(3)
    assert_equal 6, rows.size
    assert rows[0].end_with?("確認中の項目")
    assert rows[1].end_with?("-")
    assert rows[2].end_with?(first)
    assert_equal " " * 19 + second, rows[3]
    assert rows[4].end_with?(first)
    assert_equal " " * 19 + "語CB👨‍👩‍👦確認…", rows[5]
  end

  def test_short_ascii_runs_move_together_on_an_eighty_column_terminal
    prefix = "試験" * 13 # Each ASCII token starts in the last available cell.
    long_id = "abcd" * 10
    jobs = [job("api", "idle", summary: "#{prefix}A残り42件", summary_at: Time.now.to_i),
            job("ui", "idle", summary: "#{prefix}demo a1b2c3d", summary_at: Time.now.to_i),
            job("db", "idle", summary: "#{prefix}data #{long_id}", summary_at: Time.now.to_i)]
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    frame = terminal(13, 80, "NO_COLOR" => "1").split("\e[?7h").first
    assert_match(/A残り\r?\n {21}42件/, frame)
    assert_match(/demo \r?\n {21}a1b2c3d/, frame)
    assert_match(/data a\r?\n {21}#{long_id[1..]}/, frame)
    refute_includes frame, "…"
  end

  def test_narrow_wrap_keeps_graphemes_and_does_not_introduce_truncation
    # Each line has 12 cells. Only move a token if the second line can show it.
    [
      ["確認中の値", "AB12👩🏽‍💻e\u0301完了"],
      ["確認中の値AB", "12作業を完了"],
      ["確認中abcdef", "0123456789"],
      ["確認中の値", "AB12試験試…", "確認中の値AB12" + "試験" * 4],
      ["確認中abcdef", "0123456789…", "確認中abcdef0123456789XYZ"]
    ].each do |first, second, text|
      jobs = [job("api", "working", summary: text || first + second, summary_at: Time.now.to_i)]
      rows = WatchDisplay.new(13, 32).lines(JSON.parse(JSON.generate(jobs)), 60).drop(3)
      assert rows.first.end_with?(first), rows.inspect
      assert_equal " " * 19 + second, rows.last
    end
  end

  def test_height_never_splits_a_session_when_one_line_remains
    at = Time.now.to_i - 130
    jobs = 14.times.map do |i|
      state = i.zero? ? "blocked" : i < 3 ? "working" : "idle"
      text = i.zero? ? "確認待ち" : "長い現況の折り返しを確認しています。二行目も同じ欄に表示します。"
      job("task%02d" % i, state, summary: text, summary_at: at)
    end
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    raw = terminal(14, 78)
    frame = raw.split("\e[?7l").last.split("\e[?7h").first.gsub(/\e\[\d+m/, "")
    assert_includes frame, "待機 11"
    assert_equal 5, frame.lines.grep(/^task/).size
    assert_equal 4, frame.lines.grep(/^ {23}/).size
    assert_includes frame, "ほか 9件"
    refute_includes frame, "task05"
    refute_includes frame, "…"
    assert_operator frame.lines.size, :<=, 14
  end

  def test_page_keys_and_resize_reuse_the_same_snapshot_and_restore_the_terminal
    at = Time.now.to_i - 60
    jobs = 14.times.map do |i|
      job("task%02d" % i, i < 3 ? "working" : "idle", summary: "確認" * 18, summary_at: at + i)
    end
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    raw = terminal(14, 78, { "NO_COLOR" => "1" }) do |master, pid, first|
      assert_includes first, "1/3 p前 n次 m:クリックOFF ほか 9件"
      all = first.scan(/task\d+/)
      File.write("#{@dir}/jobs", "[]")
      master.write("n")
      second = read_frame(master)
      assert_includes second, "2/3"
      all.concat(second.scan(/task\d+/))
      master.write("n")
      last = read_frame(master)
      assert_includes last, "3/3 p前 n次 m:クリックOFF ほか 10件"
      expected = jobs.take(3).reverse + jobs.drop(3).reverse
      assert_equal expected.map { |j| j[:task] }, all + last.scan(/task\d+/)
      master.write("p")
      assert_equal second, read_frame(master)

      master.winsize = [34, 78]
      Process.kill("WINCH", pid)
      wide = read_frame(master)
      assert_equal 14, wide.scan(/task\d+/).size
      refute_includes wide, "n次"
      assert master.echo?, "keyboard mode was not restored on a single page"
      master.winsize = [6, 32]
      Process.kill("WINCH", pid)
      small = read_frame(master)
      assert_includes small, "1/14"
      assert_match(/^ta~02 +作業中/, small)
      refute_match(/\e\[[\d;]*m/, small)
      assert_equal 1, log("calls").size
    end
    assert raw.end_with?("\e[?7h\e[?1049l")
    assert File.zero?("#{@cwd}/my state/watch/#{THREAD}")
  end

  def put_paged_jobs
    at = Time.now.to_i
    jobs = 14.times.map { |i| job("task%02d" % i, "idle", summary: "確認" * 18, summary_at: at) }
    File.write("#{@dir}/jobs", JSON.generate(jobs))
  end

  def test_mouse_is_opt_in_and_uses_only_visible_buttons_on_the_footer
    put_paged_jobs
    terminal(14, 78, "NO_COLOR" => "1") do |master, _, first|
      assert_includes first, "1/3 p前 n次 m:クリックOFF"
      refute_match(/\e\[\?100[06]/, first)
      click = "\e[<0;11;14M\e[<0;11;14m"
      master.write(click)
      assert_nil IO.select([master], nil, nil, 0.05)
      master.write("\em") # A lone Escape must not eat the toggle.
      on = read_frame(master, mouse: true)
      assert_includes on, "1/3 (p前) [n次] m:クリックON"
      assert_includes on, "\e[?1006h\e[?1000h"
      master.write("\e[<0;11;13M\e[<0;10;14M\e[<0;16;14M\e[<0;6;14M")
      master.write("\e[<2;11;14M\e[<64;11;14M\e[<32;11;14M\e[<4;11;14M")
      master.write("\e[<0;bad;14m\e[<0;#{"9" * 128};14m")
      assert_nil IO.select([master], nil, nil, 0.1)

      master.write("\e[<0;1")
      assert_nil IO.select([master], nil, nil, 0.05)
      master.write("5;14M\e[<0;15;14")
      assert_includes read_frame(master, mouse: true), "2/3 [p前] [n次]"
      assert_nil IO.select([master], nil, nil, 0.6) # Delayed release, past the partial input timeout.
      master.write("m")
      assert_nil IO.select([master], nil, nil, 0.05)
      master.write(click)
      assert_includes read_frame(master, mouse: true), "3/3 [p前] (n次)"
      master.write("\e[<0;6;14M") # The short last page has its footer on row 12.
      assert_nil IO.select([master], nil, nil, 0.05)
      master.write("\e[<0;8;12M")
      assert_includes read_frame(master, mouse: true), "2/3"
      master.write("p")
      assert_includes read_frame(master, mouse: true), "1/3"
      master.write("m")
      off = read_frame(master)
      assert_includes off, "\e[?1000l\e[?1006l"
      assert_includes off, "m:クリックOFF"
      master.write(click + "n")
      assert_includes read_frame(master), "2/3 p前 n次 m:クリックOFF"
      assert_equal 1, log("calls").size
    end
  end

  def test_mouse_restores_the_terminal_across_resize_and_interrupt
    put_paged_jobs
    raw = terminal(14, 78, "NO_COLOR" => "1") do |master, pid, _|
      master.write("m")
      read_frame(master, mouse: true)

      master.write("\e[<0;10;")
      assert_nil IO.select([master], nil, nil, 0.05)
      master.winsize = [34, 78]
      Process.kill("WINCH", pid)
      single = read_frame(master)
      assert_includes single, "\e[?1000l\e[?1006l"
      refute_includes single, "クリック"
      assert master.echo?
      master.winsize = [6, 24]
      Process.kill("WINCH", pid)
      assert_includes read_frame(master, mouse: true), "1/14 (p) [n] m:ON +13"
      master.write("6M") # Discard reports that began before the resize.
      assert_nil IO.select([master], nil, nil, 0.05)
      master.write("\e[<0;10;6M")
      assert_includes read_frame(master, mouse: true), "2/14"
      master.write("\e[<0;")
      assert_nil IO.select([master], nil, nil, 0.6)
      master.write("p")
      assert_includes read_frame(master, mouse: true), "1/14"
      assert_equal 1, log("calls").size
      master.write("\e[<0;") # Interrupt even while waiting for the rest.
    end
    assert raw.end_with?("\e[?1000l\e[?1006l\e[?7h\e[?1049l")
    assert File.zero?("#{@cwd}/my state/watch/#{THREAD}")
  end

  def test_hidden_mouse_toggle_does_not_arm_clicks_on_resize
    jobs = 43.times.map { |i| job("t%02d" % i, "idle") }
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    terminal(6, 19) do |master, pid, _|
      4.times { master.write("n"); read_frame(master) }
      [19, 20, 21].each do |width|
        master.winsize = [6, width]
        Process.kill("WINCH", pid)
        assert_includes read_frame(master), "5/22 p/n +41"
        master.write("m")
        assert_nil IO.select([master], nil, nil, 0.05)
      end
      master.winsize = [6, 78]
      Process.kill("WINCH", pid)
      assert_includes read_frame(master), "5/22 p前 n次 m:クリックOFF"
      master.write("m")
      read_frame(master, mouse: true)
      master.winsize = [6, 21]
      Process.kill("WINCH", pid)
      assert_includes read_frame(master), "\e[?1000l\e[?1006l"
      master.winsize = [6, 78]
      Process.kill("WINCH", pid)
      assert_includes read_frame(master, mouse: true), "5/22 [p前] [n次] m:クリックON"
    end
    raw = terminal(6, 78, "TERM" => "dumb") do |master, _, first|
      refute_includes first, "m:"
      master.write("mn")
      assert_includes read_frame(master), "2/22"
    end
    refute_match(/\e\[\?100[06]/, raw)
  end

  def test_two_digit_page_and_hidden_counts_fit_a_narrow_footer
    jobs = 14.times.map { |i| job("t#{i}", "idle", summary: "確認中", summary_at: Time.now.to_i) }
    lines = WatchDisplay.new(6, 24).lines(JSON.parse(JSON.generate(jobs)), 60, page: 13)
    assert_equal "14/14 n次 p前 ほか 13件", lines.last
    display = WatchDisplay.new(6, 24)
    footer = display.lines(JSON.parse(JSON.generate(jobs)), 60, page: 13, mouse: true).last
    assert_equal "14/14 [p] (n) m:ON +13", footer
    assert_equal(-1, display.page_at(7, 6))
    assert_nil display.page_at(11, 6)
  end

  def test_one_wrapped_entry_needs_no_pager_even_at_three_rows
    jobs = [job("api", "working", summary: "確認" * 5, summary_at: Time.now.to_i)]
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    raw = terminal(3, 32)
    assert_includes raw, "担当 1件"
    assert_includes raw, "api"
    refute_match(/n次|ほか|…/, raw)
  end

  def test_page_keys_do_not_postpone_refresh_or_read_from_a_pipe
    put_paged_jobs
    text = start_view
    assert_includes text, "ほか"
    refute_match(/n次|m:|\e\[\?100[06]/, text)
    stop_view
    terminal(14, 78, {}, "3") do |master, _, _|
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      File.write("#{@dir}/jobs", "[]")
      assert_nil IO.select([master], nil, nil, 1.5)
      master.write("m")
      read_frame(master, mouse: true)
      master.write("\e[<0;11;14M")
      assert_includes read_frame(master, mouse: true), "2/3"
      master.write("n")
      assert_includes read_frame(master, mouse: true), "3/3"
      assert_equal 2, log("calls").size
      master.write("\e[<0;") # A partial report must not delay the fetch.
      refreshed = read_frame(master)
      assert_includes refreshed, "\e[?1000l\e[?1006l"
      assert_in_delta 3, Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, 1
      assert_includes refreshed, "担当 0件"
      refute_includes refreshed, "n次"
      assert_equal 3, log("calls").size
    end
  end

  def test_split_terminal_wraps_whole_graphemes_and_counts_hidden_jobs
    message = "か\u3099👩🏽‍💻e\u0301🇯🇵!" + "試験" * 30
    jobs = 11.times.map do |i|
      job("t#{i}", i < 5 ? "working" : "idle", i < 8, summary: message, summary_at: Time.now.to_i - 120)
    end
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    [[25, 48], [14, 32], [5, 28]].each do |rows, columns|
      raw = terminal(rows, columns)
      assert raw.valid_encoding?
      assert raw.end_with?("\e[?7h\e[?1049l")
      frame = raw.split("\e[?7l").last.split("\e[?7h").first.gsub(/\e\[\d+m/, "")
      lines = frame.lines(chomp: true)
      assert_equal rows, lines.size
      lines.each do |line|
        # These samples use two cells per Japanese glyph or emoji and one per Latin base.
        width = line.scan(/\X/).sum { |glyph| glyph[0].ascii_only? ? 1 : 2 }
        assert_operator width, :<, columns
      end
      shown = { 25 => 11, 14 => 5, 5 => 1 }.fetch(rows)
      assert_equal shown, lines.grep(/^t\d/).size
      assert_equal shown, lines.grep(/^ +[試験]+…$/).size
      assert_match(/か\u3099👩🏽‍💻e\u0301🇯🇵!試験$/, lines[3]) if columns == 32
      assert lines.last.end_with?("ほか #{jobs.size - shown}件") if shown < jobs.size
    end
  end

  def test_similar_names_and_important_details_survive_narrow_splits
    info = { summary: "確認を進めています", summary_at: Time.now.to_i - 130 }
    jobs = [job("coderex-watch-dev", "working", **info),
            job("coderex-name-dev", "blocked", **info, kind: "permission", first_turn: "waiting"),
            job("coderex-skills", "blocked", **info, kind: "question"),
            job("niao-disco-local", "blocked", **info, kind: "auth"),
            job("niao-disco-dev", "error", false, **info, exit_code: 127)]
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    [28, 32, 40, 48, 80].each do |width|
      raw = terminal(14, width)
      assert_includes raw, "\e[33m承認待ち\e[0m"
      assert_includes raw, "\e[31m異常終了\e[0m"
      rows = raw.split("\e[?7l").last.split("\e[?7h").first.gsub(/\e\[\d+m/, "").lines(chomp: true).drop(3)
      rows.reject! { |line| line.start_with?(" ") }
      assert_equal 5, rows.map { |row| row.split.first }.uniq.size, rows.join("\n")
      assert_match(/wat\S* +作業中 +2分 +確/, rows[0])
      assert_match(/nam\S* +承認待ち +2分 +仮/, rows[1])
      assert_match(/ski\S* +質問待ち +2分 +確/, rows[2])
      assert_match(/loc\S* +認証待ち +2分 +確/, rows[3])
      assert_match(/dev +異常終了 +2分 +exit=127/, rows[4])
      assert_includes rows[4], "確認" if width >= 40
      rows.each { |row| assert_operator row.size + row.count("^ -~"), :<, width }
    end
  end

  def test_abbreviations_stay_distinct_even_when_words_and_initials_overlap
    tasks = %w[coderex-watch-dev coderex-name-dev coderex-skills niao-disco-local niao-disco-dev
               coderex-watch coderex-name coderex-watch-pr coderex-name-pr niao-ui-local niao-ui-dev
               extra-runner1-dev extra-runner2-dev]
    jobs = tasks.map { |name| job(name, "working", summary: name, summary_at: Time.now.to_i) }
    jobs = JSON.parse(JSON.generate(jobs))
    [28, 32, 40, 48].each do |width|
      rows = WatchDisplay.new(jobs.size * 2 + 3, width).lines(jobs, 60).drop(3)
      rows.reject! { |line| line.start_with?(" ") }
      assert rows.any? { |row| row.split.first.include?("#") }, rows.join("\n")
      assert_equal jobs.size, rows.map { |row| row.split.first }.uniq.size, rows.join("\n")
      rows.each { |row| assert_operator row.size + row.count("^ -~"), :<, width }
    end
  end

  def test_color_is_limited_to_labels_and_reset_on_refresh_and_exit
    jobs = [job("api", "working", summary: "エラーを検証中", summary_at: Time.now.to_i),
            job("ci", "blocked"), job("db", "error"), job("ui", "idle"), job("ops", "closed", false)]
    File.write("#{@dir}/jobs", JSON.generate(jobs))
    raw = terminal(14, 40)
    { "作業中" => 36, "判断待ち" => 33, "エラー" => 31, "待機" => 2, "非稼働" => 2 }.each do |label, code|
      assert_includes raw, "\e[#{code}m#{label}\e[0m"
    end
    assert_includes raw, "エラーを検証中"
    assert raw.end_with?("\e[0m\e[?7h\e[0m\e[?7h\e[?1049l")
    File.write("#{@dir}/fail", "")
    failed = terminal(14, 40)
    assert_includes failed, "\e[31m取得失敗\e[0m"
    refute_match(/PRIVATE|0件/, failed)
  end

  def test_no_color_on_dumb_terminal_opt_out_or_pipe
    File.write("#{@dir}/jobs", JSON.generate([job("api", "working")]))
    @env["TERM"] = "xterm-256color"
    [terminal(14, 40, "NO_COLOR" => "1"), terminal(14, 40, "TERM" => "dumb"), start_view].each do |raw|
      assert_includes raw, "作業中"
      refute_match(/\e\[[\d;]*m/, raw)
    end
  end

  def test_rejects_invalid_or_unrelated_results
    ["PRIVATE", "{}", JSON.generate([job("other", "done", parent_thread: "PRIVATE")]),
     JSON.generate([job("\e]PRIVATE", "working")])].each do |raw|
      File.write("#{@dir}/jobs", raw)
      text = start_view
      assert_includes text, "取得失敗"
      refute_match(/PRIVATE|0件/, text)
      stop_view
    end
  end
end
