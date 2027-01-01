# frozen_string_literal: true

require "minitest/autorun"
require_relative "../done_backoff"

class DoneBackoffTest < Minitest::Test
  def test_intervals_are_measured_from_success_and_capped
    gate = DoneBackoff.new
    now = 10
    assert gate.ready?(now)
    [5, 10, 20, 40, 60, 60].each do |minutes|
      gate.sent(now)
      now += minutes * 60
      refute gate.ready?(now - 1)
      assert gate.ready?(now)
      assert gate.ready?(now + 1), "a failed enqueue must not advance the interval"
    end
    gate.reset
    assert gate.ready?(now)
    gate.sent(now)
    refute gate.ready?(now + 299)
    assert gate.ready?(now + 300)
  end
end
