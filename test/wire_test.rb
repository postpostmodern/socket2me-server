# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "protocol/websocket/message"
require "wire"

# Needs nothing from either repository but lib/wire.rb, so the same tests run
# against the same file on both sides.
class WireTest < Minitest::Test
  Wire = Socket2Me::Wire
  Violation = Wire::Violation
  EVERY_BYTE = (0..255).map(&:chr).join.b

  # Stands in for a WebSocket connection: hands out the messages it was given,
  # in order, and records the framer limit in force at each read.
  class Connection
    Framer = Struct.new(:limit)

    attr_reader :framer, :limits

    def initialize
      @framer = Framer.new(0)
      @messages = []
      @limits = []
    end

    def text(object)
      @messages << Protocol::WebSocket::TextMessage.new(object.is_a?(String) ? object : JSON.dump(object))
      self
    end

    def binary(bytes)
      @messages << Protocol::WebSocket::BinaryMessage.new(bytes.b)
      self
    end

    def read
      @limits << @framer.limit
      @messages.shift
    end

    def reads
      @limits.length
    end
  end

  # --- bytes and text ----------------------------------------------------------

  def test_any_bytes_survive_the_round_trip_through_json
    text = Wire.text(EVERY_BYTE)
    assert text.valid_encoding?
    assert_equal Encoding::UTF_8, text.encoding
    assert_equal EVERY_BYTE, Wire.bytes(JSON.parse(JSON.dump(text)))
  end

  def test_ascii_is_unchanged
    assert_equal "/webhooks/stripe?a=1", Wire.text("/webhooks/stripe?a=1".b)
  end

  # The bytes of “é” in UTF-8 (C3 A9) are carried as two characters and come
  # back as the same two bytes.
  def test_utf8_input_comes_back_as_the_same_bytes
    assert_equal "caf\xC3\xA9".b, Wire.bytes(Wire.text("café"))
  end

  def test_bytes_refuses_what_text_could_not_have_produced
    ["snow \u2603", "\u0100", nil, 5, ["a"]].each do |value|
      assert_raises(Violation, value.inspect) { Wire.bytes(value) }
    end
  end

  # --- header values -----------------------------------------------------------

  def test_a_header_value_comes_back_as_bytes
    assert_equal "caf\xE9".b, Wire.header_value(Wire.text("caf\xE9".b))
  end

  def test_a_tab_is_allowed_in_a_header_value
    assert_equal "a\tb".b, Wire.header_value("a\tb")
  end

  def test_control_characters_are_refused_in_a_header_value
    ["a\r\nInjected: yes", "a\nb", "a\rb", "a\u0000b", "a\u001Fb", "a\u007Fb", "\e[31m"].each do |value|
      assert_raises(Violation, value.inspect) { Wire.header_value(value) }
    end
  end

  # --- printable -----------------------------------------------------------------

  def test_printable_leaves_plain_ascii_alone
    assert_equal "user=k7x2pq9wz3ma [ok] ~", Wire.printable("user=k7x2pq9wz3ma [ok] ~")
  end

  # A line break would forge a log line; ESC and the direction overrides can
  # rewrite or reorder what a terminal shows.
  def test_printable_escapes_everything_else
    assert_equal "a\\x0Ab", Wire.printable("a\nb")
    assert_equal "\\x1B[31m", Wire.printable("\e[31m")
    assert_equal "\\xE2\\x80\\xAEevil", Wire.printable("\u202Eevil")
    assert_equal "\\xFF", Wire.printable("\xFF".b)
  end

  # --- reading: envelopes ------------------------------------------------------------

  def test_reads_an_envelope_without_a_body
    connection = Connection.new.text("type" => "pong", "id" => "p1")
    assert_equal [{ "type" => "pong", "id" => "p1" }, nil], reader(connection).read
  end

  def test_a_body_of_zero_bytes_has_no_chunks
    connection = Connection.new.text("type" => "response", "body_bytes" => 0).text("type" => "pong")
    reader = reader(connection)
    assert_equal [{ "type" => "response", "body_bytes" => 0 }, nil], reader.read
    assert_equal "pong", reader.read.first["type"]
  end

  def test_returns_nil_when_the_peer_closes
    assert_nil reader(Connection.new).read
  end

  def test_refuses_what_is_not_a_json_object_with_a_type
    ["not json", "[1,2,3]", "{}", '{"type":5}'].each do |text|
      assert_raises(Violation, text) { reader(Connection.new.text(text)).read }
    end
  end

  def test_refuses_a_body_size_that_is_not_a_whole_number
    [-1, 1.5, 0.0, "10", [1], true, nil].each do |size|
      connection = Connection.new.text("type" => "response", "body_bytes" => size)
      assert_raises(Violation, size.inspect) { reader(connection).read }
    end
  end

  # --- reading: bodies ------------------------------------------------------------------

  def test_a_body_in_chunks_comes_back_whole
    connection = Connection.new.text("type" => "response", "body_bytes" => 256)
    EVERY_BYTE.bytes.each_slice(100) { |slice| connection.binary(slice.pack("C*")) }
    envelope, body = reader(connection).read
    assert_equal "response", envelope["type"]
    assert_equal EVERY_BYTE, body
    assert_equal Encoding::BINARY, body.encoding
  end

  # The cap in force for each read is the envelope limit, then the next chunk
  # (never more than what remains), never less than a control message.
  def test_each_read_is_capped_at_what_may_come_next
    size = Wire::CHUNK_BYTES + 3000
    connection = Connection.new.text("type" => "response", "body_bytes" => size)
    connection.binary("x" * Wire::CHUNK_BYTES).binary("x" * 2000).binary("x" * 1000).text("type" => "pong")
    reader = Wire::Reader.new(connection, envelope_bytes: 500, body_bytes: size)
    reader.read
    reader.read
    assert_equal [500, Wire::CHUNK_BYTES, 3000, Wire::CONTROL_BYTES, 500], connection.limits
  end

  def test_a_control_message_is_returned_in_the_middle_of_a_body
    connection = Connection.new.text("type" => "response", "body_bytes" => 6)
    connection.binary("abc").text("type" => "ping", "id" => "1").binary("def")
    reader = reader(connection)
    assert_equal [{ "type" => "ping", "id" => "1" }, nil], reader.read
    assert_equal "abcdef", reader.read.last
  end

  def test_any_other_message_in_the_middle_of_a_body_is_a_violation
    connection = Connection.new.text("type" => "response", "body_bytes" => 6)
    connection.binary("abc").text("type" => "response", "body_bytes" => 0)
    assert_raises(Violation) { reader(connection).read }
  end

  def test_a_chunk_with_no_body_announced_is_a_violation
    assert_raises(Violation) { reader(Connection.new.binary("abc")).read }
  end

  def test_chunks_that_do_not_add_up_are_a_violation
    [["abcd"], ["", "abc"], ["ab", "cd"]].each do |chunks|
      connection = Connection.new.text("type" => "response", "body_bytes" => 3)
      chunks.each { |chunk| connection.binary(chunk) }
      assert_raises(Violation, chunks.inspect) { reader(connection).read }
    end
  end

  # The framer would stop this first; the reader does not rely on it.
  def test_a_chunk_over_the_chunk_size_is_a_violation
    size = Wire::CHUNK_BYTES + 1
    connection = Connection.new.text("type" => "response", "body_bytes" => size).binary("x" * size)
    assert_raises(Violation) { Wire::Reader.new(connection, envelope_bytes: 500, body_bytes: size).read }
  end

  def test_a_body_over_the_limit_is_refused_before_any_of_it_is_read
    connection = Connection.new.text("type" => "response", "body_bytes" => 5001).binary("x")
    assert_raises(Violation) { reader(connection).read }
    assert_equal 1, connection.reads
  end

  def test_a_control_message_never_has_a_body
    connection = Connection.new.text("type" => "ping", "body_bytes" => 3).binary("abc")
    assert_raises(Violation) { reader(connection).read }
  end

  def test_a_control_message_is_small
    connection = Connection.new.text("type" => "error", "message" => "x" * Wire::CONTROL_BYTES)
    assert_raises(Violation) { reader(connection).read }
  end

  # --- reading: refusing a body -------------------------------------------------

  # The block is asked before any chunk is read. A refused body is read and
  # thrown away, and its message never comes back.
  def test_a_refused_body_is_discarded_and_the_next_message_returned
    connection = Connection.new.text("type" => "response", "id" => "a", "body_bytes" => 6)
    connection.binary("abc").binary("def").text("type" => "response", "id" => "b", "body_bytes" => 2).binary("ok")
    asked = []
    reader = reader(connection)
    envelope, body = reader.read do |announced|
      asked << [announced["id"], connection.reads]
      announced["id"] == "b"
    end
    assert_equal [["a", 1], ["b", 4]], asked
    assert_equal %w[b ok], [envelope["id"], body]
  end

  # A body can be let go part-way: what arrived is dropped, the rest is read
  # and thrown away, and that message never comes back.
  def test_a_body_dropped_part_way_is_thrown_away
    connection = Connection.new.text("type" => "response", "id" => "a", "body_bytes" => 6)
    connection.binary("abc").text("type" => "ping", "id" => "p").binary("def")
    connection.text("type" => "response", "id" => "b", "body_bytes" => 2).binary("ok")
    reader = reader(connection)
    assert_equal "ping", reader.read.first["type"]
    reader.drop_body
    envelope, body = reader.read
    assert_equal %w[b ok], [envelope["id"], body]
  end

  def test_an_accepted_body_is_returned
    connection = Connection.new.text("type" => "response", "body_bytes" => 2).binary("ok")
    assert_equal "ok", reader(connection).read { true }.last
  end

  # --- reading: acknowledging ------------------------------------------------------

  # An ack is due every ACK_BYTES and at the end of each body, and always
  # counts everything read on the connection so far.
  def test_acks_come_every_ack_bytes_and_at_the_end_of_each_body
    chunk = Wire::CHUNK_BYTES
    first = Wire::ACK_BYTES + chunk + 10
    connection = Connection.new.text("type" => "request", "body_bytes" => first)
    ((Wire::ACK_BYTES / chunk) + 1).times { connection.binary("x" * chunk) }
    connection.binary("x" * 10).text("type" => "request", "body_bytes" => 5).binary("x" * 5)
    acks = []
    reader = Wire::Reader.new(connection, envelope_bytes: 500, body_bytes: first, ack: ->(total) { acks << total })
    2.times { reader.read }
    assert_equal [Wire::ACK_BYTES, first, first + 5], acks
  end

  def test_no_acks_without_a_callable
    connection = Connection.new.text("type" => "request", "body_bytes" => 2).binary("ok")
    assert_equal "ok", reader(connection).read.last
  end

  # --- reading: when something last arrived ----------------------------------------

  def test_every_chunk_counts_as_something_arriving
    now = 0.0
    connection = Connection.new.text("type" => "response", "body_bytes" => 2)
    connection.binary("a").binary("b")
    reader = Wire::Reader.new(connection, envelope_bytes: 500, body_bytes: 10, clock: -> { now += 1.0 })
    assert_equal 1.0, reader.last_read_at
    reader.read
    assert_equal 4.0, reader.last_read_at
  end

  private

  def reader(connection)
    Wire::Reader.new(connection, envelope_bytes: 500, body_bytes: 5000)
  end
end
