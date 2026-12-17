# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

# Keep the app's log lines out of the test output.
ENV["LOG_FILE"] ||= File::NULL

require "minitest/autorun"
require "json"
require "async"
require "async/queue"
require "protocol/websocket/message"

# Stands in for the WebSocket connection in tests. The test plays the client:
# `deliver` hands the server a message as if it had arrived, and `next_message`
# takes the next message the server wrote.
class FakeConnection
  Framer = Struct.new(:limit, :strict)

  attr_reader :framer, :written, :limits_at_read

  def initialize
    @framer = Framer.new(0, true)
    @inbound = Async::Queue.new
    @outbound = Async::Queue.new
    @written = []
    @limits_at_read = []
  end

  # --- the client's side ------------------------------------------------------

  def deliver(envelope, body = nil)
    deliver_text(envelope.is_a?(String) ? envelope : JSON.dump(envelope))
    deliver_binary(body) if body
  end

  def deliver_text(string)
    @inbound.enqueue(Protocol::WebSocket::TextMessage.new(string))
  end

  def deliver_binary(bytes)
    @inbound.enqueue(Protocol::WebSocket::BinaryMessage.new(bytes.b))
  end

  def hang_up
    @inbound.enqueue(nil)
  end

  # The next [envelope, body] the server sent; waits for one.
  def next_message
    kind, text = @outbound.dequeue
    raise "expected an envelope, got a #{kind} frame" unless kind == :text

    envelope = JSON.parse(text)
    body = envelope["body_bytes"].to_i.positive? ? @outbound.dequeue.last : nil
    [ envelope, body ]
  end

  def envelopes
    @written.select { |kind, _| kind == :text }.map { |_, text| JSON.parse(text) }
  end

  # --- what the server calls --------------------------------------------------

  def read
    @limits_at_read << @framer.limit
    @inbound.dequeue
  end

  def send_text(string)
    @written << [ :text, string ]
    @outbound.enqueue([ :text, string ])
  end

  def send_binary(bytes)
    @written << [ :binary, bytes ]
    @outbound.enqueue([ :binary, bytes ])
  end

  def flush; end

  def close; end
end
