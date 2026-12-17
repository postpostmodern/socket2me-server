# frozen_string_literal: true

require "test_helper"
require "rack/mock"
require "stringio"
require "tempfile"
require_relative "../app"

# The Rack app exercised directly. Where a test needs a connected client, the
# real Tunnel and the app's real read loop run over a FakeConnection, and a
# fiber plays the client: it takes each request the server writes and delivers
# a reply as if it had arrived over the WebSocket.
class AppTest < Minitest::Test
  USERS_FILE = File.expand_path("fixtures/server.yml", __dir__)
  ROSTER_FILE = File.expand_path("fixtures/users.yml", __dir__)
  USER = "k7x2pq9wz3ma"
  TOKEN = "opaque-token"
  OTHER = "m4q9zt2rv8nb"
  HOST = "#{USER}.socket2me.dev".freeze
  SETTINGS = %w[S2M_USERS S2M_USERS_PATH S2M_ROSTER_PATH S2M_MAX_BODY S2M_MAX_IN_FLIGHT S2M_PING_SECONDS
                S2M_LIVENESS_SECONDS S2M_AUTH_TIMEOUT S2M_LOG_LEVEL].freeze

  def setup
    @saved = ENV.to_h.slice(*SETTINGS)
    SETTINGS.each { |key| ENV.delete(key) }
    ENV["S2M_USERS_PATH"] = USERS_FILE
    Socket2Me::Auth.reset!
    @app = Socket2Me::App.new
    @rack = Rack::MockRequest.new(@app)
  end

  def teardown
    SETTINGS.each { |key| ENV.delete(key) }
    @saved.each { |key, value| ENV[key] = value }
    Socket2Me::Auth.reset!
  end

  # --- health and the WebSocket endpoint -------------------------------------

  def test_health_endpoint_answers_without_a_user_host
    res = @rack.get("/up", "HTTP_HOST" => "172.17.0.3:80")
    assert_equal 200, res.status
    assert_equal "ok", res.body
  end

  def test_health_endpoint_ignores_host_entirely
    assert_equal 200, @rack.get("/up", "HTTP_HOST" => HOST).status
  end

  # Used to hand Rack a nil response and crash.
  def test_plain_request_to_ws_is_426
    res = @rack.get("/ws", "HTTP_HOST" => HOST)
    assert_equal 426, res.status
    assert_equal({ "error" => "upgrade required" }, JSON.parse(res.body))
  end

  # --- boot ------------------------------------------------------------------

  def test_boot_fails_when_no_users_are_configured
    ENV["S2M_USERS_PATH"] = "/nonexistent/server.yml"
    Socket2Me::Auth.reset!
    err = assert_raises(ArgumentError) { Socket2Me::App.new }
    assert_match(/no users configured/, err.message)
  end

  def test_boot_fails_on_an_empty_users_file
    Tempfile.create([ "server", ".yml" ]) do |file|
      ENV["S2M_USERS_PATH"] = file.path
      Socket2Me::Auth.reset!
      assert_raises(ArgumentError) { Socket2Me::App.new }
    end
  end

  def test_boot_verifies_roster_when_s2m_users_is_set
    ENV["S2M_ROSTER_PATH"] = ROSTER_FILE
    ENV["S2M_USERS"] = "#{USER}:a" # OTHER has no token
    Socket2Me::Auth.reset!
    err = assert_raises(ArgumentError) { Socket2Me::App.new }
    assert_match(/without tokens: #{OTHER}/, err.message)
  end

  def test_boot_succeeds_when_s2m_users_matches_the_roster
    ENV["S2M_ROSTER_PATH"] = ROSTER_FILE
    ENV["S2M_USERS"] = "#{USER}:a,#{OTHER}:b"
    Socket2Me::Auth.reset!
    assert Socket2Me::App.new
  end

  # --- logging in ------------------------------------------------------------

  def test_login_registers_the_client_and_says_ready
    with_client do |connection|
      assert_equal({ "type" => "ready", "ok" => true, "protocol" => 2 }, login(connection))
      refute connection.framer.strict, "the framer must leave its pre-login mode"
      assert registry.get(USER)
    end
  end

  def test_wrong_credentials_are_refused_and_nothing_is_registered
    bad = [
      { "token" => "nope" }, { "token" => nil }, { "token" => "" }, { "token" => [ TOKEN ] },
      { "username" => "ghost" }, { "username" => nil }, { "username" => [ USER ] },
    ]
    bad.each do |change|
      with_client do |connection|
        reply = login(connection, change)
        assert_equal({ "type" => "error", "message" => "unauthorized" }, reply, change.inspect)
        assert_nil registry.get(USER)
      end
    end
  end

  # A client from before bodies moved out of the JSON would misread everything.
  def test_a_client_speaking_another_protocol_is_told_to_update
    [ { "protocol" => 1 }, { "protocol" => nil }, { "protocol" => "2" } ].each do |change|
      with_client do |connection|
        reply = login(connection, change)
        assert_equal "error", reply["type"]
        assert_match(/newer socket2me client/, reply["message"])
        assert_nil registry.get(USER)
      end
    end
  end

  def test_anything_but_a_ready_message_first_is_refused
    with_client do |connection|
      connection.deliver({ "type" => "response", "id" => "x" })
      assert_equal "expected ready", connection.next_message.first["message"]
    end
    with_client do |connection|
      connection.deliver_binary("{}")
      assert_equal "expected ready", connection.next_message.first["message"]
    end
  end

  def test_a_peer_that_does_not_log_in_is_dropped_at_the_deadline
    ENV["S2M_AUTH_TIMEOUT"] = "0.05"
    with_client(app: Socket2Me::App.new) do |_connection, serving|
      sleep 0.2
      assert serving.finished?
    end
  end

  def test_a_second_login_replaces_the_first_and_tells_it_why
    Sync do |task|
      first = FakeConnection.new
      second = FakeConnection.new
      serving_first = task.async { @app.send(:serve_client, first) }
      login(first)
      serving_second = task.async { @app.send(:serve_client, second) }
      login(second)

      assert_match(/replaced by a newer connection/, first.next_message.first["message"])
      serving_first.wait
      assert registry.get(USER), "the newer client must still be registered"
    ensure
      serving_second&.stop
    end
  end

  def test_a_client_that_answers_pings_stays_and_one_that_does_not_is_dropped
    ENV["S2M_PING_SECONDS"] = "0.03"
    ENV["S2M_LIVENESS_SECONDS"] = "0.15"
    app = Socket2Me::App.new

    with_client(app: app) do |connection|
      login(connection)
      15.times do
        envelope, = connection.next_message
        connection.deliver({ "type" => "pong", "id" => envelope["id"] }) if envelope["type"] == "ping"
      end
      assert registry(app).get(USER), "a client answering pings was dropped"
    end

    with_client(app: app) do |connection, serving|
      login(connection)
      sleep 0.4
      assert_nil registry(app).get(USER), "a client answering nothing was kept"
      assert serving.finished?
    end
  end

  # A client can keep sending its own pings without reading a thing. Only an
  # answer to something we sent shows that it is still reading.
  def test_a_clients_own_pings_do_not_count_as_answers
    ENV["S2M_PING_SECONDS"] = "0.03"
    ENV["S2M_LIVENESS_SECONDS"] = "0.15"
    app = Socket2Me::App.new

    with_client(app: app) do |connection, serving|
      login(connection)
      20.times do
        connection.deliver({ "type" => "ping", "id" => "mine" })
        sleep 0.02
      end
      assert_nil registry(app).get(USER), "a client that only pings was kept"
      assert serving.finished?
    end
  end

  def test_a_client_breaking_the_protocol_is_dropped_and_deregistered
    with_client do |connection, serving|
      login(connection)
      connection.deliver({ "type" => "response", "id" => "x", "body_bytes" => 10**9 })
      serving.wait
      assert_nil registry.get(USER)
    end
  end

  # --- routing ---------------------------------------------------------------

  def test_unknown_user_host_is_503
    assert_equal 503, @rack.get("/webhooks/x", "HTTP_HOST" => HOST).status
  end

  def test_routes_by_host_to_the_connected_client
    with_tunnel(reply: { "status" => 201, "body" => "hi" }) do |seen|
      res = @rack.get("/webhooks/x?a=1", "HTTP_HOST" => HOST)
      assert_equal 201, res.status
      assert_equal "hi", res.body
      assert_equal "/webhooks/x?a=1", seen.first["path"]
      assert_equal "GET", seen.first["method"]
    end
  end

  # Each of these headers names a user who IS connected, while Host names one
  # who is not. If any of them still chose the tunnel, the request would be
  # delivered to OTHER; routed by Host alone it is a 503 and OTHER sees nothing.
  def test_headers_cannot_choose_the_tunnel
    spoofs = {
      "HTTP_X_S2M_USERNAME" => OTHER,
      "HTTP_X_FORWARDED_HOST" => "#{OTHER}.socket2me.dev",
      "HTTP_FORWARDED" => "host=#{OTHER}.socket2me.dev",
    }
    with_tunnel(OTHER) do |seen|
      spoofs.each do |header, value|
        res = @rack.get("/webhooks/x", "HTTP_HOST" => HOST, header => value)
        assert_equal 503, res.status, "#{header} re-routed the request"
      end
      assert_empty seen
    end
  end

  def test_extract_username_requires_three_labels
    assert_nil extract("socket2me.dev")
    assert_nil extract("localhost")
    assert_nil extract(nil)
  end

  def test_extract_username_strips_port_and_downcases
    assert_equal USER, extract("K7X2PQ9WZ3MA.socket2me.dev:443")
  end

  def test_extract_username_rejects_non_opaque_labels
    assert_nil extract("jason.socket2me.dev")
    assert_nil extract("k7x2-pq9wz3ma.socket2me.dev")
    assert_nil extract("_s2m.socket2me.dev")
  end

  def test_an_upgrade_request_for_an_ordinary_path_is_400
    with_tunnel do |seen|
      res = @rack.get("/webhooks/x", "HTTP_HOST" => HOST, "HTTP_UPGRADE" => "websocket")
      assert_equal 400, res.status
      assert_empty seen
    end
  end

  # --- what the client is sent ------------------------------------------------

  def test_request_envelope_carries_method_path_headers_and_body_size
    with_tunnel do |seen|
      @app.call(env_for("/hook?a=1", method: "POST", input: "payload", "CONTENT_TYPE" => "text/plain", "HTTP_X_SIG" => "abc"))
      request = seen.first
      assert_equal %w[body body_bytes headers id method path remote_addr type], request.keys.sort
      assert_equal [ "POST", "/hook?a=1", 7, "payload" ], request.values_at("method", "path", "body_bytes", "body")
      assert_equal "abc", request["headers"]["X-Sig"]
      assert_equal "text/plain", request["headers"]["Content-Type"]
    end
  end

  # The body travels as its own binary frame, untouched.
  def test_request_body_is_sent_as_bytes_not_inside_the_json
    every_byte = (0..255).map(&:chr).join.b
    with_tunnel do |seen, _tunnel, connection|
      @app.call(env_for("/hook", method: "POST", input: every_byte))
      assert_equal every_byte, seen.first["body"]
      kinds = connection.written.map(&:first)
      assert_equal %i[text binary], kinds
      refute_includes connection.written.first.last, "body_b64"
    end
  end

  # Under Falcon these arrive as binary strings and need not be valid UTF-8.
  # This used to raise while building the JSON and leave a broker entry behind.
  def test_bytes_that_are_not_utf8_are_relayed_exactly
    with_tunnel do |seen|
      env = env_for("/a", "HTTP_X_THING" => "caf\xFF".b)
      env["QUERY_STRING"] = "x=\xFF\xFE".b
      status, = @app.call(env)
      assert_equal 200, status
      assert_equal "caf\xFF".b, Socket2Me::Wire.bytes(seen.first["headers"]["X-Thing"])
      assert_equal "/a?x=\xFF\xFE".b, Socket2Me::Wire.bytes(seen.first["path"])
      assert_equal 0, broker.instance_variable_get(:@entries).size
    end
  end

  def test_the_callers_address_comes_from_the_proxy
    cases = {
      "203.0.113.9" => "203.0.113.9",
      "198.51.100.1, 203.0.113.9" => "203.0.113.9",
      " 2001:db8::1 " => "2001:db8::1",
      "203.0.113.9/24" => nil,
      "not an address" => nil,
      "" => nil,
      nil => nil,
    }
    with_tunnel do |seen|
      cases.each_key { |sent| @app.call(env_for("/x", **{ "HTTP_X_FORWARDED_FOR" => sent }.compact)) }
      assert_equal cases.values, seen.map { |request| request["remote_addr"] }
    end
  end

  def test_headers_too_large_to_relay_are_431
    with_tunnel do |seen|
      status, = @app.call(env_for("/x", "HTTP_X_BIG" => "x" * 300_000))
      assert_equal 431, status
      assert_empty seen
    end
  end

  # --- request bodies --------------------------------------------------------

  def test_declared_oversized_body_is_413
    with_small_body_limit do |app|
      with_tunnel(app: app) do |seen|
        status, = app.call(env_for("/x", method: "POST", input: "x" * 101))
        assert_equal 413, status
        assert_empty seen
      end
    end
  end

  # No Content-Length to check, so the body has to be measured as it is read.
  def test_oversized_body_without_content_length_is_413
    with_small_body_limit do |app|
      with_tunnel(app: app) do |seen|
        env = env_for("/x", method: "POST", input: "x" * 5000)
        env.delete("CONTENT_LENGTH")
        input = CountingInput.new(env["rack.input"])
        env["rack.input"] = input
        status, = app.call(env)
        assert_equal 413, status
        assert_empty seen
        # Stopped one byte past the limit rather than reading all 5000.
        assert_equal 101, input.bytes_read
      end
    end
  end

  def test_body_at_the_limit_is_forwarded
    with_small_body_limit do |app|
      with_tunnel(app: app) do |seen|
        status, = app.call(env_for("/x", method: "POST", input: "x" * 100))
        assert_equal 200, status
        assert_equal "x" * 100, seen.first["body"]
      end
    end
  end

  def test_request_without_a_body_is_forwarded_with_no_body_frame
    with_tunnel do |seen, _tunnel, connection|
      env = env_for("/x")
      env["rack.input"] = nil # what protocol-rack passes for a bodyless request
      status, = @app.call(env)
      assert_equal 200, status
      assert_equal 0, seen.first["body_bytes"]
      assert_equal [ :text ], connection.written.map(&:first)
    end
  end

  # --- how much one client may have outstanding -------------------------------

  def test_requests_beyond_the_in_flight_limit_are_turned_away_at_once
    ENV["S2M_MAX_IN_FLIGHT"] = "2"
    app = Socket2Me::App.new
    with_tunnel(app: app, reply: nil) do |seen, tunnel|
      Sync do |task|
        waiting = 2.times.map { task.async { app.call(env_for("/slow")) } }
        sleep 0.01
        status, headers, body = app.call(env_for("/one-too-many"))
        assert_equal 503, status
        assert_equal "1", headers["retry-after"]
        assert_equal({ "error" => "Tunnel busy" }, JSON.parse(body.first))
        assert_equal %w[/slow /slow], seen.map { |request| request["path"] }

        # Whatever ends a request, its place is given back.
        waiting.each(&:stop)
        assert_equal 0, tunnel.in_flight
        assert_equal 0, tunnel.in_flight_bytes
      end
    end
  end

  # --- the client's reply ----------------------------------------------------

  def test_invalid_status_is_502
    [ 99_999, 0, 99, 101, 199, 600, "200", "abc", nil, [ 200 ], 200.5 ].each do |status|
      with_tunnel(reply: { "status" => status }) do
        res = @rack.get("/x", "HTTP_HOST" => HOST)
        assert_equal 502, res.status, "status #{status.inspect} was passed through"
      end
    end
  end

  def test_response_body_arrives_as_sent
    every_byte = (0..255).map(&:chr).join.b
    with_tunnel(reply: { "body" => every_byte }) do
      _, _, body = @app.call(env_for("/x"))
      assert_equal [ every_byte ], body
    end
  end

  def test_unacceptable_headers_are_502
    bad = [
      { "X-Test" => [ "a\r\nInjected: yes" ] },
      { "X-Test" => [ "a\nb" ] },
      { "X-Te\r\nst" => [ "a" ] },
      { "X Test" => [ "a" ] },
      { "Set-Cookie" => [ "a=1", "b=2\r\nInjected: yes" ] },
      { "X-Test" => [ { "nested" => "hash" } ] },
      { "X-Test" => [ 5 ] },
      { "X-Test" => [ "snow ☃" ] },
      # Rack reads these as instructions, not headers.
      { "rack.protocol" => [ "websocket" ] },
      { "rack.hijack" => [ "x" ] },
      { "Rack.Hijack" => [ "x" ] },
      # Headers that may appear only once.
      { "Content-Type" => [ "text/plain", "text/html" ] },
      { "Location" => [ "/a", "/b" ] },
    ]
    bad.each do |headers|
      with_tunnel(reply: { "headers" => headers }) do
        status, response_headers, = @app.call(env_for("/x"))
        assert_equal 502, status, "#{headers.inspect} was passed through"
        refute response_headers.key?("injected")
      end
    end
  end

  def test_headers_that_are_not_a_hash_are_502
    with_tunnel(reply: { "headers" => [ "a", "b" ] }) do
      assert_equal 502, @rack.get("/x", "HTTP_HOST" => HOST).status
    end
  end

  def test_repeated_headers_stay_separate
    cookies = [ "a=1; Path=/", "b=2; Expires=Wed, 09 Jun 2027 10:18:14 GMT" ]
    with_tunnel(reply: { "headers" => { "Set-Cookie" => cookies } }) do
      _, headers, = @app.call(env_for("/x"))
      assert_equal cookies, headers["set-cookie"]
    end
  end

  def test_single_headers_are_lowercased_strings
    with_tunnel(reply: { "headers" => { "Content-Type" => [ "text/plain" ], "X-One" => "plain string" } }) do
      _, headers, = @app.call(env_for("/x"))
      assert_equal({ "content-type" => "text/plain", "x-one" => "plain string" }, headers)
    end
  end

  def test_header_bytes_above_ascii_arrive_as_sent
    with_tunnel(reply: { "headers" => { "X-Latin" => [ Socket2Me::Wire.text("caf\xE9".b) ] } }) do
      _, headers, = @app.call(env_for("/x"))
      assert_equal "caf\xE9".b, headers["x-latin"].b
    end
  end

  def test_client_cannot_set_content_length_or_hop_by_hop_headers
    sent = {
      "Content-Length" => [ "999" ], "Transfer-Encoding" => [ "chunked" ], "Connection" => [ "close" ],
      "Keep-Alive" => [ "timeout=5" ], "Public" => [ "GET" ], "Upgrade" => [ "h2c" ], "X-Kept" => [ "yes" ],
    }
    with_tunnel(reply: { "headers" => sent, "body" => "hello" }) do
      _, headers, body = @app.call(env_for("/x"))
      assert_equal({ "x-kept" => "yes" }, headers)
      assert_equal [ "hello" ], body
    end
  end

  # Every user is a subdomain of one site, so a cookie scoped to the site would
  # be sent to every other user's tunnel.
  def test_a_cookie_cannot_be_scoped_beyond_its_own_host
    cookies = {
      "sid=1; Domain=socket2me.dev; Path=/" => "sid=1; Path=/",
      "sid=2; path=/; DOMAIN = .socket2me.dev" => "sid=2; path=/",
      "sid=3; Domain=#{OTHER}.socket2me.dev" => "sid=3",
      "sid=4; Domain=#{HOST}; Secure" => "sid=4; Domain=#{HOST}; Secure",
      "sid=5; Domain=.#{HOST.upcase}" => "sid=5; Domain=.#{HOST.upcase}",
      "domain=x; Path=/" => "domain=x; Path=/",
      "plain=1" => "plain=1",
    }
    with_tunnel(reply: { "headers" => { "Set-Cookie" => cookies.keys } }) do
      _, headers, = @app.call(env_for("/x"))
      assert_equal cookies.values, headers["set-cookie"]
    end
  end

  # --- disconnects and failures ------------------------------------------------

  # The client takes the request and then goes away without answering. The
  # caller must hear about it straight away, not after the 30s timeout.
  def test_in_flight_request_fails_at_once_when_the_client_disconnects
    with_client do |connection|
      login(connection)
      Sync do |task|
        task.async do
          connection.next_message
          connection.hang_up
        end
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        res = @rack.get("/x", "HTTP_HOST" => HOST)
        assert_equal 502, res.status
        assert_equal({ "error" => "Client disconnected" }, JSON.parse(res.body))
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2
        assert_nil registry.get(USER)
      end
    end
  end

  # The registry is consulted again after the body has been read. Here the
  # client is there for the first look and gone by the second, which is what a
  # disconnect during a slow upload looks like.
  def test_client_gone_after_the_body_is_read_is_503
    with_tunnel do |seen, tunnel|
      env = env_for("/x", method: "POST", input: "payload")
      env["rack.input"] = HookedInput.new(env["rack.input"]) { registry.deregister(USER, tunnel) }
      status, = @app.call(env)
      assert_equal 503, status
      assert_empty seen
    end
  end

  # Whatever goes wrong inside, the caller is told nothing about it.
  def test_an_unexpected_error_is_a_plain_500
    registry.define_singleton_method(:get) { |_| raise "secret detail: /Users/someone/app" }
    res = @rack.get("/x", "HTTP_HOST" => HOST)
    assert_equal 500, res.status
    assert_equal({ "error" => "Internal error" }, JSON.parse(res.body))
  end

  # --- logging ---------------------------------------------------------------

  def test_log_lines_cannot_be_forged_with_control_characters
    forged = "nobody\n[2026-01-01T00:00:00+00:00][socket2me][INFO] user=admin registered and ready"
    line = @app.send(:printable, "unauthorized for user=#{forged}")
    refute_includes line, "\n"
    assert_includes line, "\\u{000A}"
  end

  # Not only ASCII: the C1 controls, the line separators and the direction
  # overrides can all move or hide text in a terminal.
  def test_other_characters_that_steer_a_terminal_are_escaped_too
    [ "\u009B", "\u0085", " ", " ", "‮", "⁦", "\e", "\u007F" ].each do |char|
      line = @app.send(:printable, "a#{char}b")
      refute_includes line, char, format("U+%04X got through", char.ord)
    end
  end

  def test_log_lines_are_bounded
    assert_operator @app.send(:printable, "x" * 100_000).length, :<, 1100
  end

  def test_log_lines_survive_invalid_bytes
    assert_equal "bad ? byte", @app.send(:printable, "bad \xFF byte".b)
  end

  def test_logs_at_info_unless_told_otherwise
    assert_equal Logger::INFO, @app.send(:logger).level
  end

  def test_invalid_log_level_stops_the_boot
    ENV["S2M_LOG_LEVEL"] = "chatty"
    assert_raises(ArgumentError) { Socket2Me::App.new }
  end

  private

  # Reads through to the real input, counting what was asked for.
  class CountingInput
    attr_reader :bytes_read

    def initialize(input)
      @input = input
      @bytes_read = 0
    end

    def read(length = nil)
      chunk = @input.read(length)
      @bytes_read += chunk.bytesize if chunk
      chunk
    end
  end

  # Runs a block the first time the body is read.
  class HookedInput
    def initialize(input, &hook)
      @input = input
      @hook = hook
    end

    def read(length = nil)
      @hook&.call
      @hook = nil
      @input.read(length)
    end
  end

  def registry(app = @app)
    app.instance_variable_get(:@registry)
  end

  def broker(app = @app)
    app.instance_variable_get(:@broker)
  end

  def extract(host)
    @app.send(:extract_username_from_host, host)
  end

  def env_for(path, method: "GET", input: nil, host: HOST, **headers)
    Rack::MockRequest.env_for(path, { method: method, input: input, "HTTP_HOST" => host }.compact.merge(headers))
  end

  def with_small_body_limit
    ENV["S2M_MAX_BODY"] = "100"
    yield Socket2Me::App.new
  ensure
    ENV.delete("S2M_MAX_BODY")
  end

  # Runs the app's real connection handler over a FakeConnection that has not
  # logged in yet, and yields the connection and the fiber serving it.
  def with_client(app: @app)
    Sync do |task|
      connection = FakeConnection.new
      serving = task.async { app.send(:serve_client, connection) }
      yield connection, serving
    ensure
      serving&.stop
    end
  end

  # Sends a `ready` message (altered by `change`) and returns the server's reply.
  def login(connection, change = {})
    connection.deliver({ "type" => "ready", "username" => USER, "token" => TOKEN, "protocol" => 2 }.merge(change))
    connection.next_message.first
  end

  # Connects a stand-in client for `username`: a real Tunnel and the app's real
  # read loop over a FakeConnection, plus a fiber that answers every request
  # with `reply` (a hash merged over a plain 200; nil to never answer).
  # Yields the requests the client has been sent, the tunnel and the connection.
  def with_tunnel(username = USER, reply: {}, app: @app)
    Sync do |task|
      connection = FakeConnection.new
      limits = app.instance_variable_get(:@tunnel_limits)
      tunnel = Socket2Me::Tunnel.new(connection, username: username, limits: limits)
      seen = []
      serving = task.async do |serve|
        tunnel.start(serve)
        app.send(:receive_messages, tunnel)
      end
      registry(app).register(username, tunnel)
      client = task.async do
        loop do
          envelope, body = connection.next_message
          seen << envelope.merge("body" => body)
          next unless reply

          payload = reply["body"].to_s
          response = { "type" => "response", "id" => envelope["id"], "status" => 200, "headers" => {} }
                     .merge(reply.except("body")).merge("body_bytes" => payload.bytesize)
          connection.deliver(response, payload.empty? ? nil : payload)
        end
      end

      yield seen, tunnel, connection
    ensure
      client&.stop
      serving&.stop
      registry(app).deregister(username, tunnel)
    end
  end
end
