# frozen_string_literal: true

require "async"
require "async/promise"

module Socket2Me
  # Correlates HTTP requests with responses arriving over WebSocket.
  #
  # Each in-flight request gets an Async::Promise. The ingress fiber suspends on
  # `await_response` (no thread is blocked); the WebSocket read-loop fiber
  # resolves the promise via `deliver_response`.
  #
  # Every request also records its owner: the registration of the connection it
  # was sent down. Only that connection may answer it, and if that connection
  # goes away its requests are failed at once rather than left to time out.
  #
  # There is no lock here on purpose. See the concurrency note on Socket2Me::App.
  class RequestBroker
    # What `await_response` returns when the owning connection closed first.
    DISCONNECTED = :disconnected

    Entry = Struct.new(:promise, :owner)

    def initialize
      @entries = {}
    end

    # Must be called before the request is sent, so that a fast reply always
    # finds its entry.
    def register(id, owner)
      @entries[id] = Entry.new(Async::Promise.new, owner)
    end

    # Returns the response payload, DISCONNECTED, or nil on timeout.
    def await_response(id, timeout_seconds)
      entry = @entries[id]
      return nil unless entry

      Async::Task.current.with_timeout(timeout_seconds.to_f) { entry.promise.wait }
    rescue Async::TimeoutError
      nil
    ensure
      @entries.delete(id)
    end

    def deliver_response(id, payload, owner)
      entry = @entries[id]
      return false unless entry&.owner.equal?(owner)

      entry.promise.resolve(payload)
      true
    end

    # Fails every request still waiting on the given connection. Returns how many.
    def abandon(owner)
      waiting = @entries.each_value.select { |entry| entry.owner.equal?(owner) }
      waiting.each { |entry| entry.promise.resolve(DISCONNECTED) }
      waiting.size
    end
  end
end
