# Code review findings

The record of the whole-app walkthrough (server and client), December 2026. Everything under
“Fixed” is on the `review-fixes` branch of the repo named; everything under “Still open” is
not done yet.

How each fix was checked: a unit test that fails when the fix is removed, and for anything
that only shows on the wire, a run against a live server (`bin/smoke`, or the real client and
server together with a local app and a decoy listener).

## Still open

### Before the first deploy

- [x] **Build the image.** Built for amd64 and run locally under a 256MB memory cap
  (2026-12-10). `bin/smoke` passes against the container, including the size limits. It runs
  as uid 1000, binds port 80, loads jemalloc, and contains no deploy files, tests or tokens.
  A token set that does not match the roster, or no tokens at all, never answers `/up`.
  `docker stop` with a client connected exits cleanly in about a second.
- [x] **Pre-auth flood.** 1,200 unauthenticated connections each sending a 20MB first message
  were all refused at the frame header. Memory rose and levelled off; counting live objects in
  the server showed no growth per connection, so this is the allocator keeping pages, not a
  leak. Measured on a native arm64 build, because the amd64 image runs under emulation on the
  Mac and inflates memory figures.
- [x] **Ruby 4.0.10.** The Dockerfile and `.ruby-version` are on 4.0.10 (was 4.0.6). The image
  builds on it, `bin/smoke` passes against that container, and both unit suites pass on
  `ruby:4.0.10-slim`. `mise.toml` still says 4.0.7: `mise install ruby@4.0.10` fails on this
  Mac at mise's signature check, so the local Ruby has not moved yet.
- [x] **Full bug and security review** — done 2026-12-10 by four independent reviewers
  (server, client, deploy, dependencies). What it found is the next section. None of it is
  fixed yet.

### Second review: open findings (2026-12-10)

“Reproduced twice” means the reviewer reproduced it and it was reproduced again
independently. “Reviewer” means reproduced by the reviewer only. “Source” means read in the
Kamal 2.12.0 / kamal-proxy v0.9.2 / Go source, not run.

Critical

- [ ] **Client: a tunnelled request can open a Ruby console in a Rails dev app.** The client
  connects from 127.0.0.1 and strips `X-Forwarded-For`, so every request looks local, and
  `web-console` serves its console to local visitors on any path ending in
  `/__web_console/repl_sessions/<id>`. Any allowlist pattern ending in `.*` is enough.
  Introduced by the September hardening, which began stripping the header; before that the
  caller's real address was forwarded. Reproduced twice. Fix: the server passes the caller's
  address in the request message; the client always sets a non-local `X-Forwarded-For` and
  strips `Forwarded`, `Client-Ip` and every `X-Forwarded-*`.
- [ ] **Server: one unauthenticated WebSocket can freeze the server.** A peer that never logs
  in and streams tiny frames keeps the read loop from ever yielding, so no other fiber or
  timer runs (the auth deadline included); Falcon then kills the worker. The size cap counts
  payload bytes, and these frames carry none. Reproduced twice. Fix: yield between frames,
  cap frames per message and control frames, enforce the auth deadline by clock inside the
  loop.

High

- [ ] **Server: requests for a client that is not reading are buffered without bound.**
  Nothing limits requests in flight or bytes queued per tunnel, timed-out requests stay
  queued, and the server never notices a client that has stopped answering. Reproduced twice
  (32MB → 588MB). Fix: cap in-flight requests and bytes per tunnel; drop a tunnel that stops
  answering.
- [ ] **Server: one message from a logged-in client can cost about 2GB.** A 32MB message of
  `{},{},…` took 1.65s to parse (freezing the server) and 2.1GB. Reproduced twice. Fix: carry
  bodies as binary frames outside the JSON, so the JSON part can be capped small.
- [ ] **Client: an empty `allowed_paths` entry allows every path.** A dangling `-` or a
  commented-out entry parses as nil, which becomes a pattern matching everything, with no
  warning. Reproduced twice. Fix: refuse any entry that is not a non-empty string.
- [ ] **Deploy: the registry token recipe puts a broad GitHub token on the shared host.**
  `gh auth refresh -s write:packages` widens the main `gh` token (`repo`, `workflow`), and
  Kamal runs `docker login` with it on the host at every deploy. Source, plus `gh auth
  status` locally. Fix: a dedicated classic token with only `write:packages`.

Medium

- [ ] **Server: a non-UTF-8 byte in a request header or query gives a 500** with the exception
  text, and leaves a broker entry behind for good. Reproduced twice.
- [ ] **Server: response validation can be bypassed with a `rack.*` header name** (the caller
  got `101 Switching Protocols` and raw bytes), and duplicate single-valued headers break the
  response. Reproduced twice.
- [ ] **Server: one user's tunnel can set cookies for every other user** with
  `Set-Cookie: …; Domain=socket2me.dev`. From reading; no browser test.
- [ ] **Deploy: no memory limit and no hardening on a shared host.** Reviewer tested the image
  with a memory cap, all capabilities dropped, no-new-privileges and a read-only filesystem:
  it boots and `bin/smoke` passes.
- [ ] **Deploy: the Docker network is shared with the other apps.** A compromised container can
  reach the neighbours' containers directly, and holds every user's token. The Dockerfile
  comment saying only kamal-proxy reaches the app is wrong. Source.
- [ ] **Client: responses queue without bound** when the local app answers faster than the
  uplink drains (44MB → 995MB). Reviewer.
- [ ] **Client: no overall deadline per request.** An endpoint that trickles output never times
  out and holds its slot for good. Reviewer.
- [ ] **Client: header names from the server are not validated**, so a hostile server could
  smuggle a second request to any path. Not reachable by an anonymous caller. Reviewer.
