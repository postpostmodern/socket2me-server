# frozen_string_literal: true

require "test_helper"
require "tunnel"

class TunnelTest < Minitest::Test
  Violation = Socket2Me::Tunnel::Violation

  def setup
    @connection = FakeConnection.new
    @limits = Socket2Me::Tunnel::Limits.new(envelope_bytes: 1000, body_bytes: 5000, in_flight: 3, in_flight_bytes: 100)
    @now = 0.0
    @tunnel = Socket2Me::Tunnel.new(@connection, username: "k7x2pq9wz3ma", limits: @limits, clock: -> { @now })
  end

  # --- reading ----------------------------------------------------------------

  def test_receives_an_envelope_without_a_body
    Sync do
      @connection.deliver({ "type" => "pong", "id" => "p1" })
      assert_equal [ { "type" => "pong", "id" => "p1" }, nil ], @tunnel.receive
    end
  end

  def test_receives_the_body_that_follows_its_envelope
    body = (0..255).map(&:chr).join.b
    Sync do
      @connection.deliver({ "type" => "response", "body_bytes" => body.bytesize }, body)
      envelope, received = @tunnel.receive
      assert_equal "response", envelope["type"]
      assert_equal body, received
    end
  end

  # The cap in force for each read is the small one for the JSON, then exactly
  # the announced size for the body: never more than what is expected next.
  def test_each_read_is_capped_at_what_is_expected_next
    Sync do
      @connection.deliver({ "type" => "response", "body_bytes" => 42 }, "x" * 42)
      @connection.deliver({ "type" => "pong" })
      2.times { @tunnel.receive }
      assert_equal [ 1000, 42, 1000 ], @connection.limits_at_read
    end
  end

  def test_a_body_of_zero_bytes_has_no_frame
    Sync do
      @connection.deliver({ "type" => "response", "body_bytes" => 0 })
      @connection.deliver({ "type" => "pong" })
      assert_equal [ { "type" => "response", "body_bytes" => 0 }, nil ], @tunnel.receive
      assert_equal "pong", @tunnel.receive.first["type"]
    end
  end

  def test_returns_nil_when_the_client_closes
    Sync do
      @connection.hang_up
      assert_nil @tunnel.receive
    end
  end

  def test_refuses_a_body_over_the_limit_without_reading_it
    Sync do
      @connection.deliver({ "type" => "response", "body_bytes" => 5001 })
      assert_raises(Violation) { @tunnel.receive }
      assert_equal [ 1000 ], @connection.limits_at_read
    end
  end

  def test_refuses_a_body_size_that_is_not_a_whole_number
    [ -1, 1.5, "10", [ 1 ], true ].each do |size|
      Sync do
        @connection.deliver({ "type" => "response", "body_bytes" => size })
        assert_raises(Violation, size.inspect) { @tunnel.receive }
      end
    end
  end

  def test_refuses_a_body_of_the_wrong_size_or_kind
    Sync do
      @connection.deliver({ "type" => "response", "body_bytes" => 10 }, "short")
      assert_raises(Violation) { @tunnel.receive }

      @connection.deliver({ "type" => "response", "body_bytes" => 4 })
      @connection.deliver_text("text")
      assert_raises(Violation) { @tunnel.receive }
    end
  end

  def test_refuses_an_envelope_that_is_not_a_json_object_in_a_text_frame
    Sync do
      @connection.deliver_binary("{}")
      assert_raises(Violation) { @tunnel.receive }

      @connection.deliver_text("[1,2,3]")
      assert_raises(Violation) { @tunnel.receive }

      @connection.deliver_text("not json")
      assert_raises(JSON::ParserError) { @tunnel.receive }
    end
  end

  # --- writing ----------------------------------------------------------------

  # Two fibers send at the same moment. Each envelope must be followed at once
  # by its own body, never by the other message's envelope.
  def test_an_envelope_and_its_body_are_written_back_to_back
    Sync do |task|
      serving = task.async do |serve|
        @tunnel.start(serve)
        sleep
      end
      task.async { @tunnel.send_message('{"n":1}', "body-one") }
      task.async { @tunnel.send_message('{"n":2}', "body-two") }
      task.async { @tunnel.send_message('{"n":3}') }
      sleep 0.01
      assert_equal [ [ :text, '{"n":1}' ], [ :binary, "body-one" ], [ :text, '{"n":2}' ], [ :binary, "body-two" ],
                     [ :text, '{"n":3}' ] ], @connection.written
      serving.stop
    end
  end

  def test_hang_up_tells_the_client_why_and_then_stops_serving
    Sync do |task|
      cleaned_up = false
      serving = task.async do |serve|
        @tunnel.start(serve)
        sleep
      ensure
        cleaned_up = true
        @tunnel.stop
      end
      @tunnel.hang_up("replaced by a newer connection")
      serving.wait
      assert cleaned_up
      assert_equal [ { "type" => "error", "message" => "replaced by a newer connection" } ], @connection.envelopes
    end
  end

  # --- how much the client owes us --------------------------------------------

  def test_reserve_stops_at_the_request_limit
    3.times { assert @tunnel.reserve(1) }
    refute @tunnel.reserve(1)
    @tunnel.release(1)
    assert @tunnel.reserve(1)
  end

  def test_reserve_stops_at_the_byte_limit
    assert @tunnel.reserve(60)
    refute @tunnel.reserve(60)
    assert @tunnel.reserve(40)
    assert_equal 100, @tunnel.in_flight_bytes
  end

  # A single request larger than the byte budget is still served when nothing
  # else is outstanding; otherwise it could never be.
  def test_a_lone_request_is_admitted_whatever_its_size
    assert @tunnel.reserve(5000)
    refute @tunnel.reserve(1)
  end

  def test_release_returns_what_reserve_took
    @tunnel.reserve(70)
    @tunnel.reserve(20)
    @tunnel.release(70)
    @tunnel.release(20)
    assert_equal 0, @tunnel.in_flight
    assert_equal 0, @tunnel.in_flight_bytes
  end

  def test_silence_is_measured_from_the_last_answer
    @now = 10.0
    assert_in_delta 10.0, @tunnel.silent_for
    @tunnel.heard!
    @now = 12.5
    assert_in_delta 2.5, @tunnel.silent_for
  end
end
