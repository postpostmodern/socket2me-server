# frozen_string_literal: true

require "test_helper"
require "async"
require "request_broker"

class RequestBrokerTest < Minitest::Test
  def setup
    @broker = Socket2Me::RequestBroker.new
    # Owners are compared by identity, so any two distinct objects will do.
    @owner = Object.new
    @other = Object.new
  end

  def test_delivers_response_to_the_waiter
    Sync do |task|
      @broker.register("abc", @owner)
      task.async { @broker.deliver_response("abc", { "status" => 200 }, @owner) }
      assert_equal({ "status" => 200 }, @broker.await_response("abc", 5))
    end
  end

  def test_resolution_before_wait_is_not_lost
    Sync do
      @broker.register("early", @owner)
      # deliver_response happens before anyone awaits; the promise stores it.
      @broker.deliver_response("early", { "status" => 201 }, @owner)
      assert_equal({ "status" => 201 }, @broker.await_response("early", 5))
    end
  end

  def test_times_out_without_a_response
    Sync do
      @broker.register("slow", @owner)
      assert_nil @broker.await_response("slow", 0.05)
    end
  end

  def test_unknown_id_returns_nil
    Sync do
      assert_nil @broker.await_response("missing", 0.05)
    end
  end

  def test_deliver_to_unknown_id_is_false
    assert_equal false, @broker.deliver_response("missing", {}, @owner)
  end

  def test_entry_is_cleaned_up_after_await
    Sync do
      @broker.register("once", @owner)
      @broker.deliver_response("once", { "ok" => true }, @owner)
      @broker.await_response("once", 1)
      # A second delivery finds no entry, proving the id was removed.
      assert_equal false, @broker.deliver_response("once", { "ok" => true }, @owner)
    end
  end

  # One tunnel must not be able to answer a request that was sent down another.
  def test_only_the_owner_can_deliver
    Sync do
      @broker.register("mine", @owner)
      assert_equal false, @broker.deliver_response("mine", { "status" => 200 }, @other)
      assert_nil @broker.await_response("mine", 0.05)
    end
  end

  def test_abandon_fails_the_owners_waiting_requests_at_once
    Sync do |task|
      @broker.register("a", @owner)
      @broker.register("b", @owner)
      task.async { assert_equal 2, @broker.abandon(@owner) }

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_equal Socket2Me::RequestBroker::DISCONNECTED, @broker.await_response("a", 5)
      assert_equal Socket2Me::RequestBroker::DISCONNECTED, @broker.await_response("b", 5)
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1
    end
  end

  # The decoy: another connection's request must be left waiting.
  def test_abandon_leaves_other_owners_alone
    Sync do
      @broker.register("theirs", @other)
      assert_equal 0, @broker.abandon(@owner)
      assert_nil @broker.await_response("theirs", 0.05)
    end
  end

  def test_abandon_does_not_overwrite_a_delivered_response
    Sync do
      @broker.register("done", @owner)
      @broker.deliver_response("done", { "status" => 200 }, @owner)
      @broker.abandon(@owner)
      assert_equal({ "status" => 200 }, @broker.await_response("done", 1))
    end
  end
end
