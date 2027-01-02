# frozen_string_literal: true

# Feed one byte at a time so incomplete mouse reports never block IO.select.
class WatchInput
  MAX_SEQUENCE = 32

  attr_reader :mouse

  def initialize
    @mouse = false if STDIN.stat.rdev == STDOUT.stat.rdev && ![nil, "", "dumb"].include?(ENV["TERM"])
  end

  def read(display)
    STDIN.raw(intr: true) do |input|
      reporting = @mouse && display.mouse_available?
      print "\e[?1006h\e[?1000h" if reporting
      yield input
    ensure
      print "\e[?1000l\e[?1006l" if reporting
    end
  end

  def feed(byte, display)
    raise Interrupt if byte == "\x03"
    if byte == "\e"
      @sequence = +"".b
      @origin = display
      return
    end
    if @sequence
      # A lone Escape or an abandoned report must not swallow subsequent keys.
      pending = @sequence.empty? ? byte == "[" : !expired?(byte)
      return escape(byte, display) if pending
      @sequence = nil
    end
    case byte
    when "n" then 1
    when "p" then -1
    when "m"
      return unless display.mouse_available?
      @mouse = !@mouse
      0
    end
  end

  private

  def expired?(byte)
    return false unless %w[n p m].include?(byte)
    # A delayed release still belongs to the report, even if its coordinates were invalid.
    if byte == "m" && @sequence.start_with?("[<")
      return false if @sequence.count(";") >= 2 || @sequence.bytesize == MAX_SEQUENCE
    end
    Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @expires
  end

  def escape(byte, display)
    # Discard even malformed or oversized SGR reports through the final M/m.
    sgr = @sequence.start_with?("[<")
    final = sgr ? byte == "M" || byte == "m" : byte.match?(/[@-~]/)
    if @sequence.empty? || !final
      @sequence << byte if @sequence.bytesize < MAX_SEQUENCE
      @expires = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.5
      return
    end
    sequence, @sequence = @sequence, nil
    return unless byte == "M" && @mouse && display.equal?(@origin)
    match = /\A\[<0;(\d{1,5});(\d{1,5})\z/.match(sequence)
    display.page_at(match[1].to_i, match[2].to_i) if match
  end
end
