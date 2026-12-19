# frozen_string_literal: true

require "json"
require "protocol/websocket/message"

module Socket2Me
  # What travels over a tunnel’s WebSocket, and how HTTP’s bytes fit into it.
  # This file is the same, byte for byte, in the server and the client.
  #
  # Every message starts with a small JSON “envelope” sent as one text frame:
  #
  #   {"type":"ready","username":…,"token":…,"protocol":2}        client → server
  #   {"type":"ready","ok":true,"protocol":2}                      server → client
  #   {"type":"request","id":…,"method":…,"path":…,"headers":{…},
  #    "remote_addr":…,"body_bytes":n}                             server → client
  #   {"type":"response","id":…,"status":…,"headers":{…},
  #    "body_bytes":n}                                             client → server
  #   {"type":"ping","id":…} / {"type":"pong","id":…}              either way
  #   {"type":"ack","bytes":n}                                     client → server
  #   {"type":"error","message":…}                                 server → client
  #
  # Bodies. An HTTP body never goes inside the JSON. When an envelope says
  # `body_bytes: n` with n > 0, the body follows as binary frames (“chunks”),
  # in order, each of 1 to CHUNK_BYTES bytes, adding up to exactly n. Until
  # the body is complete the only other messages the same side may send are
  # the control messages (ping, pong, ack, error), which never carry a body
  # and are at most CONTROL_BYTES of JSON. Anything else is a violation.
  # Bodies come in pieces so that neither side has to read or write one huge
  # message: a ping can get through between two chunks, and memory is never
  # needed for more than one chunk in transit.
  #
  # Flow control, server → client only. The server’s writes go into an
  # unbounded queue in memory, so it cannot tell from the socket how far
  # behind the client is. The client therefore counts the request-body bytes
  # it has read on this connection and sends {"type":"ack","bytes":total} at
  # least every ACK_BYTES and at the end of each body, where `total` is the
  # running count since the connection opened. The server never has more than
  # WINDOW_BYTES of request bodies sent and not yet acknowledged. An ack that
  # goes backwards, or counts more than was sent, is a violation. The client →
  # server direction has no acks: the client writes to a real socket.
  #
  # A pong carries the id of the ping it answers.
  module Wire
    VERSION = 2

    # The largest body chunk, in bytes.
    CHUNK_BYTES = 64 * 1024
    # The largest control message (ping, pong, ack, error), in bytes of JSON.
    CONTROL_BYTES = 1024
    # The client acknowledges request-body bytes at least this often.
    ACK_BYTES = 256 * 1024
    # The most request-body bytes the server has sent and not had acknowledged.
    WINDOW_BYTES = 1024 * 1024
    # The largest envelope a client sends: a response’s status and headers.
    ENVELOPE_BYTES = 64 * 1024
    # The largest envelope the server sends: a request’s method, path and
    # headers.
    REQUEST_ENVELOPE_BYTES = 256 * 1024

    CONTROL_TYPES = %w[ping pong ack error].freeze

    # Bytes that may not appear in a header value: the ASCII controls, except
    # TAB, which HTTP allows.
    HEADER_CONTROL = /[\x00-\x08\x0a-\x1f\x7f]/n

    # The peer sent something the protocol does not allow.
    class Violation < StandardError; end

    module_function

    # JSON strings must be valid UTF-8, but an HTTP path or header value is just
    # bytes. Each byte is carried as the character with the same number
    # (ISO-8859-1), which survives JSON unchanged and converts back exactly.
    # Plain ASCII looks the same either way.
    def text(bytes)
      bytes.to_s.b.force_encoding(Encoding::ISO_8859_1).encode(Encoding::UTF_8)
    end

    # The reverse of `text`. Raises Violation for anything `text` could not
    # have produced: a non-string, or a character above 255.
    def bytes(text)
      raise Violation, "expected a string" unless text.is_a?(String)

      text.encode(Encoding::ISO_8859_1).force_encoding(Encoding::BINARY)
    rescue EncodingError
      raise Violation, "string contains a character that is not a byte"
    end

    # A header value as it arrived in an envelope, turned back into bytes.
    # Raises Violation if it holds a line break or another control character,
    # which could start a header of its own.
    def header_value(text)
      value = bytes(text)
      raise Violation, "control character in a header value" if value.match?(HEADER_CONTROL)

      value
    end

    # Text from the other end, made safe to print to a log or a terminal:
    # every byte outside printable ASCII is shown as \xNN, so nothing can start
    # a new line, move the cursor or reorder what is shown.
    def printable(text)
      text.to_s.b.gsub(/[^\x20-\x7e]/n) { |byte| format("\\x%02X", byte.ord) }
    end

    # Reads whole messages from a WebSocket connection, one at a time:
    #
    #   reader = Wire::Reader.new(connection, envelope_bytes: Wire::ENVELOPE_BYTES,
    #                                         body_bytes: 16 * 1024 * 1024)
    #   while (message = reader.read)
    #     envelope, body = message
    #     …
    #   end
    #
    # `read` returns [envelope, body], where envelope is the parsed JSON object
    # and body is a binary String, or nil when the envelope announced no body.
    # Control messages (ping, pong, ack, error) are returned as soon as they
    # arrive, even while a body is coming in, so a caller can answer a ping
    # without waiting for a large body. `read` returns nil when the peer has
    # closed the connection, and raises Violation when the peer breaks the
    # protocol.
    #
    # Before each read the connection’s framer limit is set to the most the
    # next message may be: `envelope_bytes` when an envelope is due, and while
    # a body is arriving, the larger of the next chunk (at most CHUNK_BYTES and
    # never more than what remains) and a control message. The framer must
    # be a LimitedFramer (or anything with `limit=`).
    #
    # A body larger than `body_bytes` is a violation. With a block, `read`
    # asks the block about each envelope that announces a body, before any of
    # the body is read. If the block returns false or nil, that body’s chunks
    # are read and thrown away, and the message is not returned at all; the
    # block has dealt with it. This is how a caller counts a body against a
    # memory budget before holding it.
    #
    # `ack`, if given, is called with the running total of body bytes read on
    # this connection whenever an ack is due: once at least ACK_BYTES have
    # arrived since the last one, and at the end of every body. The client
    # passes a callable that queues {"type":"ack","bytes":total}; it is
    # called from inside `read`, so it should only queue, not wait.
    #
    # `drop_body` throws away the body arriving now: what has arrived so far
    # is let go at once, and the rest is read and thrown away as it comes, so
    # that message is never returned. It may be called from another fiber
    # while `read` waits. It does nothing when no body is arriving.
    #
    # `last_read_at` is the clock reading when anything at all last arrived,
    # a chunk included.
    class Reader
      attr_reader :last_read_at

      def initialize(connection, envelope_bytes:, body_bytes:, ack: nil,
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @connection = connection
        @envelope_bytes = envelope_bytes
        @body_bytes = body_bytes
        @ack = ack
        @received = 0
        @acked = 0
        @clock = clock
        @last_read_at = clock.call
        # The body in progress: its envelope, the bytes still to come, and what
        # has arrived so far (nil when it is being thrown away).
        @envelope = nil
        @remaining = 0
        @body = nil
      end

      def read(&accept)
        loop do
          @connection.framer.limit = next_limit
          message = @connection.read or return nil
          @last_read_at = @clock.call

          if message.is_a?(Protocol::WebSocket::BinaryMessage)
            complete = take_chunk(message.buffer)
            return complete if complete
          else
            envelope = parse(message.buffer)
            return [envelope, nil] if CONTROL_TYPES.include?(envelope["type"])
            raise Violation, "#{envelope["type"]} message in the middle of a body" if receiving?

            size = body_size(envelope)
            return [envelope, nil] if size.zero?

            start_body(envelope, size, accept.nil? || accept.call(envelope))
          end
        end
      end

      def drop_body
        @body = nil
      end

      private

      def receiving?
        @remaining.positive?
      end

      def next_limit
        receiving? ? @remaining.clamp(CONTROL_BYTES, CHUNK_BYTES) : @envelope_bytes
      end

      def parse(text)
        envelope = JSON.parse(text)
        raise Violation, "expected a JSON object" unless envelope.is_a?(Hash)
        raise Violation, "expected a type" unless envelope["type"].is_a?(String)

        if CONTROL_TYPES.include?(envelope["type"])
          raise Violation, "control message too large" if text.bytesize > CONTROL_BYTES
          raise Violation, "#{envelope["type"]} message with a body" unless body_size(envelope).zero?
        end
        envelope
      rescue JSON::ParserError
        # The parser’s message quotes its input, which could be part of a
        # token or a body. The class is enough.
        raise Violation, "message is not valid JSON"
      end

      def body_size(envelope)
        size = envelope.fetch("body_bytes", 0)
        raise Violation, "body_bytes must be a whole number" unless size.is_a?(Integer) && size >= 0
        raise Violation, "body of #{size} bytes is over the limit of #{@body_bytes}" if size > @body_bytes

        size
      end

      def start_body(envelope, size, keep)
        @envelope = envelope
        @remaining = size
        @body = keep ? String.new(capacity: size, encoding: Encoding::BINARY) : nil
      end

      # Adds one chunk to the body in progress. Returns the whole message once
      # the last chunk is in, unless the body was being thrown away.
      def take_chunk(chunk)
        raise Violation, "body chunk with no body announced" unless receiving?
        raise Violation, "empty body chunk" if chunk.empty?
        raise Violation, "body chunk larger than #{CHUNK_BYTES} bytes" if chunk.bytesize > CHUNK_BYTES
        raise Violation, "body chunk larger than the rest of the body" if chunk.bytesize > @remaining

        @body << chunk if @body
        @remaining -= chunk.bytesize
        acknowledge(chunk.bytesize)
        return nil if receiving?

        envelope = @envelope
        body = @body
        @envelope = nil
        @body = nil
        body && [envelope, body]
      end

      def acknowledge(bytes)
        @received += bytes
        return unless @ack && (@received - @acked >= ACK_BYTES || !receiving?)

        @acked = @received
        @ack.call(@received)
      end
    end
  end
end
