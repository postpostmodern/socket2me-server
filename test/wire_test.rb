# frozen_string_literal: true

require "test_helper"
require "wire"

class WireTest < Minitest::Test
  EVERY_BYTE = (0..255).map(&:chr).join.b

  def test_any_bytes_survive_the_round_trip_through_json
    text = Socket2Me::Wire.text(EVERY_BYTE)
    assert text.valid_encoding?
    assert_equal Encoding::UTF_8, text.encoding
    assert_equal EVERY_BYTE, Socket2Me::Wire.bytes(JSON.parse(JSON.dump(text)))
  end

  def test_ascii_is_unchanged
    assert_equal "/webhooks/stripe?a=1", Socket2Me::Wire.text("/webhooks/stripe?a=1".b)
  end

  # The bytes of "é" in UTF-8 (C3 A9) are carried as two characters and come
  # back as the same two bytes.
  def test_utf8_input_comes_back_as_the_same_bytes
    assert_equal "caf\xC3\xA9".b, Socket2Me::Wire.bytes(Socket2Me::Wire.text("café"))
  end

  def test_bytes_refuses_what_text_could_not_have_produced
    [ "snow ☃", "Ā", nil, 5, [ "a" ] ].each do |value|
      assert_raises(Socket2Me::Wire::Invalid, value.inspect) { Socket2Me::Wire.bytes(value) }
    end
  end
end
