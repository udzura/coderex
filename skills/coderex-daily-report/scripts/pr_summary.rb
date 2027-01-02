#!/usr/bin/env ruby
# frozen_string_literal: true

require "date"
require "json"

PR_URL = %r{\A(https://github\.com/[\w.-]+/[\w.-]+/pull/[1-9]\d*)/?(?:[?#]\S*)?\z}i
CLOCK = /(?:[01]\d|2[0-3]):[0-5]\d/
TIMESTAMP = /\A\d{4}-\d\d-\d\dT#{CLOCK}:[0-5]\d(?:\.\d+)?(?:Z|[+-]#{CLOCK})\z/

def timestamp(value, label)
  return DateTime.iso8601(value) if value.is_a?(String) && TIMESTAMP.match?(value)

  abort "#{label}: expected an ISO 8601 timestamp with an offset"
rescue Date::Error
  abort "#{label}: invalid date"
end

def event(row, url, *names, nullable: false)
  keys = names.select { |name| row.key?(name) }
  abort "#{url}: missing #{names.first}" if keys.empty?
  times = keys.map do |key|
    next nil if nullable && row[key].nil?
    timestamp(row[key], "#{url} #{key}")
  end
  abort "#{url}: conflicting #{names.first}" if times.uniq.size > 1
  times.first
end

abort "usage: pr_summary.rb FROM UNTIL < prs.json" unless ARGV.size == 2
from = timestamp(ARGV[0], "FROM")
finish = timestamp(ARGV[1], "UNTIL")
abort "FROM must precede UNTIL" unless from < finish
period = from...finish

begin
  rows = JSON.parse(STDIN.read)
rescue JSON::ParserError
  abort "expected valid JSON"
end
abort "expected a flat JSON array" unless rows.is_a?(Array)

prs = {}
rows.each_with_index do |row, index|
  abort "row #{index + 1}: expected a PR object" unless row.is_a?(Hash)
  link = row["display_url"] || row["html_url"] || row["url"]
  url = link.is_a?(String) && link[PR_URL, 1]&.downcase
  abort "row #{index + 1}: missing or invalid GitHub PR URL" unless url
  created = event(row, url, "created_at", "createdAt")
  merged = event(row, url, "merged_at", "mergedAt", nullable: true)
  abort "#{url}: merged before creation" if merged && merged < created
  dates = [created, merged]
  abort "#{url}: conflicting dates" if prs.key?(url) && prs[url] != dates
  prs[url] = dates
end

urls = { created_only: [], created_and_merged: [], merged_carryover: [] }
prs.sort.each do |url, (created, merged)|
  if merged && period.cover?(merged)
    urls[created < from ? :merged_carryover : :created_and_merged] << url
  elsif period.cover?(created)
    urls[:created_only] << url
  end
end

merged_urls = urls[:created_and_merged] + urls[:merged_carryover]
counts = {
  created: urls[:created_only].size + urls[:created_and_merged].size,
  created_and_merged: urls[:created_and_merged].size,
  merged_carryover: urls[:merged_carryover].size,
  merged: merged_urls.size,
  merged_repositories: merged_urls.map { |url| url.rpartition("/pull/").first }.uniq.size
}
puts JSON.generate(counts: counts, urls: urls)
