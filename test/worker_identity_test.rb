# frozen_string_literal: true

require_relative "commands_test"

class CommandsTest
  def test_worker_identity_uses_the_verified_launch_without_an_environment_block
    record = start_worker
    @env.update("REX_BLOCK" => nil, "CODEX_THREAD_ID" => CHILD)
    expected = { "task" => "review", "session_id" => SESSION, "block_id" => BLOCK }
    assert_equal expected, JSON.parse(cli("_worker_identity"))
    @env["REX_BLOCK"] = OTHER
    assert_equal expected, JSON.parse(cli("_worker_identity"))
    assert_empty cli("_worker_identity", OTHER, ok: false)
    reply(BLOCK, "program_resume_records", records: [record.merge(owner: { pid: 1 })])
    assert_empty cli("_worker_identity", ok: false)
    assert_empty log("queue")
  end
end
