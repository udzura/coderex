# frozen_string_literal: true

require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "shellwords"
require "socket"
require "tmpdir"
require "timeout"

class CommandsTest < Minitest::Test
  TOOL = File.expand_path("../coderex", __dir__)
  PARENT = "11111111-1111-7111-8111-111111111111"
  CHILD = "22222222-2222-7222-8222-222222222222"
  SESSION = "session:33333333-3333-7333-8333-333333333333"
  BLOCK = "block:44444444-4444-7444-8444-444444444444"
  OTHER = "block:55555555-5555-7555-8555-555555555555"

  def setup
    @dir = Dir.mktmpdir("coderex-cli")
    @workers = {}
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
        "events "*) exec /bin/sleep 60 ;;
        "block ls") test "$*" = "block ls -A -q --short=false" || exit 53; echo "$BLOCKS" ;;
        "block call")
          if test "$5" = program_status && test -e "$HOME/$4.stop" && test -e "$HOME/pause-exit"; then
            : > "$HOME/reaped"
            while test -e "$HOME/pause-exit"; do /bin/sleep 0.02; done
          fi
          if test "$5" = process && test -n "$EXIT_DURING_CHECK"; then
            /bin/cp "$EXIT_DURING_CHECK" "$CODEREX_STATE_DIR/$4.json"
          fi
          if test -f "$HOME/$4.$5"; then exec /bin/cat "$HOME/$4.$5"; fi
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
      if test "$1" != queue; then
        printf '%s\0' "$@" > "$HOME/$REX_BLOCK.argv"
        printf '{"child":{"pid":%s},"foreground":{"name":"codex","pid":%s}}' "$PPID" "$$" > "$HOME/$REX_BLOCK.process"
        while ! test -f "$HOME/$REX_BLOCK.stop"; do /bin/sleep 0.05; done
        exit 0
      fi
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
    @workers.keys.each { |block| stop_worker(block) }
    FileUtils.remove_entry(@dir)
  end

  def stop_worker(block)
    File.write(File.join(@dir, "#{block}.stop"), "")
    pid = @workers.delete(block)
    _, status = Timeout.timeout(5) { Process.wait2(pid) }
    assert status.success?, File.read(File.join(@dir, "#{block}.err"))
  end

  def job_path(block)
    File.join(@env.fetch("CODEREX_STATE_DIR"), "#{block}.json")
  end

  def state_snapshot
    dir = @env.fetch("CODEREX_STATE_DIR")
    Dir.glob("#{dir}/**/*", File::FNM_DOTMATCH).select { |f| File.file?(f) }.to_h do |file|
      [file, [File.binread(file), File.mtime(file)]]
    end
  end

  def reject_worker
    before = state_snapshot
    cli("register", ok: false)
    cli("report", "must not queue", ok: false)
    cli("status", "must not overwrite", ok: false)
    assert_equal before, state_snapshot
    assert_empty log("queue")
  end

  def reply(block, method, payload)
    file = File.join(@dir, "#{block}.#{method}")
    File.write(file + ".tmp", JSON.generate(payload))
    File.rename(file + ".tmp", file)
  end

  # Run the real supervisor with an isolated terminal process. The test
  # client keeps its daemon's original REX_BLOCK, just as a tool call would.
  def start_worker(block = BLOCK, parent: PARENT, thread: CHILD, command: ["codex"], ready: true, wrapped: false)
    reply(block, "program_resume_records", records: [])
    @workers[block] = Process.spawn(@env.merge("REX_BLOCK" => block), TOOL,
      "_child", SESSION, parent, "review", "--no-done", "--", *command,
      chdir: @cwd, unsetenv_others: true, err: File.join(@dir, "#{block}.err"))
    file = File.join(@dir, "#{block}.process")
    Timeout.timeout(5) { sleep 0.01 until File.size?(file) }
    owner = JSON.parse(File.read(file)).fetch("foreground")
    record = { program: "codex", chosen: true, trusted: true, owner: owner,
               command: ["codex", "resume", thread] }
    if wrapped
      # Rex 1.0.1 omits trusted for a Codex running under coderex.
      record = record.except(:trusted).merge(untrusted_reason: "wrapped", cwd: @cwd)
    end
    reply(block, "program_resume_records", records: [record]) if ready
    record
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

  # Use delegate's literal _child argv. The client still sees the daemon's
  # unrelated block, and no timer or event makes a resume record early.
  def first_worker
    delegate(TOOL, "first private prompt")
    run = log("run")
    @hint = run.fetch(run.index("--first-turn") + 1)
    reply(BLOCK, "program_resume_records", records: [])
    @workers[BLOCK] = Process.spawn(@env.merge("REX_BLOCK" => BLOCK), *run.drop(run.index("--") + 1),
      chdir: @cwd, unsetenv_others: true, err: File.join(@dir, "#{BLOCK}.err"))
    file = File.join(@dir, "#{BLOCK}.process")
    Timeout.timeout(5) { sleep 0.01 until File.size?(file) }
    @env["CODEX_THREAD_ID"] = CHILD
    { program: "codex", chosen: true, owner: JSON.parse(File.read(file)).fetch("foreground"),
      command: ["codex", "resume", CHILD], cwd: @cwd, untrusted_reason: "wrapped" }
  end

  def first_state
    JSON.parse(File.read(job_path(BLOCK)))
  end

  def first_socket
    File.join(@env["CODEREX_STATE_DIR"], "first-#{@hint}.sock")
  end

  def first_done(*records)
    reply(BLOCK, "program_status", records: [{ state: "done" }])
    reply(BLOCK, "program_resume_records", records: records)
  end

  def await_first(state)
    Timeout.timeout(6) { sleep 0.02 until first_state["first_turn"] == state }
    refute File.exist?(first_socket)
  end

  def defer_first(text = "first private report")
    record = first_worker
    assert_includes cli("register", "--first-turn", @hint), "pending"
    assert_includes cli("report", "--first-turn", @hint, "-", stdin: text), "pending"
    record
  end

  def test_first_turn_reconciles_missed_events_and_queues_one_full_message
    text = "あ" * 5461 + "!"
    record = defer_first(text)
    assert_equal 0o600, File.stat(first_socket).mode & 0o777
    assert_nil first_state["child_thread"]
    assert_empty log("queue")
    cli("report", "--first-turn", @hint, "duplicate", ok: false)
    @env["CODEX_THREAD_ID"] = PARENT
    cli("send", BLOCK, "too soon", ok: false)
    first_done
    Timeout.timeout(5) { sleep 0.02 until first_state["state"] == "done" }
    assert_empty log("queue")
    assert_nil first_state["child_thread"]
    first_done(record)
    await_first("queued")
    assert_equal [CHILD, true, false], first_state.values_at("child_thread", "wrapped", "notify_done")
    cli("send", BLOCK, "next turn")
    @env["CODEX_THREAD_ID"] = CHILD
    cli("report", "--first-turn", @hint, "old launch", ok: false)
    cli("report", "second reply")
    stop_worker(BLOCK)
    assert_equal [PARENT, CHILD, PARENT], log("queue").each_slice(2).map(&:first)
    assert_equal [BLOCK, text], JSON.parse(log("queue")[1].lines.last).values_at("block_id", "text")
    assert_equal "second reply", JSON.parse(log("queue").last.lines.last).fetch("text")
    state_snapshot.each_value { |raw, _| refute_match(/first private prompt|ああ|second reply/, raw.force_encoding("UTF-8")) }
    assert_empty Dir.glob(File.join(@env["CODEREX_STATE_DIR"], "threads", CHILD, "*"))
  end

  def test_first_turn_register_only_and_event_stream_eof
    rex = File.join(@dir, "rex")
    File.write(rex, File.read(rex).sub("exec /bin/sleep 60", "exit 0"))
    record = first_worker
    cli("report", "--first-turn", @hint, "before register", ok: false)
    cli("register", "--first-turn", @hint)
    first_done(record)
    await_first("registered")
    assert_equal CHILD, first_state["child_thread"]
    assert_empty log("queue")
  end

  def test_first_turn_rejects_foreign_clients_partial_and_oversized_frames
    record = first_worker
    @env["CODEX_THREAD_ID"] = PARENT
    cli("register", "--first-turn", @hint, ok: false)
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register", "--first-turn", PARENT, ok: false)
    dir = @env["CODEREX_STATE_DIR"]
    @env["CODEREX_STATE_DIR"] = @dir
    cli("register", "--first-turn", @hint, ok: false)
    @env["CODEREX_STATE_DIR"] = dir
    # A connected writer that doesn't finish a frame must not block the child.
    socket = Dir.chdir(dir) { UNIXSocket.new(File.basename(first_socket)) }
    socket.write(CHILD + "partial")
    Timeout.timeout(4) { cli("register", "--first-turn", @hint) }
    socket.close
    @env["CODEX_THREAD_ID"] = "77777777-7777-7777-8777-777777777777"
    cli("register", "--first-turn", @hint, ok: false)
    cli("report", "--first-turn", @hint, "foreign", ok: false)
    @env["CODEX_THREAD_ID"] = CHILD
    ["", " ", "x\0y", "x" * 16385].each do |text|
      cli("report", "--first-turn", @hint, "-", stdin: text, ok: false)
    end
    cli("report", "--first-turn", @hint, "one")
    first_done(record)
    await_first("queued")
    assert_equal [PARENT], log("queue").each_slice(2).map(&:first)
    assert_equal "one", JSON.parse(log("queue").last.lines.last)["text"]
  end

  def test_first_turn_fails_closed_on_ambiguous_selection_even_if_corrected
    record = defer_first
    first_done(record, record)
    await_first("failed")
    first_done(record)
    stop_worker(BLOCK)
    assert_nil first_state["child_thread"]
    assert_empty log("queue")
  end

  def test_first_turn_rejects_another_conversation
    record = defer_first
    cli("status", "--first-turn", @hint, "unverified")
    first_done(record.merge(command: ["codex", "resume", "77777777-7777-7777-8777-777777777777"]))
    await_first("failed")
    refute first_state.key?("summary")
    refute first_state.key?("summary_at")
    assert_nil first_state["child_thread"]
    assert_empty log("queue")
  end

  def test_first_turn_does_not_bind_another_live_launch
    record = defer_first
    start_worker(OTHER, wrapped: true)
    other = File.join(@env["CODEREX_STATE_DIR"], "threads", CHILD, OTHER)
    Timeout.timeout(4) { sleep 0.02 until File.size?(other) }
    first_done(record)
    await_first("failed")
    assert_nil first_state["child_thread"]
    assert_nil JSON.parse(File.read(job_path(OTHER)))["child_thread"]
    assert_empty log("queue")
  end

  def test_first_turn_cannot_be_overtaken_by_synchronous_registration_or_send
    record = defer_first.except(:untrusted_reason).merge(trusted: true)
    reply(BLOCK, "program_resume_records", records: [record])
    route = File.join(@env["CODEREX_STATE_DIR"], "threads", CHILD, BLOCK)
    Timeout.timeout(5) { sleep 0.02 until File.size?(route) }
    cli("register", ok: false)
    cli("report", "synchronous duplicate", ok: false)
    @env["CODEX_THREAD_ID"] = PARENT
    cli("send", BLOCK, "premature", ok: false)
    assert_nil first_state["child_thread"]
    assert_empty log("queue")
    first_done(record)
    await_first("queued")
    assert_equal [PARENT], log("queue").each_slice(2).map(&:first)
  end

  def test_first_turn_abandons_report_on_exit
    record = defer_first
    cli("status", "--first-turn", @hint, "unfinished")
    stop_worker(BLOCK)
    refute first_state.key?("summary")
    refute first_state.key?("summary_at")
    first_done(record)
    await_first("failed")
    assert_nil first_state["child_thread"]
    cli("report", "--first-turn", @hint, "stale", ok: false)
    assert_empty log("queue")
  end

  def test_first_turn_processes_split_and_duplicate_rex_events
    rex = File.join(@dir, "rex")
    stream = <<~'SH'
      printf '{"payload":'
      while ! test -f "$HOME/event"; do /bin/sleep 0.02; done
      /bin/cat "$HOME/event"
      exec /bin/sleep 60
    SH
    File.write(rex, File.read(rex).sub("exec /bin/sleep 60", stream.strip))
    record = defer_first
    first_done(record)
    payload = { block_id: BLOCK, name: "program_resume_changed", payload: { reason: "report" } }
    line = JSON.generate(payload: { event: { type: "block_event", payload: payload } })
    File.write(File.join(@dir, "event"), line.delete_prefix('{"payload":') + "\n" + line + "\n")
    await_first("queued")
    stop_worker(BLOCK)
    assert_equal [PARENT], log("queue").each_slice(2).map(&:first)
  end

  def test_first_turn_rejects_explicit_distrust
    record = defer_first
    first_done(record.merge(trusted: false))
    await_first("failed")
    assert_nil first_state["child_thread"]
    assert_empty log("queue")
  end

  def test_first_turn_checks_launch_again_after_rex_calls
    @env["EXIT_DURING_CHECK"] = File.join(@dir, "replacement")
    record = defer_first
    replaced = first_state.merge("parent_thread" => "77777777-7777-7777-8777-777777777777")
    File.write(@env["EXIT_DURING_CHECK"], JSON.generate(replaced))
    cli("status", "--first-turn", @hint, "wrong launch", ok: false)
    refute first_state.key?("summary")
    first_done(record)
    Timeout.timeout(5) { sleep 0.02 while File.exist?(first_socket) }
    stop_worker(BLOCK)
    assert_nil first_state["child_thread"]
    assert_empty log("queue")
  end

  def test_first_turn_reaps_child_while_verifying
    rex = File.join(@dir, "rex")
    hook = <<~'SH'
      if test "$5" = process; then
        : > "$HOME/$4.stop"
        /bin/sleep 0.2
      fi
    SH
    File.write(rex, File.read(rex).sub('"block call")', '"block call")' + "\n" + hook))
    record = defer_first
    first_done(record)
    await_first("failed")
    stop_worker(BLOCK)
    assert_nil first_state["child_thread"]
    assert_empty log("queue")
  end

  def test_first_turn_does_not_retry_queue_failure
    record = defer_first
    stub("codex", "echo attempt >> \"$HOME/attempts\"\nexit 1")
    first_done(record)
    await_first("failed")
    stop_worker(BLOCK)
    assert_equal ["attempt"], File.readlines(File.join(@dir, "attempts"), chomp: true)
    assert_empty log("queue")
  end

  def test_chief_delegates_one_literal_worker_prompt
    tool = File.join(@dir, "bin with spaces", "coderex")
    Dir.mkdir(File.dirname(tool))
    File.symlink(TOOL, tool)
    brief = "レビューのみ\n$(touch unexpected) 'quoted' $HOME"
    assert_equal BLOCK, delegate(tool, brief).strip
    args = log("run")
    assert_equal @cwd, args.fetch(args.index("--cwd") + 1)
    hint = args.fetch(args.index("--first-turn") + 1)
    assert_equal ["review", "--first-turn", hint, "--no-done", "--", "codex"], args.last(7).first(6)
    refute JSON.parse(cli("ls", "--json")).first.fetch("notify_done")
    prompt = args.last
    assert_includes prompt, "$coderex-worker"
    assert_includes prompt, brief
    assert_equal [tool, "register", "--first-turn", hint], Shellwords.split(prompt.lines.grep(/ register --/).fetch(0))
    assert_equal [tool, "report", "--first-turn", hint, "-"], Shellwords.split(prompt.lines.grep(/ report --/).fetch(0))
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
    start_worker(command: ["codex", "resume", CHILD])
    @env["CODEX_THREAD_ID"] = CHILD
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
    start_worker(command: ["codex", "a private prompt"])
    @env["CODEX_THREAD_ID"] = CHILD
    cli("report", "a private report")
    reply(BLOCK, "program_resume_records", records: [])
    @env["CODEX_THREAD_ID"] = PARENT
    cli("send", "review", "an additional request")
    assert_equal [CHILD, "an additional request"], log("queue").last(2)
    row = JSON.parse(cli("ls", "--json")).first
    assert_equal CHILD, row["child_thread"]
    record = Dir[File.join(@env["CODEREX_STATE_DIR"], "*.json")].fetch(0)
    assert_equal 0o600, File.stat(record).mode & 0o777
    refute_match(/private prompt|private report|additional request/, File.read(record))
    stop_worker(BLOCK)
    @env.update("BLOCKS" => '', "NEW_BLOCK" => OTHER)
    cli("resume", "review")
    assert_equal ["codex", "resume", CHILD], log("run").last(3)
  end

  def test_register_binds_the_child_without_queueing_a_message
    start_worker(command: ["codex", "private prompt"])
    @env["CODEX_THREAD_ID"] = CHILD
    2.times { assert_empty cli("register") }
    assert_empty log("queue")
    @env["CODEX_THREAD_ID"] = PARENT
    assert_equal CHILD, JSON.parse(cli("ls", "--json")).first.fetch("child_thread")
    cli("send", BLOCK, "follow up")
    assert_equal [CHILD, "follow up"], log("queue")
  end

  def test_shared_daemon_routes_nested_workers_by_conversation_even_with_the_same_name
    nested = "77777777-7777-7777-8777-777777777777"
    start_worker
    start_worker(OTHER, parent: CHILD, thread: nested)
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    @env["CODEX_THREAD_ID"] = PARENT
    seed # The launcher can return after the supervisor has registered.
    cli("send", BLOCK, "parent to child")
    @env["CODEX_THREAD_ID"] = CHILD
    cli("send", OTHER, "child to grandchild")
    cli("report", "child to parent")
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => nested)
    cli("register")
    cli("report", "grandchild to child")
    queue = log("queue")
    assert_equal [CHILD, "parent to child", nested, "child to grandchild"], queue.shift(4)
    assert_equal [PARENT, CHILD], queue.each_slice(2).map(&:first)
    assert_equal [[BLOCK, "child to parent"], [OTHER, "grandchild to child"]],
                 queue.each_slice(2).map { |_, msg| JSON.parse(msg.lines.last).values_at("block_id", "text") }
    state_snapshot.each_value { |raw, _| refute_match(/grandchild|child to parent|parent to child/, raw) }
  end

  def test_resume_publishes_only_the_new_block_without_replaying_the_request
    start_worker(command: ["codex", "private first assignment"])
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    before = state_snapshot
    stop_worker(BLOCK)
    @env["CODEX_THREAD_ID"] = PARENT
    @env["NEW_BLOCK"] = OTHER
    cli("resume", BLOCK)
    args = log("run")
    command = args.drop(args.rindex("--") + 1)
    assert_equal ["codex", "resume", CHILD], command
    refute_includes args, "private first assignment"
    # A stale hint left by a terminated supervisor is not a candidate.
    before.each { |file, (data, _)| File.binwrite(file, data) unless File.exist?(file) }
    start_worker(OTHER, command: command)
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD)
    cli("report", "after resume")
    cli("register")
    cli("report", "still resumed")
    assert_equal ["resume", CHILD], log("#{OTHER}.argv")
    assert_equal [PARENT, PARENT], log("queue").each_slice(2).map(&:first)
    log("queue").each_slice(2) { |_, msg| assert_equal OTHER, JSON.parse(msg.lines.last)["block_id"] }
    assert_equal 0, JSON.parse(File.read(job_path(BLOCK)))["exit_code"]
  end

  def test_wrapped_codex_registers_and_reports_after_launch_and_resume
    start_worker(wrapped: true, command: ["codex", "private request"])
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    assert_empty log("queue")
    cli("report", "first")
    @env["CODEX_THREAD_ID"] = PARENT
    cli("send", BLOCK, "follow up")
    stop_worker(BLOCK)
    @env["NEW_BLOCK"] = OTHER
    cli("resume", BLOCK)
    args = log("run")
    command = args.drop(args.rindex("--") + 1)
    assert_equal ["codex", "resume", CHILD], command
    start_worker(OTHER, wrapped: true, command: command)
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    cli("report", "resumed")
    queue = log("queue")
    assert_equal [PARENT, CHILD, PARENT], queue.each_slice(2).map(&:first)
    assert_equal "follow up", queue[3]
    assert_equal [BLOCK, "first"], JSON.parse(queue[1].lines.last).values_at("block_id", "text")
    assert_equal [OTHER, "resumed"], JSON.parse(queue[5].lines.last).values_at("block_id", "text")
    state_snapshot.each_value { |raw, _| refute_match(/private request|follow up|resumed/, raw) }
  end

  def test_wrapped_launch_needs_confirmation_from_the_selected_conversation
    start_worker(wrapped: true)
    Timeout.timeout(5) { sleep 0.02 until JSON.parse(File.read(job_path(BLOCK)))["state"] == "working" }
    before = state_snapshot
    assert_nil JSON.parse(File.read(job_path(BLOCK)))["child_thread"]
    cli("send", BLOCK, "premature", ok: false)
    @env["CODEX_THREAD_ID"] = "77777777-7777-7777-8777-777777777777"
    reject_worker
    assert_equal before, state_snapshot
    @env["CODEX_THREAD_ID"] = CHILD
    cli("report", "verified without a prior register")
    assert_equal CHILD, JSON.parse(File.read(job_path(BLOCK)))["child_thread"]
    assert_equal PARENT, log("queue").first
  end

  def test_an_unlocked_copy_is_not_proof_of_a_wrapped_launch
    start_worker(wrapped: true)
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    route = File.join(@env.fetch("CODEREX_STATE_DIR"), "threads", CHILD, BLOCK)
    FileUtils.cp(route, route + ".copy")
    File.rename(route + ".copy", route)
    reject_worker
    @env["CODEX_THREAD_ID"] = PARENT
    cli("send", BLOCK, "must not queue", ok: false)
    assert_empty log("queue")
  end

  def test_wrapped_record_after_child_reaped_but_before_supervisor_exit
    start_worker(wrapped: true)
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    pause = File.join(@dir, "pause-exit")
    File.write(pause, "")
    File.write(File.join(@dir, "#{BLOCK}.stop"), "")
    begin
      Timeout.timeout(5) { sleep 0.02 until File.exist?(File.join(@dir, "reaped")) }
      job = JSON.parse(File.read(job_path(BLOCK)))
      assert_nil job["exit_code"]
      assert_raises(Errno::ESRCH) { Process.getpgid(job["codex_pid"]) }
      reject_worker
      @env["CODEX_THREAD_ID"] = PARENT
      cli("send", BLOCK, "must not queue", ok: false)
      assert_empty log("queue")
    ensure
      File.delete(pause)
    end
  end

  def test_wrapped_resume_must_match_the_launched_conversation
    start_worker(wrapped: true, command: ["codex", "resume", CHILD],
                 thread: "77777777-7777-7777-8777-777777777777")
    @env["CODEX_THREAD_ID"] = CHILD
    Timeout.timeout(5) { sleep 0.02 until JSON.parse(File.read(job_path(BLOCK)))["state"] == "working" }
    reject_worker
    assert_equal CHILD, JSON.parse(File.read(job_path(BLOCK)))["child_thread"]
  end

  def test_wrapped_record_needs_live_owner_provenance_and_matching_directory
    record = start_worker(wrapped: true)
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    job = JSON.parse(File.read(job_path(BLOCK)))
    assert_equal record[:owner]["pid"], job["codex_pid"]
    refute_equal job["supervisor_pid"], job["codex_pid"]
    [
      [], [record.merge(trusted: false)], [record.merge(trusted: nil)], [record.merge(trusted: true)],
      [record.merge(untrusted_reason: "no_rule")], [record.except(:untrusted_reason)],
      [record.merge(source: "detected")], [record.merge(source: "unknown")],
      [record.except(:owner)], [record.merge(owner: { name: "codex" })],
      [record.merge(owner: { pid: job["codex_pid"] })],
      [record.merge(owner: { name: "codex", pid: job["supervisor_pid"] })],
      [record.merge(owner: { name: "codex", pid: Process.pid })],
      [record.merge(owner: { name: "other", pid: job["codex_pid"] })],
      [record.except(:cwd)], [record.merge(cwd: @dir)], [record.merge(cwd: ".")],
      [record.except(:chosen)], [record.except(:command)], [record.except(:program)],
      [record.merge(chosen: false)], [record, record],
      [record.merge(reported_command: ["codex", "resume", PARENT])],
      [record.merge(command: ["codex", "resume", CHILD, "--unexpected"])],
      [record.merge(command: ["codex", "resume", PARENT])]
    ].each do |records|
      reply(BLOCK, "program_resume_records", records: records)
      reject_worker
      @env["CODEX_THREAD_ID"] = PARENT
      before = state_snapshot
      cli("send", BLOCK, "must not queue", ok: false)
      assert_equal before, state_snapshot
      @env["CODEX_THREAD_ID"] = CHILD
      assert_empty log("queue")
    end
  end

  def test_two_live_launches_of_one_thread_are_ambiguous_even_with_an_exact_environment_block
    start_worker
    start_worker(OTHER, parent: "77777777-7777-7777-8777-777777777777")
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD)
    Timeout.timeout(5) do
      sleep 0.02 until [BLOCK, OTHER].all? do |b|
        JSON.parse(File.read(job_path(b))).values_at("child_thread", "state") == [CHILD, "working"]
      end
    end
    reject_worker
  end

  def test_resume_ignores_only_a_dead_supervisor_with_an_unlocked_hint
    start_worker(wrapped: true)
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    before = state_snapshot
    stop_worker(BLOCK)
    # Simulate a crash: the terminal remains open and no exit was recorded.
    before.each { |file, (data, _)| File.binwrite(file, data) }
    reply(BLOCK, "process", child: { pid: 1, name: "zsh" })
    old = state_snapshot
    @env.update("CODEX_THREAD_ID" => PARENT, "NEW_BLOCK" => OTHER)
    cli("resume", BLOCK)
    args = log("run")
    command = args.drop(args.rindex("--") + 1)
    assert_equal ["codex", "resume", CHILD], command
    start_worker(OTHER, command: command, wrapped: true)
    @env.update("CODEX_THREAD_ID" => CHILD, "REX_BLOCK" => BLOCK)
    hint = File.join(@env["CODEREX_STATE_DIR"], "threads", CHILD, BLOCK)
    # The supervisor publishes its route just before recording the first
    # status. Let that independent write finish before comparing snapshots.
    Timeout.timeout(5) do
      sleep 0.02 until File.exist?(File.join(File.dirname(hint), OTHER)) &&
                       JSON.parse(File.read(job_path(OTHER)))["state"] == "working"
    end
    File.open(hint) do |held|
      held.flock(File::LOCK_EX)
      reject_worker
    end
    cli("report", "resumed after crash")
    assert_equal [PARENT], log("queue").each_slice(2).map(&:first)
    assert_equal OTHER, JSON.parse(log("queue").last.lines.last)["block_id"]
    old.each { |file, data| assert_equal data, state_snapshot.fetch(file) }
  end

  def test_stale_launch_with_an_open_rex_block_cannot_reregister
    start_worker
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    before = state_snapshot
    stop_worker(BLOCK)
    before.each { |file, (data, _)| File.binwrite(file, data) }
    reply(BLOCK, "process", child: { pid: 1, name: "zsh" })
    reject_worker
  end

  def test_no_search_of_unrelated_registrations_when_the_daemon_block_is_wrong
    start_worker
    File.write(job_path(OTHER), "unrelated job with corrupt metadata")
    @env.update("REX_BLOCK" => OTHER, "CODEX_THREAD_ID" => CHILD)
    cli("register")
    cli("report", "only this conversation")
    assert_equal PARENT, log("queue").first
    assert_equal BLOCK, JSON.parse(log("queue").last.lines.last).fetch("block_id")
    Dir.glob(File.join(@env.fetch("CODEREX_STATE_DIR"), "threads", CHILD, "*")).each do |file|
      assert_equal 0o600, File.stat(file).mode & 0o777
    end
  end

  def test_recheck_the_live_selection_and_supervisor_for_every_report
    valid = start_worker
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    [
      [], [valid.merge(chosen: false)], [valid.except(:trusted)], [valid.merge(trusted: false)],
      [valid.merge(untrusted_reason: "wrapped")], [valid, valid], [valid, valid.merge(program: "other")],
      [valid.merge(owner: { pid: 1 })], [valid.merge(command: ["codex", "resume", PARENT])],
      [valid.merge(command: ["codex", "resume", "77777777-7777-7777-8777-777777777777"])],
      [valid.merge(command: ["codex", "resume", nil])], [valid.merge(command: "not an argv")]
    ].each do |records|
      reply(BLOCK, "program_resume_records", records: records)
      reject_worker
    end
    reply(BLOCK, "program_resume_records", records: [valid])
    @env["BLOCKS"] = OTHER
    reject_worker
    @env["BLOCKS"] = BLOCK
    reply(BLOCK, "process", child: { pid: 999 })
    reject_worker
    reply(BLOCK, "process", {})
    reject_worker
  end

  def test_changed_registration_and_another_state_directory_cannot_redirect_a_worker
    start_worker
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    file = job_path(BLOCK)
    job = JSON.parse(File.read(file))
    [{ parent_thread: CHILD }, { parent_thread: "77777777-7777-7777-8777-777777777777" },
     { child_thread: nil }, { program: "sh" }, { supervisor_pid: nil }, { codex_pid: nil },
     { exit_code: 0 }, { block_id: OTHER }].each do |changes|
      File.write(file, JSON.generate(job.merge(changes.transform_keys(&:to_s))))
      reject_worker
    end
    File.write(file, JSON.generate(job))
    copy = File.join(@dir, "another-state")
    FileUtils.cp_r(@env.fetch("CODEREX_STATE_DIR"), copy)
    @env["CODEREX_STATE_DIR"] = copy
    reject_worker
  end

  def test_missing_selection_cannot_bind_even_when_the_environment_block_matches
    start_worker(ready: false)
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD)
    Timeout.timeout(5) { sleep 0.02 until JSON.parse(File.read(job_path(BLOCK)))["state"] == "working" }
    reject_worker
    assert_nil JSON.parse(File.read(job_path(BLOCK)))["child_thread"]
  end

  def test_delayed_selection_after_untrusted_initial_snapshot
    valid = start_worker(ready: false)
    @env["CODEX_THREAD_ID"] = CHILD
    reply(BLOCK, "program_resume_records", records: [valid.except(:trusted)])
    Timeout.timeout(5) { sleep 0.02 until JSON.parse(File.read(job_path(BLOCK)))["state"] == "working" }
    assert_nil JSON.parse(File.read(job_path(BLOCK)))["child_thread"]
    reply(BLOCK, "program_resume_records", records: [valid])
    cli("register")
    assert_equal CHILD, JSON.parse(File.read(job_path(BLOCK)))["child_thread"]
    assert_empty log("queue")
  end

  def test_exit_during_verification_prevents_delivery
    start_worker
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    job = JSON.parse(File.read(job_path(BLOCK)))
    finished = JSON.generate(job.merge("exit_code" => 0))
    @env["EXIT_DURING_CHECK"] = File.join(@dir, "finished")
    File.write(@env["EXIT_DURING_CHECK"], finished)
    cli("report", "late result", ok: false)
    assert_equal finished, File.read(job_path(BLOCK))
    assert_empty log("queue")
  end

  def test_daemon_pointing_at_a_plain_command_cannot_route_a_codex_report_through_it
    cli("notify", "shell", "--", "sh")
    start_worker(OTHER)
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD)
    cli("report", "worker only")
    assert_equal PARENT, log("queue").first
    assert_equal OTHER, JSON.parse(log("queue").last.lines.last).fetch("block_id")
  end

  def test_a_plain_command_hint_is_insufficient_outside_the_supervised_process_group
    cli("notify", "shell", "--", "sh")
    file = job_path(BLOCK)
    before = JSON.generate(JSON.parse(File.read(file)).merge("supervisor_pid" => Process.pid))
    File.write(file, before)
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD,
                "CODEREX_COMMAND_LAUNCH" => "#{BLOCK}/#{CHILD}",
                "PROCESS" => JSON.generate(child: { pid: Process.pid }))
    [CHILD, nil].each do |id|
      env = @env.merge("CODEX_THREAD_ID" => id)
      _, err, status = Open3.capture3(env, TOOL, "report", "foreign report", pgroup: true,
                                     unsetenv_others: true, chdir: @dir)
      refute status.success?
      assert_includes err, "not in the supervised command group"
    end
    assert_equal before, File.read(file)
    assert_empty log("queue")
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
    start_worker(command: ["codex", "resume", CHILD])
    stub("codex", "exit 1\n")
    cli("send", BLOCK, "question", ok: false)
    record = File.join(@env["CODEREX_STATE_DIR"], "#{BLOCK}.json")
    refute JSON.parse(File.read(record)).key?("pending_sends")
    @env.update("REX_BLOCK" => BLOCK, "CODEX_THREAD_ID" => CHILD)
    cli("register")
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
