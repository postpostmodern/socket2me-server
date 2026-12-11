# frozen_string_literal: true

require "rack"
require "json"
require "async"
require "async/queue"
require "async/websocket"
require "async/websocket/adapters/rack"
require "securerandom"
require "base64"
require "logger"

require_relative "./lib/connection_registry"
require_relative "./lib/request_broker"
require_relative "./lib/limited_framer"
require_relative "./lib/middleware/auth"
require_relative "./lib/roster"

module Socket2Me
  # The Rack app. config.ru creates one instance, and that instance holds all
  # of the server's shared state: who is connected (the registry) and which
  # requests are waiting for an answer (the broker).
  #
  # Concurrency: this must run as ONE process with ONE reactor thread —
  # `falcon serve --count 1`, never `--threaded` or `--hybrid`. The registry and
  # broker are plain hashes with no locks. That is sound only while every
  # request and every tunnel runs as a fiber on the same thread, because one
  # fiber gives way to another only when it waits (on I/O, a timer, a promise or
  # a queue) and nothing here waits part-way through changing those hashes. A
  # second thread removes that guarantee, and a second process would have its
  # own registry with no idea who is connected to the first. The launch command
  # is the Dockerfile's CMD.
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

    # The largest message accepted from a peer that has not authenticated yet.
    # A `ready` message is well under this.
    PRE_AUTH_MESSAGE_BYTES = 4096

    # Response headers a tunnel client may not set. The hop-by-hop ones describe
    # the client's connection to the local app, not ours to the caller, and the
    # server works out content-length from the body it actually sends.
    DROPPED_RESPONSE_HEADERS = %w[
      connection
      content-length
      keep-alive
      proxy-authenticate
      proxy-authorization
      te
      trailer
      transfer-encoding
      upgrade
    ].freeze

    HEADER_NAME = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
    CONTROL_CHARACTER = /[\x00-\x1f\x7f]/

    def initialize
      @registry = ConnectionRegistry.new
      @broker = RequestBroker.new
      @max_body_bytes = Integer(ENV.fetch("S2M_MAX_BODY", 10 * 1024 * 1024))
      # The largest message accepted from an authenticated client. A response
      # travels as base64 inside JSON, so this allows a body of roughly 24MB.
      @max_message_bytes = Integer(ENV.fetch("S2M_MAX_MESSAGE", 32 * 1024 * 1024))
      # How long an upgraded socket has to send a valid `ready`/auth message
      # before we drop it. Bounds slowloris-style pre-auth connection holding.
      @auth_timeout = Integer(ENV.fetch("S2M_AUTH_TIMEOUT", 10))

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

    # Every log line passes through here. Usernames, message types and parser
    # errors all carry text chosen by whoever is on the other end of the socket,
    # so control characters are escaped (a newline would otherwise start a
    # forged log entry) and the line is kept to a sane length.
    def printable(message)
      text = message.to_s.scrub("?")
      text = "#{text[0, 1000]}…" if text.length > 1000
      text.gsub(CONTROL_CHARACTER) { |char| format("\\x%02X", char.ord) }
    end

    # --- tunnel side: a client's WebSocket -----------------------------------

    def handle_websocket(env)
      # `open` returns nil when the request is not a WebSocket upgrade.
      #
      # `extensions: nil` turns off permessage-deflate. With compression on, the
      # size cap would count compressed bytes, and a few kilobytes on the wire
      # can inflate to megabytes in memory. Uncompressed, the cap means what it
      # says. The cost is bandwidth between client and server.
      options = { handler: method(:limited_connection), extensions: nil }
      response = Async::WebSocket::Adapters::Rack.open(env, **options) do |connection|
        serve_client(connection)
      end

      response || json_error(426, "upgrade required")
    end

    # Builds the connection with a cap on incoming message size, starting at the
    # small pre-auth limit. See LimitedFramer.
    def limited_connection(framer, protocol, extensions)
      Async::WebSocket::Connection.call(LimitedFramer.new(framer, PRE_AUTH_MESSAGE_BYTES), protocol, extensions)
    end

    # Runs for the whole life of one tunnel, in the fiber Falcon gave this
    # request. Returning from here hangs up.
    def serve_client(connection)
      username = nil
      conn_info = nil
      writer = nil

      logger.info "websocket upgraded"
      username = authenticate(connection)
      return unless username

      connection.framer.limit = @max_message_bytes

      # A single writer fiber owns every write to this connection from here on.
      # Inbound requests and pong replies only enqueue, so messages go out whole
      # and in the order they were queued, without depending on how the
      # WebSocket library handles several fibers writing at once.
      outbound = Async::Queue.new
      writer = Async::Task.current.async do
        while (data = outbound.dequeue)
          connection.write(data)
          connection.flush
        end
      end

      # Nothing waits between these two lines, so no request can be queued ahead
      # of `ready`.
      conn_info = { connection: connection, outbound: outbound }
      @registry.register(username, conn_info)
      outbound.enqueue(JSON.dump(type: "ready", ok: true))
      logger.info "user=#{username} registered and ready"

      receive_messages(connection, conn_info)
    rescue StandardError => e
      logger.error "websocket error: #{e.class}: #{e.message}"
    ensure
      if conn_info
        # Deregister first so new requests get a 503 instead of joining a queue
        # nobody will drain, then fail the ones already waiting on this client.
        @registry.deregister(username, conn_info)
        abandoned = @broker.abandon(conn_info)
        logger.warn "user=#{username} disconnected with #{abandoned} request(s) in flight" if abandoned.positive?
      end
      writer&.stop
      logger.info "websocket closed for user=#{username.inspect}"
    end

    # Waits for the client's `ready` message, bounded by the auth deadline so an
    # unauthenticated peer cannot hold the socket open. Returns the username, or
    # nil after telling the client why not.
    #
    # The replies here are written directly. The client is not registered yet, so
    # this fiber is the only one that can reach the connection.
    def authenticate(connection)
      raw = Async::Task.current.with_timeout(@auth_timeout) { connection.read }
      return nil unless raw

      ready = JSON.parse(raw)
      unless ready.is_a?(Hash) && ready["type"] == "ready"
        logger.warn "expected a ready message first"
        return reject(connection, "expected ready")
      end

      username, token = ready.values_at("username", "token")
      unless username.is_a?(String) && token.is_a?(String) && Auth.verify_token(username, token)
        logger.warn "unauthorized for user=#{username.inspect}"
        return reject(connection, "unauthorized")
      end

      username
    end

    def reject(connection, message)
      connection.write(JSON.dump(type: "error", message: message))
      connection.flush
      nil
    end

    # The read loop: this fiber is the only reader of the connection. `read`
    # returns nil when the client closes, which ends the loop.
    def receive_messages(connection, conn_info)
      while (message = connection.read)
        payload = JSON.parse(message)
        next unless payload.is_a?(Hash)

        # Don't log full payloads: response messages carry base64 bodies
        # that may contain sensitive data. Log only type/id.
        logger.debug { "received message type=#{payload["type"].inspect} id=#{payload["id"].inspect}" }
        case payload["type"]
        when "response"
          @broker.deliver_response(payload["id"], payload, conn_info)
        when "ping"
          conn_info[:outbound].enqueue(JSON.dump(type: "pong", id: payload["id"]))
        end
      end
    end

    # --- public side: an inbound HTTP request --------------------------------

    def handle_http_ingress(req)
      # Route by the Host header itself. Rack's `req.host` would let a caller
      # override it with X-Forwarded-Host or `Forwarded: host=`, which is the
      # same hole the old X-S2M-Username header was: a header choosing the tunnel.
      username = extract_username_from_host(req.get_header("HTTP_HOST"))
      return no_client unless username && @registry.get(username)

      # Reject an oversized body by its declared length before reading any of
      # it, then read at most one byte past the limit: a body sent without a
      # Content-Length is cut off there instead of being buffered whole.
      # kamal-proxy's max_request_body is the first line of defense.
      declared = req.content_length
      return too_large if declared && declared.to_i > @max_body_bytes

      body = read_body(req.body)
      return too_large if body.bytesize > @max_body_bytes

      # Look the connection up only now. Reading the body waits on the network,
      # and the client may have dropped or reconnected in the meantime. Nothing
      # between this lookup and the enqueue waits, so the request cannot be
      # handed to a connection that has already been torn down.
      conn_info = @registry.get(username)
      return no_client unless conn_info

      id = SecureRandom.uuid
      @broker.register(id, conn_info)
      conn_info[:outbound].enqueue(
        JSON.dump(
          type: "request",
          id: id,
          method: req.request_method,
          path: req.fullpath,
          headers: request_headers(req.env),
          body_b64: Base64.strict_encode64(body)
        )
      )

      case (response = @broker.await_response(id, RESPONSE_TIMEOUT))
      when nil
        json_error(504, "Upstream client timeout")
      when RequestBroker::DISCONNECTED
        json_error(502, "Client disconnected")
      else
        client_response(response)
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

    # Every request header, with Rack's HTTP_FOO_BAR names turned back into
    # Foo-Bar. Nothing is removed here: the client decides what its local app
    # may see, and strips the headers a caller could use to spoof trust.
    def request_headers(env)
      headers = {}
      env.each do |k, v|
        next unless k.start_with?("HTTP_")

        name = k.sub(/^HTTP_/, "").split("_").map(&:capitalize).join("-")
        headers[name] = v
      end
      headers["Content-Type"] = env["CONTENT_TYPE"] if env["CONTENT_TYPE"]
      headers["Content-Length"] = env["CONTENT_LENGTH"] if env["CONTENT_LENGTH"]
      headers
    end

    # Turns the client's reply into a Rack response. The reply is checked rather
    # than trusted: anything malformed becomes a clean 502 here instead of a
    # broken response further down the stack.
    def client_response(response)
      status = Integer(response["status"], exception: false)
      return bad_response("status #{response["status"].inspect}") unless status && (200..599).cover?(status)

      headers = response_headers(response["headers"])
      return bad_response("headers") unless headers

      [ status, headers, [ Base64.strict_decode64(response["body_b64"].to_s) ] ]
    rescue ArgumentError
      bad_response("body is not base64")
    end

    # Returns Rack response headers, or nil if any name or value is not a valid
    # header. A header sent more than once (Set-Cookie, typically) arrives as an
    # array and leaves as an array, which Rack writes as one line per value.
    def response_headers(raw)
      return {} if raw.nil?
      return nil unless raw.is_a?(Hash)

      headers = {}
      raw.each do |name, value|
        name = name.to_s.downcase
        values = Array(value)
        return nil unless name.match?(HEADER_NAME)
        return nil unless values.all? { |v| v.is_a?(String) && !v.match?(CONTROL_CHARACTER) }
        next if DROPPED_RESPONSE_HEADERS.include?(name) || values.empty?

        (headers[name] ||= []).concat(values)
      end
      headers.transform_values { |values| values.length == 1 ? values.first : values }
    end

    def bad_response(reason)
      logger.warn "invalid response from client: #{reason}"
      json_error(502, "Invalid response from client")
    end

    def no_client
      json_error(503, "No active socket2me client for user")
    end

    def too_large
      json_error(413, "Request entity too large")
    end

    def json_error(status, message)
      [ status, { "content-type" => "application/json" }, [ JSON.dump(error: message) ] ]
    end
  end
end
