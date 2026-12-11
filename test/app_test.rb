# frozen_string_literal: true

require "test_helper"
require "rack/mock"
require "stringio"
require "tempfile"
require_relative "../app"

# The Rack app exercised directly. Where a test needs a connected tunnel, a
# stand-in is registered: an outbound queue plus a fiber that answers whatever
# is queued, which is all the ingress path ever sees of a real client.
class AppTest < Minitest::Test
  USERS_FILE = File.expand_path("fixtures/server.yml", __dir__)
  ROSTER_FILE = File.expand_path("fixtures/users.yml", __dir__)
  USER = "k7x2pq9wz3ma"
  OTHER = "m4q9zt2rv8nb"
  HOST = "#{USER}.socket2me.dev".freeze

  def setup
    @saved = ENV.to_h.slice("S2M_USERS", "S2M_USERS_PATH", "S2M_ROSTER_PATH", "S2M_MAX_BODY")
    @saved.each_key { |key| ENV.delete(key) }
    ENV["S2M_USERS_PATH"] = USERS_FILE
    Socket2Me::Auth.reset!
    @app = Socket2Me::App.new
    @rack = Rack::MockRequest.new(@app)
  end

  def teardown
    %w[S2M_USERS S2M_USERS_PATH S2M_ROSTER_PATH S2M_MAX_BODY].each { |key| ENV.delete(key) }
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

  # --- routing ---------------------------------------------------------------

  def test_unknown_user_host_is_503
    assert_equal 503, @rack.get("/webhooks/x", "HTTP_HOST" => HOST).status
  end

  def test_routes_by_host_to_the_connected_client
    with_tunnel(USER, reply: { "status" => 200, "body_b64" => b64("hi") }) do |seen|
      res = @rack.get("/webhooks/x?a=1", "HTTP_HOST" => HOST)
      assert_equal 200, res.status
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
    with_tunnel(OTHER, reply: { "status" => 200 }) do |seen|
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

  # --- request bodies --------------------------------------------------------

  def test_declared_oversized_body_is_413
    with_small_body_limit do |app|
      with_tunnel(USER, app: app, reply: { "status" => 200 }) do |seen|
        status, = app.call(env_for("/x", method: "POST", input: "x" * 101))
        assert_equal 413, status
        assert_empty seen
      end
    end
  end

  # No Content-Length to check, so the body has to be measured as it is read.
  def test_oversized_body_without_content_length_is_413
    with_small_body_limit do |app|
      with_tunnel(USER, app: app, reply: { "status" => 200 }) do |seen|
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
      with_tunnel(USER, app: app, reply: { "status" => 200 }) do |seen|
        status, = app.call(env_for("/x", method: "POST", input: "x" * 100))
        assert_equal 200, status
        assert_equal "x" * 100, Base64.strict_decode64(seen.first["body_b64"])
      end
    end
  end

  def test_request_without_a_body_is_forwarded
    with_tunnel(USER, reply: { "status" => 200 }) do |seen|
      env = env_for("/x")
      env["rack.input"] = nil # what protocol-rack passes for a bodyless request
      status, = @app.call(env)
      assert_equal 200, status
      assert_equal "", seen.first["body_b64"]
    end
  end

  # --- the client's reply ----------------------------------------------------

  def test_invalid_status_is_502
    [ 99_999, 0, 99, 101, "abc", nil, [ 200 ] ].each do |status|
      with_tunnel(USER, reply: { "status" => status }) do
        res = @rack.get("/x", "HTTP_HOST" => HOST)
        assert_equal 502, res.status, "status #{status.inspect} was passed through"
      end
    end
  end

  def test_numeric_string_status_is_accepted
    with_tunnel(USER, reply: { "status" => "404" }) do
      assert_equal 404, @rack.get("/x", "HTTP_HOST" => HOST).status
    end
  end

  def test_header_with_a_line_break_is_502
    bad = [
      { "X-Test" => "a\r\nInjected: yes" },
      { "X-Test" => "a\nb" },
      { "X-Te\r\nst" => "a" },
      { "X Test" => "a" },
      { "Set-Cookie" => [ "a=1", "b=2\r\nInjected: yes" ] },
      { "X-Test" => { "nested" => "hash" } },
      { "X-Test" => 5 },
    ]
    bad.each do |headers|
      with_tunnel(USER, reply: { "status" => 200, "headers" => headers }) do
        status, response_headers, = @app.call(env_for("/x"))
        assert_equal 502, status, "#{headers.inspect} was passed through"
        refute response_headers.key?("injected")
      end
    end
  end

  def test_headers_that_are_not_a_hash_are_502
    with_tunnel(USER, reply: { "status" => 200, "headers" => [ "a", "b" ] }) do
      assert_equal 502, @rack.get("/x", "HTTP_HOST" => HOST).status
    end
  end

  def test_repeated_headers_stay_separate
    cookies = [ "a=1; Path=/", "b=2; Expires=Wed, 09 Jun 2027 10:18:14 GMT" ]
    with_tunnel(USER, reply: { "status" => 200, "headers" => { "Set-Cookie" => cookies } }) do
      _, headers, = @app.call(env_for("/x"))
      assert_equal cookies, headers["set-cookie"]
    end
  end

  def test_single_headers_are_lowercased_strings
    with_tunnel(USER, reply: { "status" => 200, "headers" => { "Content-Type" => "text/plain" } }) do
      _, headers, = @app.call(env_for("/x"))
      assert_equal({ "content-type" => "text/plain" }, headers)
    end
  end

  def test_client_cannot_set_content_length_or_hop_by_hop_headers
    sent = {
      "Content-Length" => "999",
      "Transfer-Encoding" => "chunked",
      "Connection" => "close",
      "Keep-Alive" => "timeout=5",
      "X-Kept" => "yes",
    }
    with_tunnel(USER, reply: { "status" => 200, "headers" => sent, "body_b64" => b64("hello") }) do
      _, headers, body = @app.call(env_for("/x"))
      assert_equal({ "x-kept" => "yes" }, headers)
      assert_equal [ "hello" ], body
    end
  end

  def test_body_that_is_not_base64_is_502
    with_tunnel(USER, reply: { "status" => 200, "body_b64" => "not base64!" }) do
      assert_equal 502, @rack.get("/x", "HTTP_HOST" => HOST).status
    end
  end

  # --- disconnects -----------------------------------------------------------

  # The client reads the request and then goes away without answering. The
  # caller must hear about it straight away, not after the 30s timeout.
  def test_in_flight_request_fails_at_once_when_the_client_disconnects
    Sync do |task|
      outbound = Async::Queue.new
      conn_info = { connection: nil, outbound: outbound }
      registry.register(USER, conn_info)
      task.async do
        outbound.dequeue
        registry.deregister(USER, conn_info)
        broker.abandon(conn_info)
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      res = @rack.get("/x", "HTTP_HOST" => HOST)
      assert_equal 502, res.status
      assert_equal({ "error" => "Client disconnected" }, JSON.parse(res.body))
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2
    end
  end

  # The registry is consulted again after the body has been read. Here the
  # client is there for the first look and gone by the second, which is what a
  # disconnect during a slow upload looks like.
  def test_client_gone_after_the_body_is_read_is_503
    Sync do
      outbound = Async::Queue.new
      conn_info = { connection: nil, outbound: outbound }
      registry.register(USER, conn_info)

      env = env_for("/x", method: "POST", input: "payload")
      env["rack.input"] = HookedInput.new(env["rack.input"]) { registry.deregister(USER, conn_info) }
      status, = @app.call(env)
      assert_equal 503, status
      assert_equal 0, outbound.size
    end
  end

  # --- logging ---------------------------------------------------------------

  def test_log_lines_cannot_be_forged_with_control_characters
    forged = "nobody\n[2026-01-01T00:00:00+00:00][socket2me][INFO] user=admin registered and ready"
    line = @app.send(:printable, "unauthorized for user=#{forged}")
    refute_includes line, "\n"
    assert_includes line, "\\x0A"
  end

  def test_logs_at_info_unless_told_otherwise
    assert_equal Logger::INFO, @app.send(:logger).level
  end

  def test_invalid_log_level_stops_the_boot
    ENV["S2M_LOG_LEVEL"] = "chatty"
    assert_raises(ArgumentError) { Socket2Me::App.new }
  ensure
    ENV.delete("S2M_LOG_LEVEL")
  end

  def test_log_lines_are_bounded
    assert_operator @app.send(:printable, "x" * 100_000).length, :<, 1100
  end

  def test_log_lines_survive_invalid_bytes
    assert_equal "bad ? byte", @app.send(:printable, "bad \xFF byte".dup.force_encoding("UTF-8"))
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

  def b64(string)
    Base64.strict_encode64(string)
  end

  def env_for(path, method: "GET", input: nil, host: HOST)
    Rack::MockRequest.env_for(path, { method: method, input: input, "HTTP_HOST" => host }.compact)
  end

  def with_small_body_limit
    ENV["S2M_MAX_BODY"] = "100"
    yield Socket2Me::App.new
  ensure
    ENV.delete("S2M_MAX_BODY")
  end

  # Registers a stand-in tunnel for `username` that answers every request with
  # `reply`, and yields the list of requests it has been sent.
  def with_tunnel(username, reply:, app: @app)
    Sync do |task|
      seen = []
      outbound = Async::Queue.new
      conn_info = { connection: nil, outbound: outbound }
      registry(app).register(username, conn_info)
      responder = task.async do
        while (raw = outbound.dequeue)
          request = JSON.parse(raw)
          seen << request
          broker(app).deliver_response(request["id"], { "type" => "response", "id" => request["id"] }.merge(reply), conn_info)
        end
      end

      yield seen
    ensure
      responder&.stop
      registry(app).deregister(username, conn_info)
    end
  end
end
