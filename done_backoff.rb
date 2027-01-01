# frozen_string_literal: true

# Throttle only unsolicited Codex turn completions. No timer or deferred
# message: a quiet block stays quiet even when the interval has elapsed.
class DoneBackoff
  FIRST = 5 * 60
  MAX = 60 * 60

  def initialize
    reset
  end

  def reset
    @last = 0
    @interval = 0
  end

  def ready?(now)
    @interval == 0 || now - @last >= @interval
  end

  # Advance only when codex queue actually accepted a notification.
  def sent(now)
    @interval = @interval == 0 ? FIRST : [@interval * 2, MAX].min
    @last = now
  end
end
