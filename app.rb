# frozen_string_literal: true

require "rack"
require "json"
require "ipaddr"
require "async"
require "async/websocket"
require "async/websocket/adapters/rack"
require "protocol/http/headers"
require "securerandom"
require "logger"

require_relative "./lib/connection_registry"
require_relative "./lib/request_broker"
require_relative "./lib/limited_framer"
require_relative "./lib/tunnel"
require_relative "./lib/wire"
require_relative "./lib/middleware/auth"
require_relative "./lib/roster"

module Socket2Me
  # The Rack app. config.ru creates one instance, and that instance holds all
  # of the server's shared state: who is connected (the registry) and which
  # requests are waiting for an answer (the broker).
  #
  # Concurrency: this must run as ONE process with ONE reactor thread —
  # `falcon serve --count 1`, never `--threaded` or `--hybrid`. The registry,
  # the broker and each tunnel's counters are plain objects with no locks. That
  # is sound only while every request and every tunnel runs as a fiber on the
  # same thread, because one fiber gives way to another only when it waits (on
  # I/O, a timer, a promise or a queue) and nothing here waits part-way through
  # changing them. A second thread removes that guarantee, and a second process
  # would have its own registry with no idea who is connected to the first. The
  # launch command is the Dockerfile's CMD.
  class App
    # Answered before any routing. kamal-proxy's healthcheck arrives without a
    # user subdomain in Host and would otherwise fall through to a 503. /up is
    # Kamal's default probe path, so deploy.yml needs no healthcheck override;
    # the cost is that /up on any user's subdomain is answered here rather than
    # forwarded — a reserved path, noted in the client's example config.
    HEALTH_PATH = "/up"

    # Where tunnel clients connect. Also reserved on every subdomain.
    WEBSOCKET_PATH = "/ws"

    # How long an inbound request waits for the tunnel client to answer. The
    # proxy's response_timeout in config/deploy.yml must stay above this.
    RESPONSE_TIMEOUT = 30

    # The largest message accepted from a peer that has not logged in yet.
    # A `ready` message is well under this.
    PRE_AUTH_MESSAGE_BYTES = 4096

    # The largest request envelope (method, path and headers as JSON) the
    # server will send to a client. The client refuses anything bigger.
    REQUEST_ENVELOPE_BYTES = 256 * 1024

    # Response headers a tunnel client may not set. The hop-by-hop ones describe
    # the client's connection to the local app, not ours to the caller, and the
    # server works out content-length from the body it actually sends.
    DROPPED_RESPONSE_HEADERS = %w[
      connection
      content-length
      keep-alive
      proxy-authenticate
      proxy-authorization
      public
      te
      trailer
      transfer-encoding
      upgrade
    ].freeze

    HEADER_NAME = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
    CONTROL_BYTE = /[\x00-\x1f\x7f]/n
    # Characters that must not reach a log line or a terminal as they are:
    # ASCII and C1 controls, line and paragraph separators, and the Unicode
    # direction overrides.
    UNPRINTABLE = /[\u0000-\u001f\u007f-\u009f  ‪-‮⁦-⁩]/

    def initialize
      @registry = ConnectionRegistry.new
      @broker = RequestBroker.new
      @max_body_bytes = Integer(ENV.fetch("S2M_MAX_BODY", 10 * 1024 * 1024))
      @tunnel_limits = Tunnel::Limits.new(
        # The JSON part of a message from a client: a status and headers.
        envelope_bytes: Integer(ENV.fetch("S2M_MAX_ENVELOPE", 64 * 1024)),
        # The body of a response from a client.
        body_bytes: Integer(ENV.fetch("S2M_MAX_RESPONSE", 25 * 1024 * 1024)),
        # How much one client may have outstanding before callers get a 503.
        in_flight: Integer(ENV.fetch("S2M_MAX_IN_FLIGHT", 32)),
        in_flight_bytes: Integer(ENV.fetch("S2M_MAX_IN_FLIGHT_BYTES", 32 * 1024 * 1024))
      )
      # How long an upgraded socket has to send a valid `ready`/auth message
      # before we drop it. Bounds slowloris-style pre-auth connection holding.
      @auth_timeout = Float(ENV.fetch("S2M_AUTH_TIMEOUT", 10))
      # The server pings each client this often, and drops one that has
      # answered nothing for the liveness period. A client that has stopped
      # reading (a laptop asleep, a stalled link) cannot answer a ping, and this
      # is how the server finds out.
      @ping_seconds = Float(ENV.fetch("S2M_PING_SECONDS", 15))
      @liveness_seconds = Float(ENV.fetch("S2M_LIVENESS_SECONDS", 45))

      # Load the tokens now, so a missing or empty config stops the boot rather
      # than failing the first login. When they come from S2M_USERS (a Kamal
      # deploy) they must also match the committed roster exactly. Either
      # failure raises here: Falcon never brings the worker up, kamal-proxy's
      # healthcheck never sees a 200, and the deploy fails.
      Auth.users
      Auth.verify_roster!(Roster.names) if Auth.from_env?

      # Build the logger now, so an invalid S2M_LOG_LEVEL also stops the boot.
      logger
    end

    def call(env)
      req = Rack::Request.new(env)

      return [ 200, { "content-type" => "text/plain" }, [ "ok" ] ] if req.path_info == HEALTH_PATH
      return handle_websocket(env) if req.path_info == WEBSOCKET_PATH

      handle_http_ingress(req)
    rescue StandardError => e
      # Whatever went wrong, the caller learns nothing about it.
      logger.error "request failed: #{e.class}: #{e.message}"
      json_error(500, "Internal error")
    end

    private

    def logger
      return @logger if defined?(@logger)

      log_device =
        if ENV["LOG_FILE"]
          File.open(ENV["LOG_FILE"], "a")
        else
          $stdout
        end
      # Write each line as it is logged. Ruby buffers stdout when it is a pipe,
      # which it is under Docker, so without this log lines arrive late and the
      # last ones before a crash or a kill are lost.
      log_device.sync = true
      @logger = Logger.new(log_device)
      # info by default: at debug every message from every client is logged,
      # including a ping from each one every 15 seconds.
      @logger.level = ENV.fetch("S2M_LOG_LEVEL", "info")
      @logger.progname = "socket2me"
      @logger.formatter = proc do |severity, datetime, progname, msg|
        "[#{datetime.iso8601}][#{progname}][#{severity}] #{printable(msg)}\n"
      end
      @logger
    end

    # Every log line passes through here. Usernames and error messages can carry
    # text chosen by whoever is on the other end of the socket, so anything that
    # could start a new line or steer a terminal is escaped, and the line is
    # kept to a sane length.
    def printable(message)
      text = message.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?")
      text = "#{text[0, 1000]}…" if text.length > 1000
      text.gsub(UNPRINTABLE) { |char| format("\\u{%04X}", char.ord) }
    end

    # --- tunnel side: a client's WebSocket -----------------------------------

    def handle_websocket(env)
      # `open` returns nil when the request is not a WebSocket upgrade.
      #
      # `extensions: nil` turns off permessage-deflate. With compression on, the
      # size caps would count compressed bytes, and a few kilobytes on the wire
      # can inflate to megabytes in memory. Uncompressed, a cap means what it
      # says. The cost is bandwidth between client and server.
      options = { handler: method(:limited_connection), extensions: nil }
      response = Async::WebSocket::Adapters::Rack.open(env, **options) do |connection|
        serve_client(connection)
      end

      response || json_error(426, "upgrade required")
    end

    # Builds the connection with LimitedFramer in front of it, in its strict
    # pre-login mode.
    def limited_connection(framer, protocol, extensions)
      limited = LimitedFramer.new(framer, PRE_AUTH_MESSAGE_BYTES, strict: true)
      Async::WebSocket::Connection.call(limited, protocol, extensions)
    end

    # Runs for the whole life of one tunnel, in the fiber Falcon gave this
    # request. Returning from here hangs up.
    def serve_client(connection)
      tunnel = nil
      username = authenticate(connection)
      return unless username

      connection.framer.strict = false
      tunnel = Tunnel.new(connection, username: username, limits: @tunnel_limits)
      tunnel.start(Async::Task.current)

      # Nothing waits between registering and queueing `ready`, so no request
      # can be queued ahead of it.
      replaced = @registry.register(username, tunnel)
      tunnel.send_message(JSON.dump(type: "ready", ok: true, protocol: Wire::VERSION))
      logger.info "user=#{username} registered and ready"
      # One tunnel per user. The older one is told why and dropped, rather than
      # left open and silently receiving nothing.
      replaced&.hang_up("replaced by a newer connection for this user")

      watch(tunnel)
      receive_messages(tunnel)
    rescue Tunnel::Violation, Protocol::WebSocket::ProtocolError => e
      logger.warn "dropping client user=#{username.inspect}: #{e.message}"
    rescue Async::TimeoutError
      logger.warn "dropping a client that did not log in within #{@auth_timeout}s"
    rescue JSON::ParserError
      # The parser's message quotes what it was given, which can be part of a
      # token or a body. The class is enough.
      logger.warn "dropping client user=#{username.inspect}: message is not valid JSON"
    rescue StandardError => e
      logger.error "websocket error: #{e.class}: #{e.message}"
    ensure
      if tunnel
        # Deregister first so new requests get a 503 instead of joining a queue
        # nobody will drain, then fail the ones already waiting on this client.
        @registry.deregister(username, tunnel)
        abandoned = @broker.abandon(tunnel)
        logger.warn "user=#{username} disconnected with #{abandoned} request(s) in flight" if abandoned.positive?
        tunnel.stop
      end
      logger.info "websocket closed for user=#{username.inspect}"
    end

    # Waits for the client's `ready` message, bounded by the auth deadline so an
    # unauthenticated peer cannot hold the socket open. Returns the username, or
    # nil after telling the client why not.
    #
    # Until this returns a username the framer is in strict mode: it accepts one
    # small, whole text frame and nothing else. The replies here are written
    # directly, because the client is not registered yet and this fiber is the
    # only one that can reach the connection.
    def authenticate(connection)
      message = Async::Task.current.with_timeout(@auth_timeout) { connection.read }
      return nil unless message

      ready = message.is_a?(Protocol::WebSocket::TextMessage) ? JSON.parse(message.buffer) : nil
      unless ready.is_a?(Hash) && ready["type"] == "ready"
        logger.warn "expected a ready message first"
        return reject(connection, "expected ready")
      end

      unless ready["protocol"] == Wire::VERSION
        logger.warn "client speaks protocol #{ready["protocol"].inspect}, this server speaks #{Wire::VERSION}"
        return reject(connection, "this server needs a newer socket2me client (protocol #{Wire::VERSION})")
      end

      username, token = ready.values_at("username", "token")
      unless username.is_a?(String) && token.is_a?(String) && Auth.verify_token(username, token)
        logger.warn "unauthorized for user=#{username.inspect}"
        return reject(connection, "unauthorized")
      end

      username
    end

    def reject(connection, message)
      connection.send_text(JSON.dump(type: "error", message: message))
      connection.flush
      nil
    end

    # Pings the client on a timer and drops it if it has stopped answering.
    def watch(tunnel)
      tunnel.spawn do
        loop do
          sleep @ping_seconds
          if tunnel.silent_for > @liveness_seconds
            logger.warn "user=#{tunnel.username} has not answered for #{tunnel.silent_for.round}s, dropping it"
            tunnel.stop_serving
            break
          end
          tunnel.send_message(JSON.dump(type: "ping", id: SecureRandom.hex(8)))
        end
      end
    end

    # The read loop: this fiber is the only reader of the connection. `receive`
    # returns nil when the client closes, which ends the loop.
    def receive_messages(tunnel)
      while (message = tunnel.receive)
        envelope, body = message
        logger.debug { "received message type=#{envelope["type"].inspect} id=#{envelope["id"].inspect}" }
        case envelope["type"]
        when "response"
          tunnel.heard!
          @broker.deliver_response(envelope["id"], [ envelope, body ], tunnel)
        when "pong"
          tunnel.heard!
        when "ping"
          id = envelope["id"]
          tunnel.send_message(JSON.dump(type: "pong", id: id.is_a?(String) ? id[0, 64] : nil))
        end
      end
    end

    # --- public side: an inbound HTTP request --------------------------------

    def handle_http_ingress(req)
      # An upgrade request for anything but /ws has no body we can read to an
      # end, and nothing behind a tunnel can accept an upgrade.
      return json_error(400, "Bad request") if req.get_header("HTTP_UPGRADE")

      # Route by the Host header itself. Rack's `req.host` would let a caller
      # override it with X-Forwarded-Host or `Forwarded: host=`, which is the
      # same hole the old X-S2M-Username header was: a header choosing the tunnel.
      host = req.get_header("HTTP_HOST").to_s.downcase.sub(/:\d+\z/, "")
      username = extract_username_from_host(host)
      return no_client unless username && @registry.get(username)

      # Reject an oversized body by its declared length before reading any of
      # it, then read at most one byte past the limit: a body sent without a
      # Content-Length is cut off there instead of being buffered whole.
      # kamal-proxy's max_request_body is the first line of defense.
      declared = req.content_length
      return too_large if declared && declared.to_i > @max_body_bytes

      body = read_body(req.body)
      return too_large if body.bytesize > @max_body_bytes

      # Look the tunnel up only now. Reading the body waits on the network, and
      # the client may have dropped or reconnected in the meantime. Nothing from
      # here to `send_message` waits, so the request cannot be handed to a
      # tunnel that has already been torn down.
      tunnel = @registry.get(username)
      return no_client unless tunnel

      id = SecureRandom.uuid
      envelope = request_envelope(id, req, body)
      return json_error(431, "Request headers too large") if envelope.bytesize > REQUEST_ENVELOPE_BYTES
      return busy unless tunnel.reserve(body.bytesize)

      begin
        @broker.register(id, tunnel)
        tunnel.send_message(envelope, body.empty? ? nil : body)
        answer(@broker.await_response(id, RESPONSE_TIMEOUT), host)
      ensure
        tunnel.release(body.bytesize)
      end
    end

    def answer(response, host)
      case response
      when nil
        json_error(504, "Upstream client timeout")
      when RequestBroker::DISCONNECTED
        json_error(502, "Client disconnected")
      else
        client_response(*response, host)
      end
    end

    # Expecting {username}.socket2me.dev. kamal-proxy only routes the hostnames
    # in config/deploy.yml, so anything else never reaches us — but validate the
    # label against the roster charset anyway so an odd Host can't turn into a
    # surprising registry lookup.
    def extract_username_from_host(host)
      labels = host.to_s.downcase.sub(/:\d+\z/, "").split(".")
      return nil if labels.length < 3

      user = labels.first
      user if user.match?(Roster::NAME)
    end

    # Under Rack 3 / protocol-rack (Falcon), rack.input is nil when the request
    # has no body.
    def read_body(input)
      body = String.new(encoding: Encoding::BINARY)
      return body unless input

      ceiling = @max_body_bytes + 1
      while body.bytesize < ceiling
        chunk = input.read(ceiling - body.bytesize)
        break if chunk.nil? || chunk.empty?

        body << chunk
      end
      body
    end

    # The JSON half of a request message. Paths and header values are bytes, so
    # they go through Wire.text; the body travels separately.
    def request_envelope(id, req, body)
      JSON.dump(
        type: "request",
        id: id,
        method: req.request_method,
        path: Wire.text(req.fullpath),
        headers: request_headers(req.env),
        remote_addr: caller_address(req),
        body_bytes: body.bytesize
      )
    end

    # Every request header, with Rack's HTTP_FOO_BAR names turned back into
    # Foo-Bar. Nothing is removed here: the client decides what its local app
    # may see, and strips the headers a caller could use to spoof trust.
    def request_headers(env)
      headers = {}
      env.each do |k, v|
        next unless k.start_with?("HTTP_")

        name = k.sub(/^HTTP_/, "").split("_").map(&:capitalize).join("-")
        headers[name] = Wire.text(v)
      end
      headers["Content-Type"] = Wire.text(env["CONTENT_TYPE"]) if env["CONTENT_TYPE"]
      headers["Content-Length"] = Wire.text(env["CONTENT_LENGTH"]) if env["CONTENT_LENGTH"]
      headers
    end

    # The address the request came from, as the proxy in front of us reports
    # it: kamal-proxy discards any X-Forwarded-For the caller sent and writes
    # the address of the connection it accepted. The client passes this on to
    # the local app, which must never be led to believe a tunnelled request is
    # local. Returns nil when there is no usable address; the client decides
    # what to do then, and does not take our word that an address is public.
    def caller_address(req)
      candidate = req.get_header("HTTP_X_FORWARDED_FOR").to_s.split(",").last.to_s.strip
      return nil if candidate.empty? || candidate.include?("/")

      IPAddr.new(candidate).to_s
    rescue IPAddr::Error
      nil
    end

    # Turns the client's reply into a Rack response. The reply is checked rather
    # than trusted: anything malformed becomes a clean 502 here instead of a
    # broken response further down the stack.
    def client_response(envelope, body, host)
      status = envelope["status"]
      return bad_response("status #{status.inspect}") unless status.is_a?(Integer) && (200..599).cover?(status)

      headers = response_headers(envelope["headers"], host)
      return bad_response("headers") unless headers

      [ status, headers, [ body || "" ] ]
    end

    # Returns Rack response headers, or nil if anything in them is not
    # acceptable. Values arrive as lists, one entry per header line, and a
    # header sent more than once (Set-Cookie, typically) leaves as a list too,
    # which Rack writes as one line per value.
    def response_headers(raw, host)
      return {} if raw.nil?
      return nil unless raw.is_a?(Hash)

      headers = {}
      raw.each do |name, value|
        name = name.to_s.downcase
        # Rack treats response keys starting with "rack." as instructions to
        # the server (rack.protocol, rack.hijack), not as headers.
        return nil unless name.match?(HEADER_NAME) && !name.start_with?("rack.")

        values = Array(value).map { |v| header_value(v) }
        next if DROPPED_RESPONSE_HEADERS.include?(name) || values.empty?

        values = values.map { |v| confine_cookie(v, host) } if name == "set-cookie"
        (headers[name] ||= []).concat(values)
      end
      return nil unless sendable?(headers)

      headers.transform_values { |values| values.length == 1 ? values.first : values }
    rescue Wire::Invalid
      nil
    end

    def header_value(value)
      bytes = Wire.bytes(value)
      raise Wire::Invalid, "control character in a header value" if bytes.match?(CONTROL_BYTE)

      bytes.ascii_only? ? bytes.force_encoding(Encoding::UTF_8) : bytes
    end

    # Some headers may appear only once (Content-Type, Location, …). The HTTP
    # library enforces that when it writes the response, by which point it is
    # too late for a clean error, so ask it now.
    def sendable?(headers)
      checked = Protocol::HTTP::Headers.new
      headers.each { |name, values| values.each { |value| checked.add(name, value) } }
      checked.to_h
      true
    rescue StandardError
      false
    end

    # Every user's hostname is a subdomain of the same site, so a cookie set
    # with `Domain=socket2me.dev` would be sent to every other user's tunnel.
    # A Domain attribute naming anything but this exact host is removed, which
    # leaves the cookie tied to the host that set it.
    def confine_cookie(cookie, host)
      pair, *attributes = cookie.split(";")
      kept = attributes.reject do |attribute|
        name, value = attribute.split("=", 2)
        name.to_s.strip.casecmp?("domain") && value.to_s.strip.delete_prefix(".").downcase != host
      end
      [ pair, *kept ].join(";")
    end

    def bad_response(reason)
      logger.warn "invalid response from client: #{reason}"
      json_error(502, "Invalid response from client")
    end

    def no_client
      json_error(503, "No active socket2me client for user")
    end

    # The client already has as much outstanding as it is allowed.
    def busy
      status, headers, body = json_error(503, "Tunnel busy")
      [ status, headers.merge("retry-after" => "1"), body ]
    end

    def too_large
      json_error(413, "Request entity too large")
    end

    def json_error(status, message)
      [ status, { "content-type" => "application/json" }, [ JSON.dump(error: message) ] ]
    end
  end
end
