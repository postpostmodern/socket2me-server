# frozen_string_literal: true

require "json"
require "securerandom"
require "async"
require "async/condition"

require_relative "budget"
require_relative "wire"

module Socket2Me
  # One logged-in client connection. After login this object is the only code
  # that reads from or writes to that connection. It also keeps count of what
  # the connection owes us, decides when to give up on it, and keeps the
  # memory its bodies use within its share and the server’s budget.
  #
  # Four fibers work on a tunnel:
  #
  # - the connection’s own fiber (App#serve_client) calls `receive` in a loop:
  #   it is the only reader;
  # - the writer, started by `start`, is the only writer. Everyone else queues.
  #   Bodiless messages (ready, ping, pong, error) go before anything else; a
  #   request’s envelope goes next, and its body follows chunk by chunk while
  #   the window is open, with any message queued meanwhile slipped in between
  #   two chunks;
  # - the watch, also started by `start`, pings the client and drops it when it
  #   stops answering;
  # - request fibers call `admit`, `send_request` and `withdraw`.
  #
  # There are no locks; see the concurrency note on Socket2Me::App.
  #
  # Why a window. Under Falcon the WebSocket does not write to the socket: it
  # appends to a queue in memory that another fiber drains, so a write never
  # waits and a client that has stopped reading never slows the writer down.
  # The window is what bounds that queue. The client acknowledges what it has
  # read (see Wire), and the writer stops once WINDOW_BYTES of request bodies
  # are out and unacknowledged.
  class Tunnel
    Limits = Data.define(
      :envelope_bytes, # the largest envelope from the client
      :body_bytes,     # the largest response body from the client
      :in_flight,      # how many requests may be outstanding at once
      :held_bytes      # how many body bytes this tunnel may hold at once
    )

    # A request queued for the writer.
    Outgoing = Data.define(:envelope, :body, :hold)

    # One request’s claim on its tunnel: a place among the requests in flight,
    # and the bytes held for it, counted against the tunnel’s share and the
    # server’s budget. Those are the request’s own bytes (its envelope and
    # body), until the writer has sent them or the request was taken back
    # unsent, and its response body once that is announced.
    #
    # Whoever is using the request holds on to it: the request’s own fiber (or
    # the Rack body it hands the response to), the writer while it sends the
    # request body, and the reader while the response body arrives. The place,
    # and whatever bytes are still counted, are given back when the last of
    # them lets go.
    class Hold
      def initialize(tunnel, bytes)
        @tunnel = tunnel
        @request_bytes = bytes
        @response_bytes = 0
        @holders = 1
      end

      # Every byte still counted for this request.
      def bytes
        @request_bytes + @response_bytes
      end

      def retain
        @holders += 1
        self
      end

      def release
        @holders -= 1
        @tunnel.finish(self) if @holders.zero?
      end

      # Counts a response body of `more` bytes as well, if the tunnel and the
      # budget have room. Never waits. Returns whether they were taken.
      def add?(more)
        return false unless @tunnel.room_for?(more)

        @tunnel.take(more)
        @response_bytes += more
        true
      end

      # Gives back what was reserved for the request and turned out not to be
      # needed.
      def shrink_to(bytes)
        @tunnel.give(@request_bytes - bytes)
        @request_bytes = bytes
      end

      # Gives back the request’s own bytes: the writer has sent them, or the
      # request was taken back before it was sent.
      def request_sent
        @tunnel.give(@request_bytes)
        @request_bytes = 0
      end
    end

    attr_reader :username, :in_flight, :held_bytes, :dropped

    def initialize(connection, username:, limits:, budget:,
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @connection = connection
      @username = username
      @limits = limits
      @budget = budget
      @clock = clock
      @reader = Wire::Reader.new(connection, envelope_bytes: limits.envelope_bytes, body_bytes: limits.body_bytes,
                                             clock: clock)

      # What the writer has to send: bodiless messages, then requests, and the
      # request whose body it is part-way through, with how far it has got.
      @messages = []
      @requests = []
      @sending = nil
      @offset = 0
      @wake = Async::Condition.new
      @woken = false
      @closing = false

      # The window: request-body bytes sent and acknowledged on this
      # connection, and since when the writer has been waiting for an ack.
      @sent = 0
      @acked = 0
      @stalled_since = nil

      # The ping waiting for its pong.
      @ping_id = nil
      @ping_sent_at = nil

      # What the requests in flight hold.
      @in_flight = 0
      @held_bytes = 0
      @waiting = 0
      @arriving = nil

      @closed = false
      @dropped = nil
    end

    # Starts the writer and the watch. `task` is the fiber serving this
    # connection; stopping it is how the tunnel is shut down from elsewhere.
    #
    # The watch pings every `ping_every` seconds and drops the client when, for
    # longer than `drop_after` seconds, nothing at all has arrived from it, or
    # its last ping has had neither a pong nor any ack progress, or the window
    # has been closed with no ack. A client that cannot keep up with one of those for that long is
    # not reading what we send, and every request sent to it would wait for
    # nothing.
    def start(task, ping_every:, drop_after:)
      @task = task
      @writer = task.async do
        write
        stop_serving
      rescue StandardError => e
        @dropped ||= "could not write to it (#{e.class})"
        stop_serving
      end
      @watch = task.async do
        loop do
          sleep ping_every
          if (reason = unresponsive(drop_after))
            @dropped = reason
            break stop_serving
          end
          ping
        end
      end
    end

    # --- reading -------------------------------------------------------------

    # Reads until a message for the app arrives, and returns it as
    # [envelope, body]; nil when the client has closed. Pings, pongs and acks
    # are dealt with here. Raises Wire::Violation when the client breaks the
    # protocol.
    #
    # The block is asked about each response that announces a body, before any
    # of the body is read: it returns the Hold the body is to be counted
    # against (having added the bytes to it), or nil to have the body thrown
    # away. The reader holds on to that Hold until the body is complete.
    def receive(&accept)
      admit_body = accept && ->(envelope) { @arriving = accept.call(envelope)&.retain }
      loop do
        message = @reader.read(&admit_body) or return nil
        envelope, body = message

        case envelope["type"]
        when "pong" then answered(envelope["id"])
        when "ack" then acknowledged(envelope["bytes"])
        when "ping" then pong(envelope["id"])
        when "error" then nil # the client has no errors to report to the server
        else
          if body
            @arriving&.release
            @arriving = nil
          end
          return message
        end
      end
    end

    # --- writing ---------------------------------------------------------------

    # Queues a bodiless message to go ahead of every request. Never waits.
    def send_message(envelope)
      return if @closing

      @messages << envelope
      wake_writer
    end

    # Queues a request: its envelope, and its body (binary, possibly empty).
    # The writer holds on to `hold` while it sends the body. Never waits.
    def send_request(envelope, body, hold)
      return if @closing

      @requests << Outgoing.new(envelope, body, hold)
      wake_writer
    end

    # The request behind `hold` has ended (answered, timed out, or its caller
    # gone). If it is still waiting in the queue it is taken back and never
    # sent; once the writer has started on it, it is sent in full, as a body
    # cannot stop part-way. If its response body is still arriving, the rest
    # of that body is thrown away as it comes, and the reader lets go of the
    # Hold at once.
    def withdraw(hold)
      hold.request_sent if @requests.reject! { |outgoing| outgoing.hold.equal?(hold) }
      return unless @arriving.equal?(hold)

      @reader.drop_body
      @arriving = nil
      hold.release
    end

    # Tells the client why, then drops the connection once that has gone out.
    # Nothing queued after this is sent.
    def hang_up(reason)
      send_message(JSON.dump(type: "error", message: reason))
      @closing = true
      wake_writer
    end

    # --- what the requests in flight hold ----------------------------------------

    # Waits up to `within` seconds for room for one more request whose
    # envelope and body come to `bytes`: a place among the requests in
    # flight, and room for the bytes in this tunnel’s share and in the budget. Returns a Hold, or nil
    # when there was no room in time, too many requests are already waiting,
    # or the tunnel closed meanwhile.
    def admit(bytes, within:)
      return nil if @closed || @waiting >= @limits.in_flight

      @waiting += 1
      begin
        Async::Task.current.with_timeout(within) do
          @budget.wait until @closed || (@in_flight < @limits.in_flight && room_for?(bytes))
        end
      rescue Async::TimeoutError
        return nil
      ensure
        @waiting -= 1
      end
      return nil if @closed

      take(bytes)
      @in_flight += 1
      Hold.new(self, bytes)
    end

    def closed?
      @closed
    end

    # The rest is for Hold.

    def room_for?(bytes)
      @held_bytes + bytes <= @limits.held_bytes && @budget.room_for?(bytes)
    end

    def take(bytes)
      @held_bytes += bytes
      @budget.take(bytes)
    end

    def give(bytes)
      @held_bytes -= bytes
      @budget.give(bytes)
    end

    def finish(hold)
      @in_flight -= 1
      give(hold.bytes)
    end

    # --- liveness ----------------------------------------------------------------

    # Why the client should be dropped, or nil if there is no reason yet.
    def unresponsive(drop_after)
      now = @clock.call
      if now - @reader.last_read_at > drop_after
        "nothing has arrived from it for #{(now - @reader.last_read_at).round}s"
      elsif @ping_sent_at && now - @ping_sent_at > drop_after
        "it has neither answered a ping nor acknowledged anything for #{(now - @ping_sent_at).round}s"
      elsif @stalled_since && now - @stalled_since > drop_after
        "it has not acknowledged a request body for #{(now - @stalled_since).round}s"
      end
    end

    # Sends a ping, unless the last one is still waiting for its pong.
    def ping
      return if @ping_id

      @ping_id = SecureRandom.hex(8)
      @ping_sent_at = @clock.call
      send_message(JSON.dump(type: "ping", id: @ping_id))
    end

    # --- stopping ------------------------------------------------------------------

    # Ends the fiber serving this connection, which runs its cleanup and closes
    # the socket.
    def stop_serving
      @task&.cancel
    end

    # Stops the writer and the watch, and lets go of the bodies they held.
    # Anyone still waiting for room on this tunnel gives up.
    def stop
      @closed = true
      @closing = true
      [@writer, @watch].each { |task| task&.cancel }
      @sending&.hold&.release
      @sending = nil
      @arriving&.release
      @arriving = nil
      @requests.clear
      @budget.freed!
    end

    private

    def write
      loop do
        if (envelope = @messages.shift)
          @connection.send_text(envelope)
        elsif @closing
          break @connection.flush
        elsif @sending && window.positive?
          send_chunk
        elsif @sending.nil? && (outgoing = @requests.shift)
          begin_request(outgoing)
        else
          @stalled_since ||= @clock.call if @sending
          @connection.flush
          @wake.wait unless @woken
          @woken = false
        end
      end
    end

    def wake_writer
      @woken = true
      @wake.signal
    end

    def window
      Wire::WINDOW_BYTES - (@sent - @acked)
    end

    def begin_request(outgoing)
      @connection.send_text(outgoing.envelope)
      return outgoing.hold.request_sent if outgoing.body.empty?

      @sending = outgoing
      @offset = 0
      outgoing.hold.retain
    end

    def send_chunk
      body = @sending.body
      size = [Wire::CHUNK_BYTES, body.bytesize - @offset, window].min
      @connection.send_binary(body.byteslice(@offset, size))
      @offset += size
      @sent += size
      return if @offset < body.bytesize

      @sending.hold.request_sent
      @sending.hold.release
      @sending = nil
    end

    def pong(id)
      send_message(JSON.dump(type: "pong", id: id.is_a?(String) ? id[0, 64] : nil))
    end

    def answered(id)
      return unless @ping_id && id == @ping_id

      @ping_id = nil
      @ping_sent_at = nil
    end

    def acknowledged(bytes)
      raise Wire::Violation, "ack must count bytes as a whole number" unless bytes.is_a?(Integer)
      raise Wire::Violation, "ack of #{bytes} went backwards from #{@acked}" if bytes < @acked
      raise Wire::Violation, "ack of #{bytes} is more than the #{@sent} sent" if bytes > @sent
      return if bytes == @acked

      @acked = bytes
      @stalled_since = nil
      # Acks come from a client that is reading what we send. Its pong may be
      # queued behind a body on a slow link, so progress here restarts the
      # wait for it.
      @ping_sent_at = @clock.call if @ping_sent_at
      wake_writer
    end
  end
end
