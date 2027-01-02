# frozen_string_literal: true

class WatchDisplay
  STATES = { "blocked" => "判断待ち", "error" => "エラー", "working" => "作業中",
             "starting" => "起動中", "running" => "稼働中", "done" => "待機", "idle" => "待機" }.freeze
  KINDS = { "question" => "質問", "permission" => "承認", "auth" => "認証" }.freeze

  def initialize(rows, columns)
    @height = rows
    @width = columns - 1 # Leave the rightmost cell empty even on the last line.
  end

  def lines(jobs, seconds, now = Time.now)
    title = "#{now.strftime('%H:%M:%S')}  #{seconds}秒ごと  Ctrl-C"
    title = "coderex-watch  #{title}" if @width >= 42
    lines = [clip(title)]
    unless jobs
      lines << clip("担当一覧の取得失敗。次の更新で再試行します。")
      return lines.last(@height)
    end

    groups = jobs.group_by { |job| job["live"] ? STATES.fetch(job["state"], "不明") : "非稼働" }
    order = (STATES.values.uniq + %w[不明 非稼働]) & groups.keys
    lines << totals(jobs.size, order, groups)
    return lines.take(@height) if jobs.empty? || @height <= 2

    names = jobs.group_by { |job| job["task"] }
    width = names.map { |name, list| name.size + (list.size > 1 ? 9 : 0) }.max
    @task_width = width.clamp(4, (@width / 5).clamp(4, 24))
    lines << columns("担当", "状態", "経過", "現況") if @height >= jobs.size + 3
    order.each do |state|
      groups[state].sort_by { |job| job["task"] }.each do |job|
        lines << row(job, state, now.to_i, names[job["task"]].size > 1)
      end
    end
    if lines.size > @height
      lines = lines.take(@height - 1) << clip("ほか #{lines.size - @height + 1}件")
    end
    lines
  end

  private

  def totals(size, order, groups)
    counts = order.map { |name| "#{name} #{groups[name].size}" }
    full = "担当 #{size}件  #{counts.join('  ')}"
    return full if cells(full) <= @width

    compact = "#{size}件 #{counts.map { |count| count.delete(' ') }.join(' ')}"
    return compact if cells(compact) <= @width

    short = order.map { |name| "#{name[0]}#{groups[name].size}" }
    clip("#{size}件 #{short.join(' ')}")
  end

  # Only the last column can contain arbitrary Unicode. Count Japanese and
  # emoji as two cells, keeping combining marks and joined emoji together.
  def cells(text)
    text.size + text.count("^ -~")
  end

  def clip(text)
    return "" if @width <= 0
    return text if cells(text) <= @width

    used = cut = 0
    text.each_grapheme_cluster do |glyph|
      narrow = /\A[ -~\uFF61-\uFF9F]\p{M}*\z/.match?(glyph) && !glyph.match?(/[\uFE0F\u20E3]/)
      used += narrow ? 1 : 2
      return text[0, cut] + "…" if used > @width && @width >= 2
      return "" if used > @width
      cut += glyph.size if used <= @width - 2
    end
    text
  end

  def milestone(job, now)
    text, at = job.values_at("summary", "summary_at")
    return unless text.is_a?(String) && text.valid_encoding? && text.size.between?(1, 100)
    return unless at.is_a?(Integer) && at.between?(1, now)
    # Reject the whole value on controls (including bidi and terminal escapes).
    # Allow a joiner only inside an emoji sequence.
    plain = text.gsub(/\p{Extended_Pictographic}[\uFE0F\p{Emoji_Modifier}]?\K\u200D(?=\p{Extended_Pictographic})/, "")
    return if plain.match?(/[\p{C}\p{Zl}\p{Zp}\p{Default_Ignorable_Code_Point}&&[^\uFE0E\uFE0F]]/)
    return if plain.match?(/\A\p{M}/) || !plain.match?(/[^\p{Z}\p{M}]/)

    case job["first_turn"]
    when "waiting", "sending" then "仮 #{text}" if job["live"]
    when nil, "registered", "queued" then text
    end
  end

  def detail(job)
    if !job["live"]
      code = job["exit_code"]
      "exit=#{code}" if code.is_a?(Integer)
    elsif %w[working blocked].include?(job["state"])
      kind = KINDS[job["kind"]] if job["state"] == "blocked"
      pct = job["progress"]
      progress = "#{pct}%" if pct.is_a?(Integer) && pct.between?(0, 100)
      [kind, progress].compact.join(" ")
    end
  end

  def elapsed(seconds)
    return "#{[seconds, 0].max}秒" if seconds < 60
    return "#{seconds / 60}分" if seconds < 3600
    return "#{seconds / 3600}時間" if seconds < 86400
    "#{seconds / 86400}日"
  end

  def task_name(job, multiple)
    name = job["task"]
    if multiple && name.size + 9 > @task_width
      tail = [@task_width / 2, 6].min
      name = name[0, @task_width - tail - 1] + "~" + job["block_id"][-tail..]
    elsif multiple
      name += " (#{job["block_id"][-6..]})"
    elsif name.size > @task_width
      tail = (@task_width - 1) / 2
      name = name[0, @task_width - tail - 1] + "~" + name[-tail..]
    end
    name
  end

  def columns(name, state, age, body)
    fields = [[name, @task_width], [state, 8], [age, 6]]
    prefix = fields.map { |text, width| text.ljust(width - text.count("^ -~")) }
    clip((prefix << body).join(" "))
  end

  def row(job, state, now, multiple)
    text = milestone(job, now)
    age = elapsed(now - (text ? job["summary_at"] : job["updated_at"]))
    error = "エラー " if !job["live"] && job["state"] == "error"
    body = text ? "#{error}#{text}" : "- #{error}#{detail(job)}".rstrip
    columns(task_name(job, multiple), state, age, body)
  end
end
