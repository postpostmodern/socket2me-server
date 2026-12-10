# frozen_string_literal: true

require "test_helper"
require "stringio"
require "protocol/websocket/framer"
require "protocol/websocket/text_frame"
require "protocol/websocket/continuation_frame"
require "protocol/websocket/ping_frame"
require "limited_framer"

# Frames are written with the real protocol-websocket framer into a StringIO and
# read back through LimitedFramer, so the cap is exercised against real wire
# bytes rather than a stand-in.
class LimitedFramerTest < Minitest::Test
  def test_reads_a_message_within_the_limit
    framer = framer_with(100) { |f| f.write_frame(text("x" * 100)) }
    assert_equal 100, framer.read_frame.length
  end

  def test_refuses_a_single_frame_over_the_limit
    framer = framer_with(100) { |f| f.write_frame(text("x" * 101)) }
    assert_raises(Protocol::WebSocket::ProtocolError) { framer.read_frame }
  end

  # The frame's declared length is checked before its payload is read: only the
  # header has been consumed when the error is raised.
  def test_refuses_an_oversized_frame_before_reading_its_payload
    io = wire { |f| f.write_frame(text("x" * 5000)) }
    framer = Socket2Me::LimitedFramer.new(Protocol::WebSocket::Framer.new(io), 100)
    assert_raises(Protocol::WebSocket::ProtocolError) { framer.read_frame }
    assert_operator io.pos, :<, 20
  end

  # Each frame is under the limit, but together they are one message over it.
  def test_refuses_a_fragmented_message_over_the_limit
    framer = framer_with(100) do |f|
      f.write_frame(text("x" * 60, finished: false))
      f.write_frame(continuation("x" * 60, finished: true))
    end
    assert_equal 60, framer.read_frame.length
    assert_raises(Protocol::WebSocket::ProtocolError) { framer.read_frame }
  end

  # The decoy: separate messages are counted separately.
  def test_counts_each_message_on_its_own
    framer = framer_with(100) do |f|
      3.times { f.write_frame(text("x" * 80)) }
    end
    3.times { assert_equal 80, framer.read_frame.length }
  end

  def test_control_frames_do_not_count_towards_a_message
    framer = framer_with(100) do |f|
      f.write_frame(text("x" * 60, finished: false))
      f.write_frame(ping("x" * 50))
      f.write_frame(continuation("x" * 40, finished: true))
    end
    3.times { framer.read_frame }
  end

  def test_the_limit_can_be_raised_after_authentication
    framer = framer_with(100) { |f| f.write_frame(text("x" * 5000)) }
    framer.limit = 10_000
    assert_equal 5000, framer.read_frame.length
  end

  private

  def wire
    io = StringIO.new(String.new(encoding: Encoding::BINARY))
    yield Protocol::WebSocket::Framer.new(io)
    io.rewind
    io
  end

  def framer_with(limit, &)
    Socket2Me::LimitedFramer.new(Protocol::WebSocket::Framer.new(wire(&)), limit)
  end

  def text(payload, finished: true)
    build(Protocol::WebSocket::TextFrame, payload, finished)
  end

  def continuation(payload, finished:)
    build(Protocol::WebSocket::ContinuationFrame, payload, finished)
  end

  def ping(payload)
    build(Protocol::WebSocket::PingFrame, payload, true)
  end

  def build(klass, payload, finished)
    frame = klass.new(finished)
    frame.pack(payload)
    frame
  end
end
