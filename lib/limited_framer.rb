# frozen_string_literal: true

require "protocol/websocket/error"

module Socket2Me
  # Sits between the WebSocket connection and its framer and caps how many
  # payload bytes one message may carry.
  #
  # protocol-websocket reads frames with a default maximum of 2**63 bytes, so
  # without this a peer could make the server buffer a message of any size —
  # and the first message is read before the peer has authenticated.
  #
  # The cap counts bytes on the wire. The app does not negotiate
  # permessage-deflate (see App#handle_websocket), so that is also the size of
  # the message in memory.
  class LimitedFramer
    attr_accessor :limit

    def initialize(framer, limit)
      @framer = framer
      @limit = limit
      @message_bytes = 0
    end

    # The framer refuses a frame longer than the limit before reading its
    # payload. A message can also arrive as many small frames, so the running
    # total for the message in progress is checked as well.
    def read_frame
      frame = @framer.read_frame(@limit)
      return frame if frame.control?

      @message_bytes += frame.length
      if @message_bytes > @limit
        raise Protocol::WebSocket::ProtocolError, "Message too large: more than #{@limit} bytes"
      end

      @message_bytes = 0 if frame.finished?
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
  end
end
