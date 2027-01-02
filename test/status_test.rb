# frozen_string_literal: true

require_relative "commands_test"

class CommandsTest
  def test_status_updates_only_the_bound_job_and_stays_with_its_block
    rex = File.join(@dir, "rex")
    File.write(rex, File.read(rex).sub("exec /bin/sleep 60", "exit 0"))
    start_worker(wrapped: true)
    @env["CODEX_THREAD_ID"] = CHILD
    Timeout.timeout(5) { sleep 0.02 until first_state["state"] == "working" }
    cli("status", "not registered", ok: false)
    assert_nil first_state["child_thread"]
    cli("register")
    before = first_state
    assert_empty cli("status", "調査を開始")
    assert_equal "調査を開始", first_state["summary"]
    text = "確認" * 50
    started = Time.now.to_i
    assert_empty cli("status", text)
    saved = first_state
    assert_equal before.except("updated_at"), saved.except("updated_at", "summary", "summary_at")
    assert_equal text, saved["summary"]
    assert_includes started..Time.now.to_i, saved["summary_at"]
    assert_equal 0o600, File.stat(job_path(BLOCK)).mode & 0o777
    reply(BLOCK, "program_status", records: [{ state: "idle" }])
    Timeout.timeout(6) { sleep 0.02 until first_state["state"] == "idle" }
    assert_equal saved.values_at("summary", "summary_at"), first_state.values_at("summary", "summary_at")
    stop_worker(BLOCK)
    @env.update("CODEX_THREAD_ID" => PARENT, "NEW_BLOCK" => OTHER)
    old = JSON.parse(cli("ls", "--json")).first
    assert_equal saved.values_at("summary", "summary_at"), old.values_at("summary", "summary_at")
    cli("resume", BLOCK)
    resumed = JSON.parse(File.read(job_path(OTHER)))
    assert_equal CHILD, resumed["child_thread"]
    refute resumed.key?("summary")
    refute resumed.key?("summary_at")
    assert_empty log("queue")
  end

  def test_status_rejects_invalid_text_without_echoing_or_overwriting
    start_worker
    @env["CODEX_THREAD_ID"] = CHILD
    cli("register")
    cli("status", "集計中")
    before = state_snapshot
    ["", " 　", "\t", "\r", "\n", "\e[31m", "\u007f", "\u009b", "\u200b", "\u202e",
     "\u2028", "\u2029", "\xff".b, "界" * 101].each do |bad|
      value = bad.empty? || bad == " 　" ? bad : "private-".b + bad.b
      out, err, status = Open3.capture3(@env, TOOL, "status", value, unsetenv_others: true, chdir: @dir)
      refute status.success?
      assert_empty out
      refute_includes err, "private-"
    end
    cli("status", "界" * 101, ok: false)
    cli("status", BLOCK, "other", ok: false)
    cli("status", "--first-turn", ok: false)
    assert_equal before, state_snapshot
    assert_empty log("queue")
  end

  def test_first_status_is_provisional_and_cannot_register_or_notify
    record = first_worker
    args = ["status", "--first-turn", @hint]
    cli(*args, "before register", ok: false)
    cli("register", "--first-turn", @hint)
    cli("status", "--first-turn", OTHER.delete_prefix("block:"), "other launch", ok: false)
    @env["CODEX_THREAD_ID"] = OTHER.delete_prefix("block:")
    cli(*args, "other thread", ok: false)
    @env["CODEX_THREAD_ID"] = CHILD
    refute first_state.key?("summary")
    assert_includes cli(*args, "initial"), "pending"
    assert_equal "initial", first_state["summary"]
    assert_includes cli(*args, "調査中"), "pending"
    @env["CODEX_THREAD_ID"] = PARENT
    job = JSON.parse(cli("ls", "--json")).first
    assert_equal ["waiting", nil, "調査中"], job.values_at("first_turn", "child_thread", "summary")
    assert_kind_of Integer, job["summary_at"]
    cli("send", BLOCK, "too early", ok: false)
    first_done(record)
    await_first("registered")
    assert_equal job.values_at("summary", "summary_at"), first_state.values_at("summary", "summary_at")
    @env["CODEX_THREAD_ID"] = CHILD
    cli(*args, "stale", ok: false)
    cli("status", "次の確認")
    assert_equal "次の確認", first_state["summary"]
    assert_empty log("queue")
  end

  def test_first_status_validates_the_frame_and_the_supervised_launch
    first_worker
    cli("register", "--first-turn", @hint)
    ["", "bad\nline", "\xff".b, "x" * 101].each do |bad|
      Dir.chdir(@env["CODEREX_STATE_DIR"]) do
        UNIXSocket.open(File.basename(first_socket)) do |socket|
          socket.write("S" + CHILD + bad + "\0")
          assert_empty Timeout.timeout(3) { socket.read }
        end
      end
    end
    reply(BLOCK, "process", child: { pid: 1 })
    cli("status", "--first-turn", @hint, "wrong supervisor", ok: false)
    refute first_state.key?("summary")
    assert_nil first_state["child_thread"]
    assert_empty log("queue")
  end

  def test_ls_hides_unconfirmed_status_after_supervisor_loss
    seed
    job = first_state.merge("summary" => "unverified", "summary_at" => 123)
    @env["BLOCKS"] = ""
    { "waiting" => "failed", "sending" => "unknown" }.each do |state, result|
      File.write(job_path(BLOCK), JSON.generate(job.merge("first_turn" => state)))
      listed = JSON.parse(cli("ls", "--json")).first
      assert_equal result, listed["first_turn"]
      refute listed.key?("summary")
      refute listed.key?("summary_at")
    end
  end
end
