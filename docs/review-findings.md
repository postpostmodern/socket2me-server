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
- [ ] **Ruby versions disagree.** `.ruby-version` and the Dockerfile say 4.0.6; `mise.toml`
  says 4.0.7. Pick one.
- [ ] **Full bug and security review** of the result, as agreed, before merging and deploying.
  Things already queued for it:
  - what a compromised socket2me container could reach on the shared host;
  - how Falcon and kamal-proxy each treat a request with two `Host` headers;
  - an authenticated client can still make the server hold up to `S2M_MAX_MESSAGE` (32MB) per
    message, and there is no cap on the number of connections or on memory for the container
    (`deploy.yml` sets no memory limit, and the host is shared).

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