- [ ] **Client: the strip list misses headers Rack and Rails trust** (`Forwarded`, `Client-Ip`,
  `X-Forwarded-Ssl`, `X-Forwarded-Port`, …). Reviewer.
- [ ] **Client: about 800 bytes retained per request** for the life of the connection.
  Reviewer.
- [ ] **Dependencies: `rack` 3.2.6/3.2.7 has nine advisories** (fixed in 3.2.9; none reachable
  by reading), and `net-ssh` 7.3.3 and `activesupport` 8.1.3.1, which come with Kamal and run
  on the deploy machine, have eleven between them. Audit re-run independently.

Low and informational: `falcon serve` sets no I/O timeouts; parser errors quote part of the
peer's message into the log; a replaced tunnel is never closed; the client relays a
decompressed body with `Content-Encoding: gzip`; `insecure: "false"` selects plaintext;
no handshake timeout or inbound size cap on the client; several comments and doc statements
that the Kamal or kamal-proxy source contradicts (`.kamal/secrets` is parsed, not run by a
shell; a proxy reboot keeps its routes; boot-failure logs are in the deploy output; the proxy
returns 504, not 502; its body limit defaults to unlimited, not 1GB; `/.well-known/
acme-challenge/` is also reserved); `curl` in the image; code and gems writable by the
runtime user.

Checked and found sound: long-lived WebSockets through kamal-proxy (no timeout or buffering
path cuts an upgraded connection); one certificate per listed host and none for unlisted
ones; client-supplied forwarding headers are stripped by the proxy; two `Host` headers are
rejected by both the proxy and Falcon; the proxy does not rewrite the path; a failed boot
fails the deploy and leaves the old container serving; the traversal and `//host` fixes
(34 encodings against a real Rails app); cross-user response delivery; token comparison;
log forging; TLS verification in the client; Ctrl-C shutdown.

### At deploy time

- [ ] Create the 1Password item (`KAMAL_REGISTRY_PASSWORD`, `S2M_USERS`) and `.kamal/env`.
- [ ] Repoint the `*.socket2me.dev` wildcard `A` **and** `AAAA` records at the Linode.
- [ ] Deploy with at least two users and confirm each subdomain gets a certificate.
- [ ] `curl https://www.socket2me.dev` to see what an unlisted subdomain returns.
- [ ] Confirm the ghcr.io package is private (the Dockerfile labels it with this public repo).
- [ ] Revoke the Cloudflare API token that the old nginx server used for certbot.

### Known and left alone

- The client has no check that the server is still there beyond its own pings failing to
  send. A connection that dies silently is noticed only when a write fails.
- `rubocop` still reports method-length and complexity offenses in both repos. Layout and
  style offenses in the files touched here were fixed.
- `docs/falcon-migration-plan.md` describes a deployment (systemd, nginx) that no longer
  exists. It is kept as history.

## Fixed — server (`socket2me-server`)

Security
- [x] Routing was not by `Host` alone: `X-Forwarded-Host` or `Forwarded: host=` could send a
  request down another user’s tunnel.
- [x] No limit on WebSocket message size, including before authentication. Now 4KB before
  auth and `S2M_MAX_MESSAGE` after, with compression off so the cap counts real bytes.
- [x] Any connection could answer any request id. Only the connection a request was sent to
  may answer it.
- [x] Log lines included text chosen by the peer, unescaped. Every line is now escaped and
  bounded.

Behaviour
- [x] A plain request to `/ws` crashed (`nil` returned to Rack). Now a 426.
- [x] The client’s reply was trusted: out-of-range status, invalid headers and a wrong
  `Content-Length` all went out as broken responses. Now validated; anything bad is a 502.
- [x] Repeated response headers (`Set-Cookie`) were merged into one comma-joined line.
- [x] A body with no `Content-Length` was read whole before the size check.
- [x] A client that disconnected left its in-flight requests waiting 30 seconds. They now
  fail at once with a 502, and the client is looked up again after the body is read.
- [x] Tokens were loaded on first login, so bad config surfaced as a failed auth. Now loaded
  at boot.
- [x] Log output was buffered when stdout is a pipe, as it is under Docker.
- [x] Logging defaulted to `debug`, which records every message from every client. Now
  `info`, with `S2M_LOG_LEVEL` to change it.

Cleanup
- [x] Removed both `Mutex`es; the single-thread invariant is stated on `Socket2Me::App`.
- [x] Removed `Auth.valid_user?`, `ConnectionRegistry#size`, the unused `username` and
  `http_version` request fields, the pointless `rewind`; registrations compared by identity;
  `filtered_request_headers` renamed to what it does.

Deploy docs
- [x] `docs/kamal-deploy.md` → `docs/deployment.md`, in the same shape as the other apps’.
  `kamal deploy` only, never `setup`; both DNS record types required.

## Fixed — client (`socket2me`)

Security
- [x] The allowlist could be bypassed completely: `/assets/%3f/../../admin` reached the local
  app as `/admin`.
- [x] A path starting with `//` changed the target host (with a broad allowlist).
- [x] A 502 told the caller the local host and port.

Behaviour
- [x] The query string was rewritten on the way to the local app (sorted, repeated keys
  dropped, `%20` → `+`). Now byte for byte.
- [x] Multiple `Set-Cookie` headers were merged on the client too.
- [x] Requests ran one at a time. Now concurrent, capped by `max_concurrent_requests`.
- [x] Shutdown paths: failed login, second Ctrl-C, reconnect without backoff.
- [x] README typo in the copy command (`client.exmaple.yml`).

The first two security items and the first two behaviour items share one fix: Faraday was
replaced with `Net::HTTP`, which connects only to the configured host and sends the path and
query exactly as given.
