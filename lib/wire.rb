# frozen_string_literal: true

module Socket2Me
  # What travels over a tunnel's WebSocket, and how HTTP's bytes fit into it.
  #
  # Every message is a small JSON "envelope" sent as a text frame:
  #
  #   {"type":"ready","username":…,"token":…,"protocol":2}        client → server
  #   {"type":"ready","ok":true,"protocol":2}                      server → client
  #   {"type":"request","id":…,"method":…,"path":…,"headers":{…},
  #    "remote_addr":…,"body_bytes":n}                             server → client
  #   {"type":"response","id":…,"status":…,"headers":{…},
  #    "body_bytes":n}                                             client → server
  #   {"type":"ping","id":…} / {"type":"pong","id":…}              either way
  #   {"type":"error","message":…}                                 server → client
  #
  # An HTTP body never goes inside the JSON. When an envelope says
  # `body_bytes: n` with n > 0, the very next message is one binary frame of
  # exactly n bytes: the body. That keeps the JSON small, so its size can be
  # capped tightly (parsing JSON can use many times its size in memory), and it
  # avoids base64.
  module Wire
    VERSION = 2

    class Invalid < StandardError; end

    module_function

    # JSON strings must be valid UTF-8, but an HTTP path or header value is just
    # bytes. Each byte is carried as the character with the same number
    # (ISO-8859-1), which survives JSON unchanged and converts back exactly.
    # Plain ASCII looks the same either way.
    def text(bytes)
      bytes.to_s.b.force_encoding(Encoding::ISO_8859_1).encode(Encoding::UTF_8)
    end

    # The reverse of `text`. Raises Invalid for anything `text` could not have
    # produced: a non-string, or a character above 255.
    def bytes(text)
      raise Invalid, "expected a string" unless text.is_a?(String)

      text.encode(Encoding::ISO_8859_1).force_encoding(Encoding::BINARY)
    rescue EncodingError
      raise Invalid, "string contains a character that is not a byte"
    end
  end
end
