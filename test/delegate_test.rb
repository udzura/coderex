# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "shellwords"
require "tmpdir"

class DelegateTest < Minitest::Test
  SCRIPT = File.expand_path("../skills/chief-of-staff/scripts/delegate.rb", __dir__)

  def test_milestone_uses_the_registered_launch_and_requires_a_real_summary
    Dir.mktmpdir("delegate") do |dir|
      env = { "HOME" => dir, "PATH" => dir, "LANG" => "en_US.UTF-8" }
      tool = File.join(dir, "worker's coderex")
      File.write(tool, <<~'SH')
        #!/bin/sh
        case "$1" in
          ls) echo '[]' ;;
          notify|status) printf '%s\0' "$@" ;;
          *) exit 1 ;;
        esac
      SH
      File.chmod(0o700, tool)
      out, err, result = Open3.capture3(env, RbConfig.ruby, "--disable-gems", SCRIPT, tool, "review", dir,
                                        stdin_data: "依頼本文", unsetenv_others: true, chdir: dir)
      assert result.success?, err
      args = out.split("\0")
      hint = args.fetch(args.index("--first-turn") + 1)
      prompt = args.last.lines
      commands, prose = prompt.partition { |line| line.start_with?(tool.shellescape + " ", "ruby ") }
      refute_includes prose.join, hint
      assert_equal 5, commands.size
      register, start, title, status, report = commands.map { |line| Shellwords.split(line) }
      assert_equal [tool, "register", "--first-turn", hint], register
      assert_equal ["start", "review"], start.last(2)
      assert_equal ["--defer", tool, hint], title.last(3)
      assert_equal [tool, "status", "--first-turn", hint], status.take(4)
      assert_equal [tool, "report", "--first-turn", hint, "-"], report

      # Copying the template alone must never record the example or the brief.
      [nil, "", "認証 API の修正を確認、回帰テストを実行中"].each do |summary|
        out, _, result = Open3.capture3(env.merge("milestone" => summary), "/bin/sh", "-c", commands[3],
                                        unsetenv_others: true, chdir: dir)
        if summary.to_s.empty?
          refute result.success?
          assert_empty out
        else
          assert result.success?
          assert_equal ["status", "--first-turn", hint, summary], out.split("\0")
        end
      end
    end
  end
end
