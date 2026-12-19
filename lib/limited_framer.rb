# frozen_string_literal: true

require "async"
require "protocol/websocket/error"
require "protocol/websocket/close_frame"

module Socket2Me
  # Sits between a WebSocket connection and its framer and bounds what the
  # peer can make this side do while reading. This file is the same, byte for
  # byte, in the server and the client.
  #
  #   framer = LimitedFramer.new(Protocol::WebSocket::Framer.new(stream), 4096)
  #   connection = Async::WebSocket::Connection.call(framer, protocol, extensions)
  #   connection.framer.limit = 65_536   # before each read: the most the next message may be
  #
  # It enforces what the WebSocket library does not:
  #
  # - Size. protocol-websocket reads frames with a default maximum of 2**63
  #   bytes. `limit` is the most payload the next message may carry, however
  #   many frames it arrives in, and a frame that would take the message past
  #   it is refused before its payload is read. Neither side negotiates
  #   permessage-deflate, so bytes on the wire are also bytes in memory.
  #
  # - Shape. A message may arrive in at most MAX_FRAGMENTS frames, and every
  #   frame but the last must carry something. Without that a peer could keep
  #   one message open for ever with empty pieces that the size limit never
  #   counts.
  #
  # - Rate. Reading a frame that has already arrived does not wait for
  #   anything, so a peer that sends tiny frames faster than they are parsed
  #   would keep the reading fiber busy and nothing else would get a turn. Past
  #   FRAME_RATE frames a second (with a burst allowance) the reader pauses
  #   until the allowance has refilled, which leaves the peer’s frames waiting
  #   in its own socket. The fiber also steps aside every YIELD_EVERY frames.
  #
  # Strict mode is for a server before the peer has logged in: one whole text
  # frame and nothing else (a close frame aside), and a peer over the rate is
  # hung up on rather than waited for.
  #
  # Refusals raise Protocol::WebSocket::ProtocolError, which the connection
  # turns into a close frame.
  class LimitedFramer
    # No sender in this system splits a message; this is leeway, not a feature.
    MAX_FRAGMENTS = 64
    # Frames per second a peer may sustain, and how many it may send at once.
    FRAME_RATE = 2000
    FRAME_BURST = 2000
    # Let other fibers run at least this often while frames keep arriving.
    YIELD_EVERY = 64
    # The largest payload a control frame (ping, pong, close) may have.
    CONTROL_BYTES = 125

    attr_accessor :limit, :strict

    # `clock` and `pause` exist for the tests: a clock that returns seconds,
    # and a way to wait a number of seconds.
    def initialize(framer, limit, strict: false,
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, pause: ->(seconds) { sleep(seconds) })
      @framer = framer
      @limit = limit
      @strict = strict
      @clock = clock
      @pause = pause
      @message_bytes = 0
      @fragments = 0
      @allowance = FRAME_BURST.to_f
      @refilled_at = clock.call
      @frames = 0
    end

    def read_frame
      admit_frame
      # The framer refuses a frame longer than this before reading its payload.
      # Control frames are at most 125 bytes whatever the limit says.
      frame = @framer.read_frame([@limit - @message_bytes, CONTROL_BYTES].max)

      if frame.control?
        if @strict && !frame.is_a?(Protocol::WebSocket::CloseFrame)
          refuse("only a login message is accepted before authentication")
        end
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
      refuse("empty message fragment") if frame.payload.empty?
      refuse("message split into too many fragments") if @fragments >= MAX_FRAGMENTS
    end

    def admit_frame
      refill
      if @allowance < 1
        refuse("too many frames") if @strict
        @pause.call((1 - @allowance) / FRAME_RATE)
        refill
      end
      @allowance -= 1

      @frames += 1
      Async::Task.current.yield if (@frames % YIELD_EVERY).zero? && Async::Task.current?
    end

    def refill
      now = @clock.call
      @allowance = [@allowance + ((now - @refilled_at) * FRAME_RATE), FRAME_BURST.to_f].min
      @refilled_at = now
    end

    def refuse(reason)
      raise Protocol::WebSocket::ProtocolError, reason
    end
  end
end
