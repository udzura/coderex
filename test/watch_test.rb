# frozen_string_literal: true

require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "timeout"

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
        assert_includes %w[CODEX_THREAD_ID CODEREX_STATE_DIR REX_BIN_DIR], key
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
    launch { assert_includes reject_launch, "already" }
    assert_includes screen, "60秒"
    assert_equal [[%w[ls --json], @cwd, [THREAD, VIEW, "#{@cwd}/my state", @dir]]], log("calls")
    assert_includes reject_launch, "already"
    assert_equal 1, log.count { |args| args.first == "run" }
    assert_equal [["window", "rename", "-s", SESSION, WINDOW, "coderex-watch"]],
                 log.reject { |args| %w[block session run].include?(args.first) }
    refute_includes log.flatten, "PRIVATE"
    stop_view
    File.truncate("#{@dir}/rex.log", 0)
    launch("15")
    assert_includes screen, "15秒"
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
    assert_match(/判断待ち 承認 0%.*tests/, text)
    assert_match(/作業中 30%.*api \(333333\).*2分前/, text)
    assert_match(/待機.*api \(222222\)/, text)
    assert_match(/非稼働 エラー exit=7.*build/, text)
    refute_match(/PRIVATE|exit=0|exit=31|#{THREAD}/, text)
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
