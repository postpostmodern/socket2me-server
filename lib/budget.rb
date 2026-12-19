# frozen_string_literal: true

require "async"
require "async/condition"

module Socket2Me
  # The body bytes the server holds in memory, across every tunnel: request
  # bodies waiting to be sent or being sent, and response bodies arriving or
  # waiting to be written to the caller. Each tunnel also has a share of its
  # own (see Tunnel); a body is admitted only when both have room.
  #
  # One instance, shared by every tunnel. Like everything else here it relies
  # on running in a single reactor thread; see the note on Socket2Me::App.
  class Budget
    attr_reader :limit, :held

    def initialize(limit)
      @limit = limit
      @held = 0
      @freed = Async::Condition.new
    end

    def room_for?(bytes)
      @held + bytes <= @limit
    end

    def take(bytes)
      @held += bytes
    end

    def give(bytes)
      @held -= bytes
      freed!
    end

    # Wakes every fiber waiting in `wait`, to look again for room. Called when
    # bytes come back, and also when a tunnel frees a place among its requests
    # or closes, since what a waiter needs may be either.
    def freed!
      @freed.signal
    end

    # Waits until `freed!` is next called. Bound it with a timeout.
    def wait
      @freed.wait
    end
  end
end
