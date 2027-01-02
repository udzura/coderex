# frozen_string_literal: true

require "json"

module WorkerTitle
  module_function

  TASK = /\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/
  UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/

  def read_json(*command)
    output = IO.popen(command, err: File::NULL) { |io| io.read }
    JSON.parse(output) if $?.success?
  rescue SystemCallError, JSON::ParserError
    nil
  end

  def records(object, key)
    list = object[key]
    raise TypeError unless list.is_a?(Array) && list.all? { |item| item.is_a?(Hash) }
    list
  end

  def rename_target(rex, job)
    session, block, task = job.values_at("session_id", "block_id", "task")
    view = read_json(rex, "api", "call", "-s", session, "session.view")
    return unless view.is_a?(Hash) && view["session_id"] == session

    # Count all layers, including floating and minimized panes. Never use focus.
    windows = records(view, "windows")
    matches = windows.map do |window|
      panes = records(window, "layers").flat_map { |layer| records(layer, "blocks") }
      ids = panes.map { |pane| pane["block_id"] }
      next unless ids.include?(block)
      return unless ids.uniq == ids && ids.all? { |id| /\Ablock:#{UUID}\z/.match?(id) }
      return unless panes[ids.index(block)]["label"] == task

      id = window["window_id"]
      return unless /\Awindow:#{UUID}\z/.match?(id) && windows.count { |w| w["window_id"] == id } == 1
      if panes.one?
        return unless window["label"] == "Window #{id[-8..]}"
        ["window", "rename", "-s", session, id]
      else
        ["block", "rename", "-s", session, "-w", id, block]
      end
    end.compact
    matches.first if matches.one?
  rescue TypeError
    nil
  end

  def title_for(task, summary)
    return unless TASK.match?(task)
    return if summary.match?(/\A[[:space:]]*\z/) || summary.match?(%r{[[:cntrl:]\p{Cf}\p{Zl}\p{Zp}/\\｜]})

    title = "#{task}｜#{summary.strip}"
    title if title.size <= 128
  end

  def valid_title?(task, title)
    prefix, summary = title.split("｜", 2)
    prefix == task && summary && title_for(task, summary) == title
  end

  # The caller must verify the live launch on each call. No target IDs come
  # from the proposed title, the shell's Rex context or a parent-supplied flag.
  def label_rex(title)
    job = yield
    return "skipped" unless job.is_a?(Hash) && valid_title?(job["task"], title) &&
                            /\Asession:#{UUID}\z/.match?(job["session_id"]) &&
                            /\Ablock:#{UUID}\z/.match?(job["block_id"])
    dir = ENV["REX_BIN_DIR"].to_s
    rex = dir.empty? ? "rex" : File.join(dir, "rex")
    target = rename_target(rex, job)
    return "skipped" unless target

    # Rex has no conditional rename. Recheck ownership and layout just before it.
    return "skipped" unless yield == job && rename_target(rex, job) == target

    ok = system(rex, *target, title, in: File::NULL, out: File::NULL, err: File::NULL)
    ok ? target.first : "failed"
  end
end
