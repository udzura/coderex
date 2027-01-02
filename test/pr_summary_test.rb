# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"

class PrSummaryTest < Minitest::Test
  SCRIPT = File.expand_path("../skills/coderex-daily-report/scripts/pr_summary.rb", __dir__)
  FROM = "2027-01-01T00:00:00+09:00"
  FINISH = "2027-01-02T00:00:00+09:00"
  BEFORE = "2026-12-31T14:59:59Z"
  START = "2026-12-31T15:00:00Z"
  LAST = "2027-01-01T14:59:59.999Z"
  A = "https://github.com/example/a/pull"
  B = "https://github.com/example/b/pull"
  PR = { display_url: "#{A}/1", created_at: START, merged_at: nil }.freeze

  def summary(rows, from: FROM, finish: FINISH, error: nil)
    out, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, from, finish, stdin_data: JSON.generate(rows))
    if error
      refute status.success?, out
      assert_empty out
      assert_includes err, error
    else
      assert status.success?, err
      JSON.parse(out)
    end
  end

  def test_counts_unique_prs_in_half_open_period
    result = summary([
      PR, { url: "#{A}/1/", createdAt: FROM, mergedAt: nil },
      PR.merge(display_url: "#{A}/2", merged_at: FINISH),
      { url: "#{B}/1", createdAt: START, mergedAt: LAST },
      { html_url: "#{A}/3", url: "https://api.github.com/repos/example/a/pulls/3",
        created_at: BEFORE, merged_at: START },
      PR.merge(display_url: "#{B}/2", created_at: BEFORE, merged_at: LAST),
      PR.merge(display_url: "#{B}/3", created_at: BEFORE, updated_at: START),
      PR.merge(display_url: "#{B}/4", created_at: FINISH)
    ])
    assert_equal({ "created" => 3, "created_and_merged" => 1, "merged_carryover" => 2,
                   "merged" => 3, "merged_repositories" => 2 }, result.fetch("counts"))
    assert_equal({ "created_only" => ["#{A}/1", "#{A}/2"], "created_and_merged" => ["#{B}/1"],
                   "merged_carryover" => ["#{A}/3", "#{B}/2"] }, result.fetch("urls"))
  end

  def test_empty_input
    result = summary([])
    assert_equal [0], result.fetch("counts").values.uniq
    assert_equal [[]], result.fetch("urls").values.uniq
  end

  def test_rejects_incomplete_and_inconsistent_data
    summary([PR.except(:merged_at)], error: "missing merged_at")
    summary([PR.except(:created_at)], error: "missing created_at")
    summary([PR.merge(display_url: "#{A}/bad")], error: "PR URL")
    summary([PR.merge(merged_at: BEFORE)], error: "merged before creation")
    summary([PR, PR.merge(merged_at: LAST)], error: "conflicting dates")
    summary([PR.merge(mergedAt: LAST)], error: "conflicting merged_at")
  end

  def test_rejects_invalid_times_and_periods
    summary([PR.merge(created_at: "2027-02-30T12:00:00Z")], error: "invalid date")
    summary([PR.merge(merged_at: "2027-01-01T12:00:00")], error: "offset")
    summary([], from: "2027-01-01T12:00:00+09:60", error: "offset")
    summary([], from: FINISH, error: "FROM must precede UNTIL")
    summary([], finish: BEFORE, error: "FROM must precede UNTIL")
  end
end
