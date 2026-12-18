# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

# Keep the app’s log lines out of the test output.
ENV["LOG_FILE"] ||= File::NULL

require "minitest/autorun"
require "json"
require "async"
require "async/queue"
require "protocol/websocket/message"
require "wire"

# Runs a test’s fibers in a reactor, fails the test if they take longer than
# `seconds`, and stops whatever the test left running.
module Bounded
  def bounded(seconds = 5)
    Sync do |task|
      task.with_timeout(seconds) { yield task }
    ensure
      task.children&.each(&:cancel)
    end
  end
end
Minitest::Test.include(Bounded)

# Stands in for the WebSocket connection in tests. The test plays the client:
# `deliver` hands the server a message as if it had arrived, and
# `next_message` takes the next whole message the server wrote, acknowledging
# request bodies as a real client does.
#
# Every wait is bounded: a test that expects a message which never comes fails
# after WAIT seconds instead of hanging.
class FakeConnection
  WAIT = 2

  Framer = Struct.new(:limit, :strict)

  # The client went away without a close frame (a reset, a dropped link).
  GONE = Object.new.freeze

  attr_reader :framer, :written, :limits_at_read, :received

  def initialize
    @framer = Framer.new(0, true)
    @inbound = Async::Queue.new
    @outbound = Async::Queue.new
    @written = []
    @limits_at_read = []
    @pending = []
    # Request-body bytes this client has read, as it reports them in acks.
    @received = 0
  end

  # --- the client’s side ------------------------------------------------------

  # Delivers an envelope, and its body in chunks if there is one.
  def deliver(envelope, body = nil)
    deliver_text(envelope.is_a?(String) ? envelope : JSON.dump(envelope))
    return unless body

    chunk = Socket2Me::Wire::CHUNK_BYTES
    (0...body.bytesize).step(chunk) { |offset| deliver_binary(body.byteslice(offset, chunk)) }
  end

  def deliver_text(string)
    @inbound.enqueue(Protocol::WebSocket::TextMessage.new(string))
  end

  def deliver_binary(bytes)
    @inbound.enqueue(Protocol::WebSocket::BinaryMessage.new(bytes.b))
  end

  # A clean close: the server’s read returns nil.
  def hang_up
    @inbound.enqueue(nil)
  end

  # An abrupt one: the server’s read raises EOFError, as the WebSocket library
  # does when the socket ends without a close frame.
  def break_off
    @inbound.enqueue(GONE)
  end

  # The next whole [envelope, body] the server sent. A control message sent in
  # the middle of a body comes back on the call after the body. Acknowledges
  # each body once it is read, unless `ack` is false.
  def next_message(ack: true)
    return @pending.shift if @pending.any?

    envelope = JSON.parse(next_frame(:text))
    size = envelope.fetch("body_bytes", 0)
    return [envelope, nil] if size.zero?

    body = "".b
    while body.bytesize < size
      kind, data = take
      if kind == :text
        @pending << [JSON.parse(data), nil]
      else
        body << data
      end
    end
    @received += size
    deliver({ "type" => "ack", "bytes" => @received }) if ack
    [envelope, body]
  end

  # The next frame the server sent, which must be of `kind`.
  def next_frame(kind)
    got, data = take
    raise "expected a #{kind} frame, got a #{got} frame" unless got == kind

    data
  end

  def envelopes
    @written.filter_map { |kind, text| JSON.parse(text) if kind == :text }
  end

  # --- what the server calls --------------------------------------------------

  def read
    @limits_at_read << @framer.limit
    message = @inbound.dequeue
    raise EOFError, "Could not read frame header!" if message.equal?(GONE)

    message
  end

  # Each write waits a moment, as a real socket write can, so that other
  # fibers get a turn and a test can catch two writers interleaving.
  def send_text(string)
    sleep 0.001
    @written << [:text, string]
    @outbound.enqueue([:text, string])
  end

  def send_binary(bytes)
    sleep 0.001
    @written << [:binary, bytes]
    @outbound.enqueue([:binary, bytes])
  end

  def flush; end

  def close; end

  private

  def take
    @outbound.dequeue(timeout: WAIT) or raise "the server sent nothing within #{WAIT}s"
  end
end
