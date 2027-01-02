# frozen_string_literal: true

class WatchDisplay
  STATES = { "blocked" => "判断待ち", "error" => "エラー", "working" => "作業中",
             "starting" => "起動中", "running" => "稼働中", "done" => "待機", "idle" => "待機" }.freeze
  LIVE_PRIORITY = { "working" => 0, "running" => 0, "starting" => 0, "blocked" => 1, "error" => 1 }.freeze
  KINDS = { "question" => "質問", "permission" => "承認", "auth" => "認証" }.freeze

  COLORS = { "作業中" => 36, "判断待ち" => 33, "エラー" => 31, "取得失敗" => 31,
             "待機" => 2, "非稼働" => 2 }.freeze

  def initialize(rows, columns, color: false)
    @color = color
    @height = rows
    @width = columns - 1 # Leave the rightmost cell empty even on the last line.
  end

  attr_reader :page, :page_count

  def lines(jobs, seconds, now = Time.now, page: nil, mouse: nil)
    @buttons = nil
    @page = 0
    @page_count = 1
    title = "#{now.strftime('%H:%M:%S')}  #{seconds}秒ごと  Ctrl-C"
    title = "coderex-watch  #{title}" if @width >= 42
    lines = [clip(title)]
    unless jobs
      lines << paint(clip("取得失敗。次の更新で再試行します。"), "取得失敗")
      return lines.last(@height)
    end

    groups = jobs.group_by { |job| job["live"] ? STATES.fetch(job["state"], "不明") : "非稼働" }
    order = (STATES.values.uniq + %w[不明 非稼働]) & groups.keys
    lines << totals(jobs.size, order, groups)
    return lines.take(@height) if jobs.empty? || @height <= 2

    @age_width = @width < 40 ? 4 : 6
    labels = task_labels(jobs)
    entries = groups.flat_map do |state, members|
      members.map do |job|
        text = milestone(job, now.to_i)
        at = text ? job["summary_at"] : job["updated_at"]
        priority = job["live"] ? LIVE_PRIORITY.fetch(job["state"], 2) : 3
        key = [priority, -at, job["task"], job["block_id"]]
        [key, row(job, labels.fetch(job), state, text, elapsed(now.to_i - at))]
      end
    end.sort_by(&:first).map(&:last)
    heading = clip(columns("担当", "状態", "経過") + "現況")
    count = entries.sum(&:size)
    return [lines.last] + entries.flatten(1) if @height == 3 && count == 2
    if count + lines.size <= @height
      lines << heading if count + lines.size < @height
      return lines + entries.flatten(1)
    end

    # Leave room for one complete entry and the number of hidden sessions.
    lines = lines.last(@height - 3) if @height < 5
    lines << heading if @height >= 6
    capacity = @height - lines.size - 1
    pages = [[]]
    space = capacity
    entries.each do |entry|
      if entry.size > space
        pages << []
        space = capacity
      end
      pages.last << entry
      space -= entry.size
    end

    @page_count = pages.size
    @page = (page || 0).clamp(0, @page_count - 1)
    visible = pages[@page]
    lines.concat(visible.flatten(1))
    hidden = jobs.size - visible.size
    lines << (page ? pager(lines.size + 1, hidden, mouse) : clip("ほか #{hidden}件"))
  end

  def page_at(x, y)
    @buttons && @buttons[[x, y]]
  end

  def mouse_available?
    !@buttons.nil?
  end

  private

  def pager(row, hidden, mouse)
    position = "#{@page + 1}/#{@page_count}"
    count = "ほか #{hidden}件"
    if mouse.nil?
      keys = @width < 23 ? "n/p" : "n次 p前"
      return clip("#{position} #{keys} #{count}")
    end

    mode = mouse ? "ON" : "OFF"
    # Reserve the wider ON layout even when OFF, so toggling never hides the controls.
    [["p前", "n次", "m:クリック", count],
     ["p前", "n次", "m:", count],
     ["p", "n", "m:", count],
     ["p", "n", "m:", "+#{hidden}"]].each do |prev, following, toggle, rest|
      next if cells("#{position} [#{prev}] [#{following}] #{toggle}ON #{rest}") > @width

      @buttons = {}
      if mouse
        prev = @page.zero? ? "(#{prev})" : "[#{prev}]"
        following = @page + 1 == @page_count ? "(#{following})" : "[#{following}]"
      end
      column = cells(position) + 2
      [[prev, -1], [following, 1]].each do |button, delta|
        width = cells(button)
        width.times { |i| @buttons[[column + i, row]] = delta } if button.start_with?("[")
        column += width + 1
      end
      return "#{position} #{prev} #{following} #{toggle}#{mode} #{rest}"
    end
    clip("#{position} p/n +#{hidden}")
  end

  # Apply SGR only after layout, and reset immediately after each label.
  def paint(line, label, state = label)
    code = COLORS[state]
    return line unless @color && code
    line.sub(label) { "\e[#{code}m#{label}\e[0m" }
  end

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

  def split_cells(text, width)
    return [text, ""] if cells(text) <= width

    used = cut = 0
    text.each_grapheme_cluster do |glyph|
      narrow = /\A[ -~\uFF61-\uFF9F]\p{M}*\z/.match?(glyph) && !glyph.match?(/[\uFE0F\u20E3]/)
      used += narrow ? 1 : 2
      break if used > width
      cut += glyph.size
    end
    [text[0, cut], text[cut..]]
  end

  def clip(text, width = @width)
    return "" if width <= 0
    line, rest = split_cells(text, width)
    return line if rest.empty?
    width >= 2 ? split_cells(line, width - 2).first + "…" : ""
  end

  def wrap_summary(text, available, room)
    first, rest = split_cells(text, available)
    second = clip(rest, room)
    left = first[/[A-Za-z0-9]+\z/]
    right = rest[/\A[A-Za-z0-9]+/]
    # Keep long identifiers on the normal wrap path to avoid large gaps.
    if left && right && left.size + right.size <= 12
      joined = left + rest
      moved = clip(joined, room)
      # Never introduce truncation or move a token that would itself be clipped.
      if moved == joined || (second != rest && moved.start_with?(left + right))
        return [first.delete_suffix(left), moved]
      end
    end
    [first, second]
  end

  def milestone(job, now)
    text, at = job.values_at("summary", "summary_at")
    return unless text.is_a?(String) && text.valid_encoding? && text.size.between?(1, 100)
    return unless at.is_a?(Integer) && at.between?(1, now)
    # Reject the whole value on controls (including bidi and terminal escapes).
    # Allow a joiner only inside an emoji sequence.
    plain = text.gsub(/\p{Extended_Pictographic}[\uFE0F\p{Emoji_Modifier}]?\K\u200D(?=\p{Extended_Pictographic})/, "")
    return if plain.match?(/[\p{C}\p{Zl}\p{Zp}]/)
    return if plain.match?(/[\p{Default_Ignorable_Code_Point}&&[^\uFE0E\uFE0F]]/)
    return if plain.match?(/\A\p{M}/) || !plain.match?(/[^\p{Z}\p{M}]/)

    case job["first_turn"]
    when "waiting", "sending" then "仮 #{text}" if job["live"]
    when nil, "registered", "queued" then text
    end
  end

  def elapsed(seconds)
    return "#{[seconds, 0].max}秒" if seconds < 60
    return "#{seconds / 60}分" if seconds < 3600
    return "#{seconds / 3600}h" if seconds < 86400 && @age_width == 4
    return "#{seconds / 3600}時間" if seconds < 86400
    "#{seconds / 86400}日"
  end

  def task_labels(jobs)
    names = jobs.group_by { |job| job["task"] }
    width = names.map { |name, list| name.size + (list.size > 1 ? 9 : 0) }.max
    @task_width = width.clamp(4, ((@width - 3) / 5).clamp(4, 24))
    words = Hash.new(0)
    names.each_key do |name|
      head, *rest = name.split(/[-._]+/)
      rest.uniq.each { |word| words[[head, word]] += 1 }
    end

    # Prefer initials on collisions. Break remaining ties in task order, not state order.
    ordered = jobs.sort_by { |job| [job["task"], job["block_id"]] }
    groups = ordered.group_by { |job| task_name(job, names[job["task"]].size > 1, words) }
    labels = {}.compare_by_identity
    used = {}
    groups.each do |name, group|
      group.each do |job|
        label = name
        if group.size > 1
          initials = job["task"].split(/[-._]+/).map { |part| part[0] }.join
          label = "~" + initials[0, @task_width - 1] if initials.size > 1
        end
        if used[label]
          suffix = "##{labels.size + 1}"
          label = label[0, [@task_width - suffix.size, 0].max] + suffix
        end
        used[label] = true
        labels[job] = label
      end
    end
    labels
  end

  def task_name(job, multiple, words)
    name = job["task"]
    if multiple && name.size + 9 > @task_width
      tail = [@task_width / 2, 6].min
      name = name[0, @task_width - tail - 1] + "~" + job["block_id"][-tail..]
    elsif multiple
      name += " (#{job["block_id"][-6..]})"
    elsif name.size > @task_width
      # Prefer the distinguishing word in a family like project-{watch,name}-dev.
      head, *rest = name.split(/[-._]+/)
      word = rest.min_by { |part| words[[head, part]] }
      if word
        return "~" + word[0, 3] if @task_width == 4
        suffix = word[0, @task_width - 2]
        return head[0, @task_width - suffix.size - 1] + "~" + suffix
      end
      tail = (@task_width - 1) / 2
      name = name[0, @task_width - tail - 1] + "~" + name[-tail..]
    end
    name
  end

  def columns(name, state, age)
    fields = [[name, @task_width], [state, 8], [age, @age_width]]
    fields.map { |text, width| text.ljust(width - text.count("^ -~")) }.join(" ") + " "
  end

  def row(job, name, state, text, age)
    label = state
    kind = KINDS[job["kind"]] if state == "判断待ち"
    label = "#{kind}待ち" if kind
    if !job["live"] && job["state"] == "error"
      label = "異常終了"
      state = "エラー"
    end

    code, pct = job.values_at("exit_code", "progress")
    body = text || "-"
    if !text && %w[working blocked].include?(job["state"]) && pct.is_a?(Integer) && pct.between?(0, 100)
      body += " #{pct}%"
    end
    prefix = columns(name, label, age)
    indent = cells(prefix)
    room = @width - indent
    if code.is_a?(Integer) && (state == "エラー" || (!job["live"] && !text))
      note = "exit=#{code}"
      note = code.to_s if note.size > room
      prefix += note
      prefix += " " if room > note.size
      body = "" if !text && room < note.size + 3
    end
    available = @width - cells(prefix)
    return [paint(clip(prefix + body), label, state)] if !text || room < 2 || available.negative?

    first, second = wrap_summary(body, available, room)
    entry = [paint(prefix + first, label, state)]
    entry << " " * indent + second unless second.empty?
    entry
  end
end
