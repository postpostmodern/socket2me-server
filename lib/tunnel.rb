# frozen_string_literal: true

require "json"
require "async"
require "async/queue"
require "protocol/websocket/message"

require_relative "wire"

module Socket2Me
  # One logged-in client connection. After login this object is the only code
  # that reads from or writes to that connection, and it keeps count of the
  # work the connection currently owes us.
  #
  # Three fibers touch a tunnel:
  #
  # - the connection's own fiber (App#serve_client) calls `receive` in a loop:
  #   it is the only reader;
  # - the writer fiber started by `start` is the only writer: everyone else
  #   calls `send_message`, which only queues, so messages go out whole and in
  #   order (an envelope and its body are queued as one item and written back
  #   to back);
  # - request fibers call `reserve` / `send_message` / `release`.
  #
  # There are no locks; see the concurrency note on Socket2Me::App.
  class Tunnel
    # The peer sent something the protocol does not allow.
    class Violation < StandardError; end

    Limits = Struct.new(:envelope_bytes, :body_bytes, :in_flight, :in_flight_bytes, keyword_init: true)

    attr_reader :username, :in_flight, :in_flight_bytes

    def initialize(connection, username:, limits:, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @connection = connection
      @username = username
      @limits = limits
      @clock = clock
      @outbound = Async::Queue.new
      @in_flight = 0
      @in_flight_bytes = 0
      @heard_at = clock.call
      @tasks = []
    end

    # Starts the writer fiber. `task` is the fiber serving this connection;
    # stopping it is how the tunnel is shut down from elsewhere.
    def start(task)
      @task = task
      spawn do
        while (item = @outbound.dequeue)
          envelope, body, then_stop = item
          @connection.send_text(envelope)
          @connection.send_binary(body) if body
          @connection.flush
          stop_serving if then_stop
        end
      end
    end

    # Runs a block in a fiber that lives and dies with this tunnel.
    def spawn(&block)
      @tasks << @task.async(&block)
    end

    # Queues one message: a JSON envelope and, optionally, the body that goes
    # with it. Never waits.
    def send_message(envelope, body = nil)
      @outbound.enqueue([ envelope, body, false ])
    end

    # Reads the next message. Returns [envelope, body], where body is nil unless
    # the envelope announced one, or nil when the client has closed.
    def receive
      framer.limit = @limits.envelope_bytes
      message = @connection.read or return nil
      raise Violation, "expected a text message" unless message.is_a?(Protocol::WebSocket::TextMessage)

      envelope = JSON.parse(message.buffer)
      raise Violation, "expected a JSON object" unless envelope.is_a?(Hash)

      [ envelope, read_body(envelope["body_bytes"]) ]
    end

    # Claims room for one more request of `bytes`. Returns false when this
    # client already has as much outstanding as it is allowed, which is what
    # stops requests piling up behind a client that is slow or has stopped
    # reading.
    def reserve(bytes)
      return false if @in_flight >= @limits.in_flight
      return false if @in_flight.positive? && @in_flight_bytes + bytes > @limits.in_flight_bytes

      @in_flight += 1
      @in_flight_bytes += bytes
      true
    end

    def release(bytes)
      @in_flight -= 1
      @in_flight_bytes -= bytes
    end

    # Records that the client answered something, which shows it is still
    # reading what we send. A client's own pings do not show that.
    def heard!
      @heard_at = @clock.call
    end

    def silent_for
      @clock.call - @heard_at
    end

    # Tells the client why, then drops the connection once that has been sent.
    def hang_up(reason)
      @outbound.enqueue([ JSON.dump(type: "error", message: reason), nil, true ])
    end

    # Ends the fiber serving this connection, which runs its cleanup and closes
    # the socket.
    def stop_serving
      @task&.stop
    end

    # Stops the writer and anything else started with `spawn`.
    def stop
      @tasks.each(&:stop)
    end

    private

    def framer
      @connection.framer
    end

    def read_body(size)
      return nil if size.nil? || size == 0
      raise Violation, "body_bytes must be a whole number" unless size.is_a?(Integer) && size.positive?
      raise Violation, "body of #{size} bytes is over the limit" if size > @limits.body_bytes

      framer.limit = size
      message = @connection.read
      unless message.is_a?(Protocol::WebSocket::BinaryMessage) && message.buffer.bytesize == size
        raise Violation, "expected a binary message of #{size} bytes"
      end

      message.buffer
    end
  end
end
