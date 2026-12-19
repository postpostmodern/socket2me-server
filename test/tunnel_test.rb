# frozen_string_literal: true

require "test_helper"
require "tunnel"

class TunnelTest < Minitest::Test
  Violation = Socket2Me::Wire::Violation
  Tunnel = Socket2Me::Tunnel
  CHUNK = Socket2Me::Wire::CHUNK_BYTES
  WINDOW = Socket2Me::Wire::WINDOW_BYTES
  MB = 1024 * 1024

  def setup
    @connection = FakeConnection.new
    @now = 0.0
    @budget = Socket2Me::Budget.new(6 * MB)
    @tunnel = tunnel_on(@connection)
  end

  # --- reading ----------------------------------------------------------------

  def test_receives_a_response_without_a_body
    bounded do
      @connection.deliver({ "type" => "response", "id" => "a", "body_bytes" => 0 })
      assert_equal [{ "type" => "response", "id" => "a", "body_bytes" => 0 }, nil], @tunnel.receive
    end
  end

  def test_receives_a_response_body_sent_in_chunks
    body = Random.bytes((CHUNK * 2) + 10)
    bounded do
      @connection.deliver({ "type" => "response", "id" => "a", "body_bytes" => body.bytesize }, body)
      assert_equal body, @tunnel.receive.last
    end
  end

  def test_returns_nil_when_the_client_closes
    bounded do
      @connection.hang_up
      assert_nil @tunnel.receive
    end
  end

  def test_a_protocol_violation_is_raised
    bounded do
      @connection.deliver_binary("stray")
      assert_raises(Violation) { @tunnel.receive }
    end
  end

  # The block is asked before the body is read; a refused body never comes back.
  def test_a_body_refused_by_the_block_is_skipped
    bounded do
      @connection.deliver({ "type" => "response", "id" => "a", "body_bytes" => 3 }, "abc")
      @connection.deliver({ "type" => "response", "id" => "b", "body_bytes" => 2 }, "ok")
      asked = []
      envelope, body = @tunnel.receive do |announced|
        asked << announced["id"]
        announced["id"] == "b" ? @tunnel.admit(0, within: 0) : nil
      end
      assert_equal %w[a b], asked
      assert_equal %w[b ok], [envelope["id"], body]
    end
  end

  # The reader holds on to the Hold while the body arrives, so the request
  # giving up meanwhile does not give back bytes still in use.
  def test_the_reader_holds_the_bytes_until_the_body_is_in
    bounded do |task|
      hold = @tunnel.admit(0, within: 0)
      assert hold.add?(6)
      @connection.deliver({ "type" => "response", "id" => "a", "body_bytes" => 6 })
      @connection.deliver_binary("abc")
      receiving = task.async { @tunnel.receive { hold } }
      sleep 0.01
      hold.release
      assert_equal 6, @budget.held, "bytes still arriving were given back"
      @connection.deliver_binary("def")
      receiving.wait
      assert_equal 0, @budget.held
      assert_equal 0, @tunnel.in_flight
    end
  end

  def test_pings_from_the_client_are_answered_and_not_returned
    bounded do |task|
      serve(task)
      @connection.deliver({ "type" => "ping", "id" => "x" * 100 })
      @connection.deliver({ "type" => "response", "id" => "a" })
      assert_equal "a", @tunnel.receive.first["id"]
      assert_equal [{ "type" => "pong", "id" => "x" * 64 }, nil], @connection.next_message
    end
  end

  # --- writing ----------------------------------------------------------------

  def test_a_request_body_goes_out_in_chunks_after_its_envelope
    body = Random.bytes((CHUNK * 2) + 10)
    bounded do |task|
      serve(task)
      @tunnel.send_request('{"type":"request","body_bytes":131082}', body, @tunnel.admit(body.bytesize, within: 0))
      assert_equal body, @connection.next_message.last
      assert_equal([CHUNK, CHUNK, 10], @connection.written.drop(1).map { |_, chunk| chunk.bytesize })
    end
  end

  # Two fibers send at the same moment, and every write gives way to other
  # fibers. Each envelope must still be followed at once by its own body.
  def test_requests_do_not_interleave
    bounded do |task|
      serve(task)
      [%w[1 body-one], %w[2 body-two], ["3", ""]].map do |n, body|
        hold = @tunnel.admit(0, within: 0)
        task.async { @tunnel.send_request(JSON.dump(n: n, body_bytes: body.bytesize), body, hold) }
      end.each(&:wait)
      3.times { @connection.next_message }
      assert_equal [[:text, '{"n":"1","body_bytes":8}'], [:binary, "body-one"], [:text, '{"n":"2","body_bytes":8}'],
                    [:binary, "body-two"], [:text, '{"n":"3","body_bytes":0}']], @connection.written
    end
  end

  # A message queued after a request still goes first, and one queued while
  # a body is going out goes between two of its chunks.
  def test_messages_go_ahead_of_requests_and_between_chunks
    body = "x" * (WINDOW + CHUNK)
    bounded do |task|
      @tunnel.send_request(JSON.dump(body_bytes: body.bytesize), body, @tunnel.admit(0, within: 0))
      @tunnel.send_message('{"type":"ready"}')
      serve(task)
      2.times { @connection.next_frame(:text) }
      (WINDOW / CHUNK).times { @connection.next_frame(:binary) }
      @tunnel.send_message('{"type":"ping","id":"p"}')
      assert_equal '{"type":"ping","id":"p"}', @connection.next_frame(:text)
      @connection.deliver({ "type" => "ack", "bytes" => CHUNK })
      task.async { @tunnel.receive }
      @connection.next_frame(:binary)
      assert_equal [:text, :text, *[:binary] * (WINDOW / CHUNK), :text, :binary], @connection.written.map(&:first)
      assert_equal '{"type":"ready"}', @connection.written.first.last
    end
  end

  # With nothing acknowledged the writer stops at the window, and an ack lets
  # it go on.
  def test_the_window_bounds_what_is_sent_and_not_acknowledged
    body = "x" * (WINDOW + CHUNK)
    bounded do |task|
      serve(task)
      @tunnel.send_request(JSON.dump(body_bytes: body.bytesize), body, @tunnel.admit(0, within: 0))
      @connection.next_frame(:text)
      (WINDOW / CHUNK).times { @connection.next_frame(:binary) }
      sleep 0.01
      assert_equal 1 + (WINDOW / CHUNK), @connection.written.length, "the writer went past the window"
      @connection.deliver({ "type" => "ack", "bytes" => CHUNK })
      task.async { @tunnel.receive }
      assert_equal CHUNK, @connection.next_frame(:binary).bytesize
    end
  end

  def test_acks_that_do_not_fit_what_was_sent_are_violations
    [-1, 1, 1.0, "0", nil].each do |bytes|
      bounded do
        @connection.deliver({ "type" => "ack", "bytes" => bytes })
        assert_raises(Violation, bytes.inspect) { @tunnel.receive }
      end
    end
  end

  def test_an_ack_cannot_go_backwards
    bounded do |task|
      serve(task)
      @tunnel.send_request('{"body_bytes":10}', "x" * 10, @tunnel.admit(0, within: 0))
      @connection.next_message
      @connection.deliver({ "type" => "ack", "bytes" => 5 })
      assert_raises(Violation) { @tunnel.receive }
    end
  end

  def test_a_withdrawn_request_is_never_sent
    bounded do |task|
      hold = @tunnel.admit(0, within: 0)
      @tunnel.send_request('{"n":1}', "body", hold)
      @tunnel.send_request('{"n":2}', "", @tunnel.admit(0, within: 0))
      @tunnel.withdraw(hold)
      serve(task)
      assert_equal({ "n" => 2 }, @connection.next_message.first)
    end
  end

  # The writer holds on to the request while it sends the body: the caller
  # giving up part-way does not give back bytes still being sent.
  def test_the_writer_holds_the_bytes_until_the_body_is_sent
    body = "x" * (WINDOW + CHUNK)
    bounded do |task|
      serve(task)
      hold = @tunnel.admit(body.bytesize, within: 0)
      @tunnel.send_request('{"body_bytes":1114112}', body, hold)
      @connection.next_frame(:text)
      @connection.next_frame(:binary)
      @tunnel.withdraw(hold)
      hold.release
      assert_equal body.bytesize, @budget.held
      ((WINDOW / CHUNK) - 1).times { @connection.next_frame(:binary) }
      @connection.deliver({ "type" => "ack", "bytes" => WINDOW })
      task.async { @tunnel.receive }
      @connection.next_frame(:binary)
      sleep 0
      assert_equal 0, @budget.held
    end
  end

  def test_hang_up_tells_the_client_why_and_then_stops_serving
    bounded do |task|
      serving = serve(task)
      @tunnel.send_request('{"n":1}', "", @tunnel.admit(0, within: 0))
      @tunnel.hang_up("replaced by a newer connection")
      serving.wait
      assert_equal [{ "type" => "error", "message" => "replaced by a newer connection" }], @connection.envelopes
    end
  end

  # --- what the requests in flight hold ----------------------------------------

  def test_admit_counts_a_place_and_the_bytes_until_released
    bounded do
      hold = @tunnel.admit(100, within: 0)
      assert_equal [1, 100, 100], [@tunnel.in_flight, @tunnel.held_bytes, @budget.held]
      hold.release
      assert_equal [0, 0, 0], [@tunnel.in_flight, @tunnel.held_bytes, @budget.held]
    end
  end

  def test_admit_waits_for_a_place_and_gives_up_in_time
    bounded do |task|
      holds = 3.times.map { @tunnel.admit(0, within: 0) }
      assert_nil @tunnel.admit(0, within: 0.01)

      waiting = task.async { @tunnel.admit(0, within: 2) }
      sleep 0.01
      holds.first.release
      assert waiting.wait, "a request waiting for a place was not let in when one came free"
    end
  end

  def test_admit_waits_for_room_in_the_tunnels_share
    bounded do |task|
      hold = @tunnel.admit(3 * MB, within: 0)
      assert_nil @tunnel.admit(2 * MB, within: 0.01)
      waiting = task.async { @tunnel.admit(2 * MB, within: 2) }
      sleep 0.01
      hold.shrink_to(MB)
      assert waiting.wait
    end
  end

  # The budget is shared: one tunnel’s bytes leave less for every other.
  def test_admit_waits_for_room_in_the_budget
    @budget = Socket2Me::Budget.new(4 * MB)
    mine = tunnel_on(FakeConnection.new)
    other = tunnel_on(FakeConnection.new)
    bounded do |task|
      held = other.admit(3 * MB, within: 0)
      assert_nil mine.admit(2 * MB, within: 0.01)
      waiting = task.async { mine.admit(2 * MB, within: 2) }
      sleep 0.01
      held.release
      assert waiting.wait
    end
  end

  # Waiting is not open-ended: beyond one waiter per place, the answer is no
  # at once.
  def test_only_so_many_requests_may_wait
    bounded do |task|
      3.times { @tunnel.admit(0, within: 0) }
      3.times { task.async { @tunnel.admit(0, within: 2) } }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_nil @tunnel.admit(0, within: 2)
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5
    end
  end

  def test_requests_waiting_for_room_give_up_when_the_tunnel_stops
    bounded do |task|
      3.times { @tunnel.admit(0, within: 0) }
      waiting = task.async { @tunnel.admit(0, within: 2) }
      sleep 0.01
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @tunnel.stop
      assert_nil waiting.wait
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5
      assert_nil @tunnel.admit(0, within: 0)
    end
  end

  def test_a_hold_grows_only_into_room_that_is_there
    bounded do
      hold = @tunnel.admit(3 * MB, within: 0)
      refute hold.add?(2 * MB)
      assert hold.add?(MB)
      assert_equal 4 * MB, @budget.held
    end
  end

  def test_stopping_lets_go_of_bodies_being_sent_and_received
    bounded do |task|
      serve(task)
      sending = @tunnel.admit(WINDOW * 2, within: 0)
      @tunnel.send_request('{"body_bytes":2097152}', "x" * (WINDOW * 2), sending)
      @connection.next_frame(:text)
      receiving = @tunnel.admit(0, within: 0)
      receiving.add?(10)
      @connection.deliver({ "type" => "response", "id" => "a", "body_bytes" => 10 }, "abc")
      task.async { @tunnel.receive { receiving } }
      sleep 0.01
      [sending, receiving].each(&:release)
      refute_equal 0, @budget.held
      @tunnel.stop
      assert_equal [0, 0], [@budget.held, @tunnel.in_flight]
    end
  end

  # --- liveness ----------------------------------------------------------------

  def test_a_client_that_sends_nothing_is_unresponsive
    assert_nil @tunnel.unresponsive(45)
    @now = 46.0
    assert_match(/nothing has arrived/, @tunnel.unresponsive(45))
  end

  def test_anything_arriving_counts_even_part_of_a_body
    bounded do |task|
      @connection.deliver({ "type" => "response", "id" => "a", "body_bytes" => 2 })
      @now = 40.0
      @connection.deliver_binary("a")
      task.async { @tunnel.receive }
      sleep 0.01
      @now = 80.0
      assert_nil @tunnel.unresponsive(45)
    end
  end

  def test_an_unanswered_ping_makes_a_client_unresponsive
    bounded do |task|
      serve(task)
      @tunnel.ping
      ping, = @connection.next_message
      @now = 30.0
      @connection.deliver({ "type" => "pong", "id" => "not the id" })
      @connection.deliver({ "type" => "response", "id" => "a" })
      @tunnel.receive
      @now = 50.0
      assert_match(/neither answered a ping nor acknowledged anything/, @tunnel.unresponsive(45))

      @connection.deliver({ "type" => "pong", "id" => ping["id"] })
      @connection.deliver({ "type" => "response", "id" => "b" })
      @tunnel.receive
      assert_nil @tunnel.unresponsive(45)
    end
  end

  # On a slow link the pong waits behind a body, but the acks show the client
  # is reading: ack progress restarts the wait for the pong.
  def test_acks_count_as_an_answer_while_a_pong_is_on_its_way
    body = "x" * (Socket2Me::Wire::ACK_BYTES * 2)
    bounded do |task|
      serve(task)
      @tunnel.send_request('{"body_bytes":524288}', body, @tunnel.admit(0, within: 0))
      @connection.next_frame(:text)
      @connection.next_frame(:binary)
      @tunnel.ping
      task.async { @tunnel.receive }
      @now = 40.0
      @connection.deliver({ "type" => "ack", "bytes" => CHUNK })
      sleep 0.01
      @now = 80.0
      assert_nil @tunnel.unresponsive(45)
      @now = 86.0
      refute_nil @tunnel.unresponsive(45)
    end
  end

  # A request’s own bytes are given back once the writer has sent them, or
  # when it is taken back unsent; its place lasts until it is let go.
  def test_a_requests_bytes_are_given_back_once_sent_and_its_place_kept
    bounded do |task|
      sent = @tunnel.admit(1000, within: 0)
      unsent = @tunnel.admit(500, within: 0)
      @tunnel.send_request("{}", "x" * 1000, sent)
      @tunnel.send_request("{}", "y" * 500, unsent)
      assert_equal 1500, @budget.held
      @tunnel.withdraw(unsent)
      assert_equal 1000, @budget.held
      serve(task)
      @connection.next_frame(:text)
      @connection.next_frame(:binary)
      sleep 0.01
      assert_equal [0, 2], [@budget.held, @tunnel.in_flight]
      [sent, unsent].each(&:release)
      assert_equal 0, @tunnel.in_flight
    end
  end

  # A request that ends while its response body is arriving lets the bytes
  # go at once; the rest of the body is thrown away and never returned.
  def test_withdrawing_a_request_drops_its_arriving_response_body
    bounded do |task|
      hold = @tunnel.admit(0, within: 0)
      assert hold.add?(6)
      @connection.deliver({ "type" => "response", "id" => "a", "body_bytes" => 6 })
      @connection.deliver_binary("abc")
      receiving = task.async { @tunnel.receive { hold } }
      sleep 0.01
      @tunnel.withdraw(hold)
      hold.release
      assert_equal [0, 0], [@budget.held, @tunnel.in_flight]
      @connection.deliver_binary("def")
      @connection.deliver({ "type" => "response", "id" => "b" })
      assert_equal "b", receiving.wait.first["id"]
    end
  end

  # Until its pong comes back, no second ping goes out.
  def test_one_ping_at_a_time
    bounded do |task|
      serve(task)
      2.times { @tunnel.ping }
      @connection.next_message
      sleep 0.01
      assert_equal(1, @connection.envelopes.count { |envelope| envelope["type"] == "ping" })
    end
  end

  # A client that answers pings but never acknowledges a body is not reading
  # it; the window has been shut for too long.
  def test_a_window_shut_too_long_makes_a_client_unresponsive
    body = "x" * (WINDOW + CHUNK)
    bounded do |task|
      serve(task)
      @tunnel.send_request('{"body_bytes":1114112}', body, @tunnel.admit(0, within: 0))
      @connection.next_frame(:text)
      (WINDOW / CHUNK).times { @connection.next_frame(:binary) }
      sleep 0.01
      @now = 30.0
      @connection.deliver({ "type" => "pong" })
      @connection.deliver({ "type" => "response", "id" => "a" })
      @tunnel.receive
      @now = 46.0
      assert_match(/not acknowledged/, @tunnel.unresponsive(45))

      @connection.deliver({ "type" => "ack", "bytes" => CHUNK })
      @connection.deliver({ "type" => "response", "id" => "b" })
      @tunnel.receive
      assert_nil @tunnel.unresponsive(45)
    end
  end

  # The watch itself: it pings on its timer, and stops serving once the
  # client is unresponsive.
  def test_the_watch_pings_and_drops
    bounded do |task|
      serving = serve(task, ping_every: 0.001, drop_after: 45)
      assert_equal "ping", @connection.next_message.first["type"]
      refute serving.finished?
      @now = 46.0
      serving.wait
      assert_match(/nothing has arrived/, @tunnel.dropped)
    end
  end

  private

  def tunnel_on(connection)
    limits = Tunnel::Limits.new(envelope_bytes: 1000, body_bytes: 4 * MB, in_flight: 3, held_bytes: 4 * MB)
    Tunnel.new(connection, username: "k7x2pq9wz3ma", limits: limits, budget: @budget, clock: -> { @now })
  end

  # Runs the tunnel’s writer and watch under a serving fiber, as App does.
  def serve(task, ping_every: 3600, drop_after: 3600)
    task.async do |serving|
      @tunnel.start(serving, ping_every: ping_every, drop_after: drop_after)
      sleep
    ensure
      @tunnel.stop
    end
  end
end
