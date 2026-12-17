# frozen_string_literal: true

require "async"
require "protocol/websocket/error"
require "protocol/websocket/close_frame"

module Socket2Me
  # Sits between the WebSocket connection and its framer and bounds what a peer
  # can make the server do while reading. It enforces three things the
  # WebSocket library does not:
  #
  # - Size. protocol-websocket reads frames with a default maximum of 2**63
  #   bytes. `limit` is the most payload the next message may carry. The app
  #   does not negotiate permessage-deflate (see App#handle_websocket), so bytes
  #   on the wire are also bytes in memory.
  #
  # - Shape. Before the peer has logged in (`strict`), the only acceptable
  #   input is one whole data frame. Afterwards a message may be fragmented, but
  #   only into a bounded number of non-empty pieces.
  #
  # - Rate. Reading a frame that has already arrived does not wait for
  #   anything, so a peer that sends tiny frames faster than they are parsed
  #   would keep this fiber running forever and nothing else on the server would
  #   get a turn: no other tunnel, no request, no timer. Frames are counted
  #   against a per-second allowance, and the fiber steps aside every so often
  #   regardless.
  class LimitedFramer
    # No sender in this system splits a message; this is leeway, not a feature.
    MAX_FRAGMENTS = 64
    # Frames per second a peer may sustain, and how many it may send in a burst.
    # A busy tunnel sends two frames per response.
    FRAME_RATE = 500
    FRAME_BURST = 1000
    # Let other fibers run at least this often while frames keep arriving.
    YIELD_EVERY = 64
    # The largest payload a control frame (ping, pong, close) may have.
    CONTROL_BYTES = 125

    attr_accessor :limit, :strict

    def initialize(framer, limit, strict: false, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @framer = framer
      @limit = limit
      @strict = strict
      @clock = clock
      @message_bytes = 0
      @fragments = 0
      @allowance = FRAME_BURST.to_f
      @refilled_at = clock.call
      @frames = 0
    end

    def read_frame
      admit_frame
      # The framer refuses a frame longer than this before reading its payload.
      frame = @framer.read_frame([ @limit, CONTROL_BYTES ].max)

      if frame.control?
        refuse("only a login message is accepted before authentication") if @strict && !frame.is_a?(Protocol::WebSocket::CloseFrame)
        return frame
      end

      check_message(frame)
      frame
    end

    def write_frame(frame)
      @framer.write_frame(frame)
    end

    def flush
      @framer.flush
    end

    def close
      @framer.close
    end

    private

    # A message can arrive as several frames, so the running total for the
    # message in progress is what counts.
    def check_message(frame)
      @fragments += 1
      @message_bytes += frame.length
      refuse("message too large: more than #{@limit} bytes") if @message_bytes > @limit

      if frame.finished?
        @message_bytes = 0
        @fragments = 0
        return
      end

      refuse("fragmented message before authentication") if @strict
      refuse("empty message fragment") if frame.length.zero?
      refuse("message split into too many fragments") if @fragments >= MAX_FRAGMENTS
    end

    def admit_frame
      now = @clock.call
      @allowance = [ @allowance + ((now - @refilled_at) * FRAME_RATE), FRAME_BURST.to_f ].min
      @refilled_at = now
      refuse("too many frames") if @allowance < 1
      @allowance -= 1

      @frames += 1
      Async::Task.current.yield if (@frames % YIELD_EVERY).zero? && Async::Task.current?
    end

    def refuse(reason)
      raise Protocol::WebSocket::ProtocolError, reason
    end
  end
end
