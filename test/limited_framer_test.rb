# frozen_string_literal: true

require "test_helper"
require "stringio"
require "protocol/websocket/framer"
require "protocol/websocket/text_frame"
require "protocol/websocket/continuation_frame"
require "protocol/websocket/ping_frame"
require "protocol/websocket/pong_frame"
require "protocol/websocket/close_frame"
require "limited_framer"

# Frames are written with the real protocol-websocket framer into a StringIO and
# read back through LimitedFramer, so the limits are exercised against real wire
# bytes rather than a stand-in.
class LimitedFramerTest < Minitest::Test
  Refused = Protocol::WebSocket::ProtocolError

  # --- size -------------------------------------------------------------------

  def test_reads_a_message_within_the_limit
    framer = framer_with(100) { |f| f.write_frame(text("x" * 100)) }
    assert_equal 100, framer.read_frame.length
  end

  def test_refuses_a_single_frame_over_the_limit
    framer = framer_with(100) { |f| f.write_frame(text("x" * 101)) }
    assert_raises(Refused) { framer.read_frame }
  end

  # The frame's declared length is checked before its payload is read: only the
  # header has been consumed when the error is raised.
  def test_refuses_an_oversized_frame_before_reading_its_payload
    io = wire { |f| f.write_frame(text("x" * 5000)) }
    framer = Socket2Me::LimitedFramer.new(Protocol::WebSocket::Framer.new(io), 100)
    assert_raises(Refused) { framer.read_frame }
    assert_operator io.pos, :<, 20
  end

  # Each frame is under the limit, but together they are one message over it.
  def test_refuses_a_fragmented_message_over_the_limit
    framer = framer_with(100) do |f|
      f.write_frame(text("x" * 60, finished: false))
      f.write_frame(continuation("x" * 60, finished: true))
    end
    assert_equal 60, framer.read_frame.length
    assert_raises(Refused) { framer.read_frame }
  end

  # The decoy: separate messages are counted separately.
  def test_counts_each_message_on_its_own
    framer = framer_with(100) { |f| 3.times { f.write_frame(text("x" * 80)) } }
    3.times { assert_equal 80, framer.read_frame.length }
  end

  def test_the_limit_can_be_changed_between_messages
    framer = framer_with(100) { |f| f.write_frame(text("x" * 5000)) }
    framer.limit = 10_000
    assert_equal 5000, framer.read_frame.length
  end

  # A ping is at most 125 bytes whatever the message limit happens to be.
  def test_a_control_frame_is_not_measured_against_a_small_message_limit
    framer = framer_with(10) { |f| f.write_frame(ping("x" * 100)) }
    assert_equal 100, framer.read_frame.length
  end

  # --- shape ------------------------------------------------------------------

  def test_fragments_are_allowed_after_login
    framer = framer_with(100) do |f|
      f.write_frame(text("x" * 30, finished: false))
      f.write_frame(ping("x"))
      f.write_frame(continuation("x" * 30, finished: true))
    end
    3.times { framer.read_frame }
  end

  # The frames that froze the server: a message that never finishes, kept alive
  # with empty pieces that carry no bytes for the size limit to count.
  def test_empty_fragments_are_refused
    framer = framer_with(100) do |f|
      f.write_frame(text("x", finished: false))
      f.write_frame(continuation("", finished: false))
    end
    framer.read_frame
    assert_raises(Refused) { framer.read_frame }
  end

  def test_a_message_in_too_many_fragments_is_refused
    pieces = Socket2Me::LimitedFramer::MAX_FRAGMENTS
    framer = framer_with(10_000) do |f|
      f.write_frame(text("x", finished: false))
      pieces.times { f.write_frame(continuation("x", finished: false)) }
    end
    (pieces - 1).times { framer.read_frame }
    assert_raises(Refused) { framer.read_frame }
  end

  # --- before login -----------------------------------------------------------

  def test_strict_accepts_one_whole_text_frame
    framer = framer_with(100, strict: true) { |f| f.write_frame(text("ready")) }
    assert_equal 5, framer.read_frame.length
  end

  def test_strict_refuses_pings_and_pongs
    [ ping("x"), pong("") ].each do |frame|
      framer = framer_with(100, strict: true) { |f| f.write_frame(frame) }
      assert_raises(Refused, frame.class.name) { framer.read_frame }
    end
  end

  def test_strict_refuses_a_fragmented_message
    framer = framer_with(100, strict: true) { |f| f.write_frame(text("re", finished: false)) }
    assert_raises(Refused) { framer.read_frame }
  end

  # A peer that simply goes away before logging in is not an offence.
  def test_strict_lets_a_close_frame_through
    framer = framer_with(100, strict: true) { |f| f.write_frame(close_frame) }
    assert_kind_of Protocol::WebSocket::CloseFrame, framer.read_frame
  end

  # --- rate -------------------------------------------------------------------

  # With the clock standing still nothing is refilled: the burst is all there is.
  def test_frames_beyond_the_burst_are_refused
    burst = Socket2Me::LimitedFramer::FRAME_BURST
    framer = framer_with(100, clock: -> { 0.0 }) { |f| (burst + 1).times { f.write_frame(pong("")) } }
    burst.times { framer.read_frame }
    assert_raises(Refused) { framer.read_frame }
  end

  def test_the_allowance_refills_with_time
    burst = Socket2Me::LimitedFramer::FRAME_BURST
    now = 0.0
    framer = framer_with(100, clock: -> { now }) { |f| (burst + 10).times { f.write_frame(pong("")) } }
    burst.times { framer.read_frame }
    now += 10.0 / Socket2Me::LimitedFramer::FRAME_RATE
    10.times { framer.read_frame }
    assert_raises(Refused) { framer.read_frame }
  end

  # The read loop must give other fibers a turn even while frames keep coming.
  def test_reading_yields_to_other_fibers
    count = Socket2Me::LimitedFramer::YIELD_EVERY * 3
    framer = framer_with(100) { |f| count.times { f.write_frame(pong("")) } }
    turns = 0
    Sync do |task|
      other = task.async { loop { turns += 1; task.yield } }
      count.times { framer.read_frame }
      other.stop
    end
    assert_operator turns, :>=, 3
  end

  private

  def wire
    io = StringIO.new(String.new(encoding: Encoding::BINARY))
    yield Protocol::WebSocket::Framer.new(io)
    io.rewind
    io
  end

  def framer_with(limit, **options, &)
    Socket2Me::LimitedFramer.new(Protocol::WebSocket::Framer.new(wire(&)), limit, **options)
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

  def pong(payload)
    build(Protocol::WebSocket::PongFrame, payload, true)
  end

  def close_frame
    frame = Protocol::WebSocket::CloseFrame.new
    frame.pack(1000, "")
    frame
  end

  def build(klass, payload, finished)
    frame = klass.new(finished)
    frame.pack(payload)
    frame
  end
end
