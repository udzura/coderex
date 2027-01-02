# frozen_string_literal: true

require "socket"
require_relative "skills/coderex-worker/scripts/rex_label"

# One local mailbox per delegate invocation. The address isn't evidence of
# thread identity. Only the supervisor consumes the claim, after Rex confirms it.
class FirstTurn
  attr_reader :server, :thread, :text, :title

  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # macOS has a short sockaddr_un even when the state directory is long.
  def self.open_socket(dir, hint, listen)
    raise "invalid launch hint" unless UUID.match?(hint)
    original = Dir.pwd
    path = "first-#{hint}.sock"
    Dir.chdir(dir)
    root = File.stat(".")
    raise "unsafe state directory" unless root.uid == Process.uid && root.mode & 0022 == 0
    if listen
      server = UNIXServer.new(path)
      File.chmod(0600, path)
      server
    else
      info = File.lstat(path)
      unless info.socket? && info.uid == Process.uid && info.mode & 0077 == 0
        raise "unsafe first turn socket"
      end
      client = Socket.new(Socket::AF_UNIX, Socket::SOCK_STREAM, 0)
      client.connect_nonblock(Socket.sockaddr_un(path), exception: false)
      client
    end
  ensure
    Dir.chdir(original) if original
  end

  # A single bounded frame per connection. Never wait for EOF or assume a
  # whole 16 KiB message fits in a socket buffer.
  def self.write_frame(io, data, deadline)
    rest = data + "\0"
    until rest.empty?
      left = deadline - now
      raise "first turn write timeout" unless left > 0 && IO.select(nil, [io], nil, left)
      count = io.write_nonblock(rest, exception: false)
      rest = rest.byteslice(count, rest.bytesize - count) if count.is_a?(Integer)
    end
  end

  def self.read_frame(io, deadline)
    data = +""
    loop do
      left = deadline - now
      raise "first turn read timeout" unless left > 0 && IO.select([io], nil, nil, left)
      part = io.read_nonblock(4096, exception: false)
      raise "incomplete first turn request" if part.nil?
      next unless part.is_a?(String)
      data << part
      raise "oversized first turn request" if data.bytesize > 36 + 16384 + 1
      return data.byteslice(0, data.bytesize - 1) if data.end_with?("\0")
    end
  end

  def self.submit(tasks, hint, thread, text, prefix = "")
    raise "invalid Codex thread" unless UUID.match?(thread)
    io = open_socket(tasks.dir, hint, false)
    deadline = now + 5
    # A UUID can never start with T or S. Keep the original register/report
    # framing so that any leading character is still valid in a report.
    write_frame(io, prefix + thread + text, deadline)
    raise "first turn request rejected" unless read_frame(io, deadline) == "pending"
    puts "pending: supervisor will verify after this turn. Nothing queued yet."
  ensure
    io.close if io
  end

  def initialize(tasks, hint, parent, task)
    @task = task
    @parent = parent
    @path = File.join(tasks.dir, "first-#{hint}.sock")
    @server = FirstTurn.open_socket(tasks.dir, hint, true)
    @thread = nil
    @text = nil
    @title = nil
  end

  def receive
    peer = @server.accept_nonblock(exception: false)
    return if peer == :wait_readable
    deadline = FirstTurn.now + 1
    frame = FirstTurn.read_frame(peer, deadline)
    title = frame.start_with?("T")
    status = frame.start_with?("S")
    frame = frame.byteslice(1..) if title || status
    id = frame.byteslice(0, 36)
    body = frame.byteslice(36, frame.bytesize - 36)
    raise "invalid claim" unless UUID.match?(id) && id != @parent
    if status
      raise "unregistered status" unless @thread == id
      yield Tasks.summary_text(body)
      return FirstTurn.write_frame(peer, "pending", deadline)
    end
    if title
      body.force_encoding("UTF-8")
      raise "invalid title" unless @thread == id && !@title && !@text &&
                                   body.valid_encoding? && WorkerTitle.valid_title?(@task, body)
    elsif body.empty?
      raise "conflicting registration" if @thread && @thread != id
    else
      raise "unregistered or duplicate report" unless @thread == id && !@text
      raise "invalid report" if body.strip.empty? || body.include?("\0") || body.bytesize > 16384
    end
    FirstTurn.write_frame(peer, "pending", deadline)
    @thread = id
    if title
      @title = body
    elsif !body.empty?
      @text = body
    end
  rescue StandardError
    # A partial frame, failed acknowledgement or duplicate must never be
    # echoed (it can contain the report). The client treats EOF as failure.
  ensure
    peer.close if peer && peer != :wait_readable
  end

  def close
    return unless @server
    @server.close
    @server = nil
    @text = nil
    @title = nil
    File.delete(@path) if File.socket?(@path)
  end
end
