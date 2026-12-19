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

require_relative "lib/auth"
require_relative "lib/budget"
require_relative "lib/connection_registry"
require_relative "lib/limited_framer"
require_relative "lib/request_broker"
require_relative "lib/roster"
require_relative "lib/tunnel"
require_relative "lib/wire"

module Socket2Me
  # The Rack app. config.ru creates one instance, and that instance holds all
  # of the server’s shared state: who is connected (the registry) and which
  # requests are waiting for an answer (the broker).
  #
  # Concurrency: this must run in ONE worker process with ONE reactor thread —
  # `falcon serve --count 1`, never `--threaded` or `--hybrid`. The registry,
  # the broker, the budget and each tunnel’s counters are plain objects with
  # no locks. That is sound only while every request and every tunnel runs as
  # a fiber on the same thread, because one fiber gives way to another only
  # when it waits (on I/O, a timer, a promise, a queue or a condition) and
  # nothing here waits part-way through changing them. A second thread removes
  # that guarantee, and a second worker would have its own registry with no
  # idea who is connected to the first. The launch command is the Dockerfile’s
  # CMD.
  class App
    # Answered before any routing. kamal-proxy’s healthcheck arrives without a
    # user subdomain in Host and would otherwise fall through to a 503. /up is
    # Kamal’s default probe path, so deploy.yml needs no healthcheck override;
    # the cost is that /up on any user’s subdomain is answered here rather than
    # forwarded — a reserved path, noted in the client’s example config.
    HEALTH_PATH = "/up"

    # Where tunnel clients connect. Also reserved on every subdomain.
    WEBSOCKET_PATH = "/ws"

    # How long an inbound request waits for the tunnel client to answer. The
    # proxy’s response_timeout in config/deploy.yml must stay above this.
    RESPONSE_TIMEOUT = 30

    # The largest message accepted from a peer that has not logged in yet.
    # A `ready` message is well under this.
    PRE_AUTH_MESSAGE_BYTES = 4096

    # What `deliver_response` is given when a response body was announced and
    # there was no room to hold it: a 502, as the local app has already run.
    NO_ROOM = :no_room

    # Response headers a tunnel client may not set. The hop-by-hop ones describe
    # the client’s connection to the local app, not ours to the caller, and the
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

    MB = 1024 * 1024

    # The longest log line, in bytes, before it is cut short.
    LOG_LINE_BYTES = 1000

    # `response_timeout` is there for the tests; see RESPONSE_TIMEOUT.
    def initialize(response_timeout: RESPONSE_TIMEOUT)
      @response_timeout = response_timeout
      @registry = ConnectionRegistry.new
      @broker = RequestBroker.new

      # Memory. Every body the server holds, request or response, is counted
      # against the budget, which is shared by all tunnels, and against its own
      # tunnel’s share. Bodies are the only large things the server holds, and
      # the container’s memory limit in config/deploy.yml assumes these
      # defaults.
      @budget = Budget.new(Integer(ENV.fetch("S2M_MAX_HELD_BYTES", 64 * MB)))
      @max_body_bytes = Integer(ENV.fetch("S2M_MAX_BODY", 10 * MB))
      @tunnel_limits = Tunnel::Limits.new(
        envelope_bytes: Wire::ENVELOPE_BYTES,
        body_bytes: Integer(ENV.fetch("S2M_MAX_RESPONSE", 16 * MB)),
        in_flight: Integer(ENV.fetch("S2M_MAX_IN_FLIGHT", 64)),
        held_bytes: Integer(ENV.fetch("S2M_MAX_TUNNEL_BYTES", 16 * MB))
      )
      check_memory_limits
      # A request that finds its tunnel or the budget full waits this long for
      # room before it gets a 503.
      @queue_seconds = Float(ENV.fetch("S2M_QUEUE_SECONDS", 5))

      # How long an upgraded socket has to send a valid `ready`/auth message
      # before we drop it, and how many may be waiting to at once. Together
      # they bound what peers that never log in can cost. The fibers of those
      # waiting, oldest first.
      @auth_timeout = Float(ENV.fetch("S2M_AUTH_TIMEOUT", 10))
      @max_pending_logins = Integer(ENV.fetch("S2M_MAX_PENDING_LOGINS", 64))
      @pending_logins = {}

      # The server pings each client this often, and drops one that has
      # stopped answering for the liveness period (see Tunnel#start). A client
      # that has stopped reading (a laptop asleep, a stalled link) cannot
      # answer, and this is how the server finds out.
      @ping_seconds = Float(ENV.fetch("S2M_PING_SECONDS", 15))
      @liveness_seconds = Float(ENV.fetch("S2M_LIVENESS_SECONDS", 45))

      # Load the tokens now, so a missing or empty config stops the boot rather
      # than failing the first login. When they come from S2M_USERS (a Kamal
      # deploy) they must also match the committed roster exactly. Either
      # failure raises here: Falcon never brings the worker up, kamal-proxy’s
      # healthcheck never sees a 200, and the deploy fails.
      Auth.users
      Auth.verify_roster!(Roster.names) if Auth.from_env?

      # Build the logger now, so an invalid S2M_LOG_LEVEL also stops the boot.
      logger
    end

    def call(env)
      req = Rack::Request.new(env)

      return [200, { "content-type" => "text/plain" }, ["ok"]] if req.path_info == HEALTH_PATH
      return handle_websocket(env) if req.path_info == WEBSOCKET_PATH

      handle_http_ingress(req)
    rescue StandardError => e
      # Whatever went wrong, the caller learns nothing about it.
      logger.error "request failed: #{e.class}: #{e.message} #{e.backtrace&.first(5)&.join(" < ")}"
      json_error(500, "Internal error")
    end

    # The body of a tunnelled response, as handed to Rack. It holds on to the
    # request’s Hold until the server closes it, which happens once the body
    # has been written to the caller or the caller has gone; only then is the
    # memory it was counted against given back.
    class HeldBody
      def initialize(body, hold)
        @body = body
        @hold = hold.retain
      end

      def each
        yield @body
      end

      def close
        @hold&.release
        @hold = nil
      end
    end

    private

    # Each body must fit in its tunnel’s share, and the share in the budget;
    # otherwise a body could be admitted that can never be held.
    def check_memory_limits
      tunnel_bytes = @tunnel_limits.held_bytes
      return if tunnel_bytes.between?([@max_body_bytes, @tunnel_limits.body_bytes].max, @budget.limit)

      raise ArgumentError, "S2M_MAX_BODY and S2M_MAX_RESPONSE must each fit in S2M_MAX_TUNNEL_BYTES, " \
                           "and S2M_MAX_TUNNEL_BYTES in S2M_MAX_HELD_BYTES"
    end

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
    # could start a new line or steer a terminal is escaped (see Wire.printable),
    # and the line is kept to a sane length.
    def printable(message)
      text = message.to_s.b
      return Wire.printable(text) if text.bytesize <= LOG_LINE_BYTES

      "#{Wire.printable(text.byteslice(0, LOG_LINE_BYTES))}…"
    end

    # --- tunnel side: a client’s WebSocket -----------------------------------

    def handle_websocket(env)
      return json_error(426, "upgrade required") unless Async::WebSocket::Adapters::Rack.websocket?(env)

      # `extensions: nil` turns off permessage-deflate. With compression on, the
      # size caps would count compressed bytes, and a few kilobytes on the wire
      # can inflate to megabytes in memory. Uncompressed, a cap means what it
      # says. The cost is bandwidth between client and server.
      options = { handler: method(:limited_connection), extensions: nil }
      Async::WebSocket::Adapters::Rack.open(env, **options) do |connection|
        serve_client(connection)
      end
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
      username = logging_in { authenticate(connection) }
      return unless username

      connection.framer.strict = false
      tunnel = Tunnel.new(connection, username: username, limits: @tunnel_limits, budget: @budget)
      tunnel.start(Async::Task.current, ping_every: @ping_seconds, drop_after: @liveness_seconds)

      # Nothing waits between registering and queueing `ready`, so no request
      # can be queued ahead of it.
      replaced = @registry.register(username, tunnel)
      tunnel.send_message(JSON.dump(type: "ready", ok: true, protocol: Wire::VERSION))
      logger.info "user=#{username} registered and ready"
      # One tunnel per user. The older one is told why and dropped, rather than
      # left open and silently receiving nothing.
      replaced&.hang_up("replaced by a newer connection for this user")

      receive_responses(tunnel)
    rescue Wire::Violation, Protocol::WebSocket::ProtocolError => e
      logger.warn "dropping client user=#{username}: #{e.message}"
    rescue IOError, SystemCallError => e
      # The socket ended without a close frame: a laptop lid shut, a network
      # changed. Nothing went wrong on this side.
      logger.info "user=#{username} connection lost (#{e.class})"
    rescue StandardError => e
      trace = e.backtrace&.first(5)&.join(" < ")
      logger.error "websocket error for user=#{username}: #{e.class}: #{e.message} #{trace}"
    ensure
      if tunnel
        logger.warn "dropping client user=#{username}: #{tunnel.dropped}" if tunnel.dropped
        # Deregister first so new requests get a 503 instead of joining a queue
        # nobody will drain, then fail the ones already waiting on this client.
        @registry.deregister(username, tunnel)
        abandoned = @broker.abandon(tunnel)
        logger.warn "user=#{username} disconnected with #{abandoned} request(s) in flight" if abandoned.positive?
        tunnel.stop
      end
      logger.info "websocket closed for user=#{username}"
    end

    # Counts a peer as logging in while the block runs. Each one holds a
    # socket and its buffers, so their number is capped; at the cap, the one
    # that has waited longest is closed to make room. A real client logs in
    # within moments of connecting, so it is never the oldest for long, and
    # peers that connect and say nothing cannot keep it out.
    def logging_in
      task = Async::Task.current
      if @pending_logins.size >= @max_pending_logins
        oldest, = @pending_logins.shift
        logger.info "closing the connection that has waited longest to log in (#{@max_pending_logins} waiting)"
        oldest.cancel
      end
      @pending_logins[task] = true
      yield
    ensure
      @pending_logins.delete(task)
    end

    # Waits for the client’s `ready` message, bounded by the auth deadline so an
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

      unless ready["protocol"].is_a?(Integer) && ready["protocol"] == Wire::VERSION
        logger.warn "client speaks protocol #{ready["protocol"].inspect}, this server speaks #{Wire::VERSION}"
        return reject(connection, "this server needs a newer socket2me client (protocol #{Wire::VERSION})")
      end

      username, token = ready.values_at("username", "token")
      unless username.is_a?(String) && token.is_a?(String) && Auth.verify_token(username, token)
        logger.warn "unauthorized for user=#{username}"
        return reject(connection, "unauthorized")
      end

      username
    rescue Async::TimeoutError
      logger.warn "dropping a client that did not log in within #{@auth_timeout}s"
      nil
    rescue JSON::ParserError
      # The parser’s message quotes what it was given, which can be part of a
      # token. The class is enough.
      logger.warn "dropping a client whose login is not valid JSON"
      nil
    end

    def reject(connection, message)
      connection.send_text(JSON.dump(type: "error", message: message))
      connection.flush
      nil
    end

    # The read loop: this fiber is the only reader of the connection. Returns
    # when the client closes.
    def receive_responses(tunnel)
      while (message = tunnel.receive { |envelope| hold_for(envelope, tunnel) })
        envelope, = message
        logger.debug { "received message type=#{envelope["type"]} id=#{envelope["id"]}" }
        @broker.deliver_response(envelope["id"], message, tunnel) if envelope["type"] == "response"
      end
    end

    # A response has announced a body. It is held only if a request on this
    # tunnel is still waiting for it and there is room in the tunnel’s share
    # and the budget; returns that request’s Hold, with the bytes added. If
    # there is no room the request gets a 502 straight away, and the body is
    # read and thrown away.
    def hold_for(envelope, tunnel)
      return nil unless envelope["type"] == "response"

      hold = @broker.waiting_hold(envelope["id"], tunnel) or return nil
      return hold if hold.add?(envelope["body_bytes"])

      logger.warn "no room to hold a #{envelope["body_bytes"]}-byte response for user=#{tunnel.username}"
      @broker.deliver_response(envelope["id"], NO_ROOM, tunnel)
      nil
    end

    # --- public side: an inbound HTTP request --------------------------------

    def handle_http_ingress(req)
      # An upgrade request for anything but /ws has no body we can read to an
      # end, and nothing behind a tunnel can accept an upgrade.
      return json_error(400, "Bad request") if req.get_header("HTTP_UPGRADE")

      # Route by the Host header itself. Rack’s `req.host` would let a caller
      # override it with X-Forwarded-Host or `Forwarded: host=`, and no header
      # may choose the tunnel.
      host = req.get_header("HTTP_HOST").to_s.downcase.sub(/:\d+\z/, "")
      username = extract_username_from_host(host)
      tunnel = username && @registry.get(username)
      return no_client unless tunnel

      # Refuse an oversized body by its declared length before reading any of
      # it. kamal-proxy’s max_request_body is the first line of defense.
      declared = req.content_length&.to_i
      return too_large if declared && declared > @max_body_bytes

      # Room is claimed before a byte of the body is read: for the envelope
      # and the declared length, or the largest body allowed when there is
      # none (both corrected once the body is in). Under Falcon a request
      # without a body has no input at all.
      id = SecureRandom.uuid
      body_room = req.body ? declared || @max_body_bytes : 0
      envelope_room = request_envelope(id, req, body_room).bytesize
      return json_error(431, "Request headers too large") if envelope_room > Wire::REQUEST_ENVELOPE_BYTES

      hold = tunnel.admit(body_room + envelope_room, within: @queue_seconds)
      return tunnel.closed? ? no_client : busy unless hold

      begin
        relay(id, req, host, tunnel, hold)
      ensure
        tunnel.withdraw(hold)
        hold.release
      end
    end

    # Sends the request down the tunnel and waits for the answer. A caller who
    # gives up while the request is still queued takes it back with them (see
    # the ensure above): it is never sent.
    def relay(id, req, host, tunnel, hold)
      refusal = send_down(id, req, tunnel, hold)
      return refusal if refusal

      response = @broker.await_response(id, @response_timeout)
      leave_compression_to_the_local_app(req)
      answer(response, host, hold)
    rescue IOError, SystemCallError => e
      # Reading the body is the only thing here that talks to the caller, so
      # this is the caller going away before sending all of it: an upload
      # given up, or a dropped link. Nothing went wrong on this side.
      logger.info "caller went away during a request body (#{e.class})"
      json_error(400, "Request body incomplete")
    end

    # Reads the body and queues the request for the tunnel’s writer. Returns
    # nil, or the response for a request that cannot be sent. A method of its
    # own so that nothing here keeps the body once the writer has it: its
    # bytes stop being counted as soon as the writer has sent them.
    def send_down(id, req, tunnel, hold)
      body = read_body(req.body, req.content_length&.to_i)
      return too_large unless body

      envelope = request_envelope(id, req, body.bytesize)
      hold.shrink_to(body.bytesize + envelope.bytesize)

      # Reading the body waits on the network, and the client may have dropped
      # or been replaced in the meantime. Nothing from here to `send_request`
      # waits, so the request cannot be handed to a tunnel that has already
      # been torn down.
      return no_client unless @registry.get(tunnel.username).equal?(tunnel)

      @broker.register(id, tunnel, hold)
      tunnel.send_request(envelope, body, hold)
      nil
    end

    # Falcon’s ContentEncoding middleware gzips a response itself when the
    # caller accepts gzip and the content type looks like text. It does that in
    # the reactor, and a tunnelled body is handed over in one piece, so a large
    # one would stall every other tunnel and request until it was compressed.
    # The middleware looks for Accept-Encoding on the request as it arrived,
    # after the app has answered; removing it there leaves the response as the
    # local app sent it. The local app has had the header (it went out in the
    # envelope) and has compressed or not as it chose.
    def leave_compression_to_the_local_app(req)
      req.get_header("protocol.http.request")&.headers&.delete("accept-encoding")
    end

    def answer(response, host, hold)
      case response
      when nil
        json_error(504, "Upstream client timeout")
      when RequestBroker::DISCONNECTED
        json_error(502, "Client disconnected")
      when NO_ROOM
        # The local app has already run the request, so the caller must not
        # be invited to retry it.
        json_error(502, "No room to hold the response")
      else
        client_response(*response, host, hold)
      end
    end

    # Expecting <username>.<domain>: the first label of a host with at least
    # three. kamal-proxy only routes the hostnames in config/deploy.yml, so
    # anything else never reaches us — but validate the label against the
    # roster charset anyway so an odd Host can’t turn into a surprising
    # registry lookup.
    def extract_username_from_host(host)
      labels = host.to_s.downcase.sub(/:\d+\z/, "").split(".")
      return nil if labels.length < 3

      user = labels.first
      user if user.match?(Roster::NAME)
    end

    # Reads the whole body, or returns nil if it is larger than allowed. A
    # body without a declared length is cut off one byte past the limit
    # instead of being read to its end.
    def read_body(input, declared)
      body = String.new(capacity: declared.to_i, encoding: Encoding::BINARY)
      return body unless input

      ceiling = @max_body_bytes + 1
      while body.bytesize < ceiling
        chunk = input.read(ceiling - body.bytesize)
        break if chunk.nil? || chunk.empty?

        body << chunk
      end
      return body if body.bytesize <= @max_body_bytes

      # The rest of the body will never be read. Closing the input says so;
      # left open, the server would wait for it to be read before taking the
      # next request on this connection.
      input.close
      nil
    end

    # The JSON half of a request message. Paths and header values are bytes, so
    # they go through Wire.text; the body travels separately.
    def request_envelope(id, req, body_bytes)
      JSON.dump(
        type: "request",
        id: id,
        method: req.request_method,
        path: Wire.text(req.fullpath),
        headers: request_headers(req.env),
        remote_addr: caller_address(req),
        body_bytes: body_bytes
      )
    end

    # Every request header, with Rack’s HTTP_FOO_BAR names turned back into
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
    # the address of the connection it accepted, as the last entry of the last
    # X-Forwarded-For line. The client passes this on to the local app, which
    # must never be led to believe a tunnelled request is local. Returns nil
    # when there is no usable address; the client decides what to do then,
    # and does not take our word that an address is public.
    #
    # The header lines are read from the request as it arrived, not from the
    # Rack env: Rack names X-Forwarded-For, X_Forwarded_For and
    # X-Forwarded_For all HTTP_X_FORWARDED_FOR and joins their values, and the
    # proxy passes the underscore spellings through untouched, so a caller
    # could append an address of their choosing.
    def caller_address(req)
      lines = req.get_header("protocol.http.request")&.headers.to_a
      line = lines.rfind { |name, _| name.casecmp?("x-forwarded-for") }&.last
      candidate = line.to_s.split(",").last.to_s.strip
      return nil if candidate.empty? || candidate.include?("/")

      IPAddr.new(candidate).to_s
    rescue IPAddr::Error
      nil
    end

    # Turns the client’s reply into a Rack response. The reply is checked rather
    # than trusted: anything malformed becomes a clean 502 here instead of a
    # broken response further down the stack.
    def client_response(envelope, body, host, hold)
      status = envelope["status"]
      return bad_response("status #{status.inspect}") unless status.is_a?(Integer) && (200..599).cover?(status)

      headers = response_headers(envelope["headers"], host)
      return bad_response("headers") unless headers
      return [status, headers, []] unless body

      # The length is the body’s own, never the client’s word.
      headers["content-length"] = body.bytesize.to_s
      [status, headers, HeldBody.new(body, hold)]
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
    rescue Wire::Violation
      nil
    end

    def header_value(value)
      bytes = Wire.header_value(value)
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
    rescue Protocol::HTTP::DuplicateHeaderError
      false
    end

    # Every user’s hostname is a subdomain of the same site, so a cookie set
    # with `Domain=socket2me.dev` would be sent to every other user’s tunnel.
    # A Domain attribute naming anything but this exact host is removed, which
    # leaves the cookie tied to the host that set it.
    #
    # The name and value are compared with anything around them trimmed:
    # spaces, tabs, and any other byte that is not printable ASCII, such as a
    # no-break space, which some browser might also choose to ignore.
    def confine_cookie(cookie, host)
      pair, *attributes = cookie.split(";")
      kept = attributes.reject do |attribute|
        name, value = attribute.split("=", 2)
        trimmed(name).casecmp?("domain") && trimmed(value).delete_prefix(".").downcase != host
      end
      [pair, *kept].join(";")
    end

    def trimmed(text)
      text.to_s.b.sub(/\A[^\x21-\x7e]+/n, "").sub(/[^\x21-\x7e]+\z/n, "")
    end

    def bad_response(reason)
      logger.warn "invalid response from client: #{reason}"
      json_error(502, "Invalid response from client")
    end

    def no_client
      json_error(503, "No active socket2me client for user")
    end

    # There was no room for the request in time: the client already has as
    # much outstanding as it is allowed, or the server is holding all the
    # bodies it can. Nothing has been sent to the local app, so the caller may
    # try again.
    def busy
      status, headers, body = json_error(503, "Tunnel busy")
      [status, headers.merge("retry-after" => "1"), body]
    end

    def too_large
      json_error(413, "Request entity too large")
    end

    def json_error(status, message)
      [status, { "content-type" => "application/json" }, [JSON.dump(error: message)]]
    end
  end
end
