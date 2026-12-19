# Deployment

Kamal, to one host shared with other apps, behind the **shared kamal-proxy**, which terminates
TLS with one Let’s Encrypt certificate per user subdomain. The deploy host and the 1Password
account and item are in `.kamal/env`, which is gitignored; `.kamal/env.example` lists the keys.

```bash
bin/check-roster          # the roster and the proxy hosts agree (see “Users and tokens”)
bin/kamal deploy          # never `setup`: Docker, the network and the proxy already exist
bin/kamal app logs -n 50
bin/kamal app details
bin/kamal logs            # tail the app (alias in config/deploy.yml)
bin/kamal shell           # a shell in the running container (alias)
```

Before deploying a change to the Dockerfile or the gems, run `bin/smoke-image`: it builds the
image and checks it under the restrictions production uses. CI runs it on every pull request.

## Preconditions

| | |
|---|---|
| DNS | the wildcard `A` record for `*.<domain>`, and the `AAAA` if there is one, point at the deploy host (see “DNS”) |
| 1Password | desktop app unlocked; the item holds `KAMAL_REGISTRY_PASSWORD` and `S2M_USERS` |
| `.kamal/env` | copied from `.kamal/env.example` and filled in |
| Roster | `config/users.yml` has at least one user, committed, and `S2M_USERS` has a token for exactly those users |
| Clients | every user has a client that speaks the server’s protocol version (see “The client and the server change together”) |

There are no volumes. Kamal leaves two things on the host: the app’s secrets, every user’s
token among them, in an env file under `.kamal/apps/socket2me/`; and a Docker login to the
registry (see “Registry”).

## Users and tokens

```
config/users.yml  ──ERB──▶  proxy.hosts in config/deploy.yml  ──▶  one certificate and one route per user
      │
      └── checked at boot: the usernames in S2M_USERS must equal this list exactly
```

- **`config/users.yml`** (committed) decides which subdomains exist. Usernames are opaque
  handles (`a-z0-9`, 8–32 characters): every certificate is published to Certificate
  Transparency logs, so the list is public, and real names would publish who uses the tunnel.
- **`S2M_USERS`** (1Password, passed to the app by Kamal as a secret) is
  `user:token,user:token`.

**The two must name the same users.** If they do not, or there are no users, the app raises
while booting: the container never answers `/up`, the deploy fails its health check, and the
running container is left as it was. Kamal prints the failed container’s log; look for
`S2M_USERS does not match config/users.yml`.

`bin/check-roster` catches this before a deploy. It checks that the usernames are valid and
unique, that `config/deploy.yml` renders one proxy host per user, and, when `S2M_USERS` is in
its environment, the tokens. To include the tokens (this reads 1Password):

```bash
S2M_USERS="$(bin/kamal secrets print | sed -n 's/^S2M_USERS=//p')" bin/check-roster
```

It checks the working tree, but Kamal builds the image from the last commit and renders the
proxy hosts from the working tree. It warns when `config/users.yml` is not committed: deploying
then builds an image with the old roster, which fails the boot check.

### Adding a user

`bin/new-user` prints a new username and token.

1. Add the username to `config/users.yml` and commit.
2. Append `user:token` to `S2M_USERS` in 1Password.
3. `bin/check-roster`, then `bin/kamal deploy`. kamal-proxy gets the new certificate itself.
4. Give the user their username and token for their `config/client.yml`.

Removing a user is the reverse; remove their token from `S2M_USERS` before the same deploy.

### Rotating a token

1. Make a token: `ruby -rsecurerandom -e 'puts SecureRandom.urlsafe_base64(32)'` (what
   `bin/new-user` uses).
2. Replace that user’s token in `S2M_USERS` in 1Password.
3. `bin/kamal deploy`. Every tunnel drops; the old token is refused at the next login, and a
   client that is refused stops rather than retrying.
4. Give the user the new token.

## The traps

### The shared proxy

One kamal-proxy container serves every app on the host, routing by `Host`.

- **Never `kamal proxy reboot` as part of deploying this app.** It replaces the one proxy
  container, which interrupts every app on the host. Kamal asks you to confirm “a brief
  outage”.
- **Never `kamal setup`.** The host is already set up.
- **A deploy checks the proxy’s version.** If the running kamal-proxy is older than the
  installed Kamal requires, the deploy stops and tells you to run `kamal proxy reboot`.
  Upgrading the proxy is maintenance for the whole host, to plan with the other apps in mind.
  `bin/kamal proxy details` shows what is running.
- Deploy locks and `kamal prune` are per service: deploying this app does not touch the others.

### Proxy settings the app relies on

Each is explained beside it in `config/deploy.yml`:

- request buffering stays on (it is unless `buffering.requests: false` is set);
- `forward_headers` stays off;
- `buffering.max_request_body` equals `S2M_MAX_BODY`: change the two together;
- `response_timeout` stays above the app’s 30 seconds.

### DNS

The wildcard `A` record, and the wildcard `AAAA` if there is one, must point at the deploy
host. Let’s Encrypt prefers IPv6 when there is an `AAAA` record, so a wrong one sends the
certificate challenge to another server, and issuance fails with an error that does not look
like a DNS problem.

At Cloudflare the records must stay **DNS-only** (grey cloud). Proxied, Cloudflare terminates
TLS and sees every token and payload.

### Deploys drop every tunnel

A deploy replaces the container, which closes every client’s WebSocket. Clients reconnect on
their own, with backoff. Requests in flight at that moment fail.

### The client and the server change together

The two speak a numbered protocol (`lib/wire.rb`). The server refuses a client on another
version at login, telling it to update; a client that finds the server on another version
stops. Either way the client does not retry. So a deploy that changes the protocol cuts off
everyone who has not updated their client: tell them first.

## Memory

The bodies of requests and responses are the only large things the app holds. A request’s
envelope and body are counted from before the body is read until they have been sent down the
tunnel; a response body from when the client announces it until it has been written to the
caller:

| Setting | Default | Bounds |
|---|---|---|
| `S2M_MAX_HELD_BYTES` | 64MB | body bytes held across all tunnels: the budget |
| `S2M_MAX_TUNNEL_BYTES` | 16MB | one tunnel’s share of it |
| `S2M_MAX_IN_FLIGHT` | 64 | requests one tunnel may have open, each until its response has been written to the caller; as many again may wait for a place |
| `S2M_MAX_BODY` | 10MB | one request body |
| `S2M_MAX_RESPONSE` | 16MB | one response body |

- A request claims room before its body is read: its envelope, and its `Content-Length` or
  `S2M_MAX_BODY` when it has none (corrected once read). With no room, it waits up to
  `S2M_QUEUE_SECONDS` (5), then gets a 503 with `retry-after`. Once sent, its bytes are given
  back, so a request needs room for the larger of its body and its response, not both.
- A response body is counted once the client announces it. With no room, that caller gets a
  502 at once, with no `retry-after`, since the local app has already run; the body is read
  and thrown away. If the request ends (a 504, or the caller gone) while its response body is
  still arriving, the body’s room is given back at once and the rest is thrown away.
- The app will not boot unless `S2M_MAX_BODY` and `S2M_MAX_RESPONSE` each fit in
  `S2M_MAX_TUNNEL_BYTES`, and that fits in `S2M_MAX_HELD_BYTES`.

**The container’s ceiling is 512MB** (`memory` in `config/deploy.yml`, with no swap). Measured
in a local container under those limits (not on the host): the app uses about 65–70MB idle,
and about 2.2 bytes more for each body byte it holds (the full 64MB budget held peaked at
207MB). Bodies that are refused and read to be thrown away, and ordinary traffic, add memory
the budget does not count: with the budget full, 80 refused 16MB responses streaming in, a
fifth user’s steady traffic and 64 connections waiting to log in, the peak was 315–399MB
over five runs. The image sets `MALLOC_CONF` for jemalloc (see the `Dockerfile`), which
lowered those peaks. A full budget also turns away every other user’s bodies until room comes
back; four users at their full share are enough. The budget is what bounds the app; the ceiling
protects the other apps if that ever fails. Raise or lower `S2M_MAX_HELD_BYTES` and the
ceiling together, and change the ceiling only from figures taken on the host:

```bash
bin/kamal app exec --reuse "cat /sys/fs/cgroup/memory.peak /sys/fs/cgroup/memory.events"
# on the host, with the container’s name from `bin/kamal app details`:
docker inspect -f '{{.State.OOMKilled}} {{.RestartCount}}' <container>
```

`memory.peak` is the high-water mark; `oom_kill` in `memory.events` counts kills. Past the
ceiling, the kernel kills the worker process, not the container: Falcon’s supervisor starts a
new worker, every tunnel drops and reconnects, and requests in flight fail. The container
keeps running, so `RestartCount` stays 0, but `OOMKilled` shows `true`.

## The container is fenced in

The host is shared, so `config/deploy.yml` starts the container with a memory ceiling, a lower
CPU weight, a process limit, no capabilities and a read-only filesystem. Each flag is explained
there. The image runs as uid 1000, with its code and gems owned by root.

What this does not do: the container is on the same Docker network as the other apps, which
can reach it directly without going through kamal-proxy, and so without its request buffering.
A caller there could hold a tunnel’s share for as long as it likes by sending a body slowly.

## Registry

`ghcr.io`, private.

`KAMAL_REGISTRY_PASSWORD` is a GitHub **personal access token (classic)** with the
`write:packages` scope and nothing else. Ticking `write:packages` on GitHub’s form also ticks
`repo`; GitHub’s documented way round that is to create the token from
`https://github.com/settings/tokens/new?scopes=write:packages`. Check before saving that `repo`
is not ticked.

Kamal runs `docker login ghcr.io` on the host with this token on every deploy, and the login
stays there. Docker keeps one login per registry, so this app’s deploys and the other apps’
deploys replace one another’s `ghcr.io` login on the host. The token sits on a shared host,
which is why it should be able to do no more than push and pull images.

Do not use `gh auth token` for this. That is the GitHub CLI’s own token, which can read and
write every repository the account can.

`deploy.yml` lowercases the image path because ghcr.io rejects uppercase.

### What ships in the image

`.dockerignore` keeps out `.kamal`, `config/deploy*.yml`, `config/server.yml`, the tests, the
docs, `tmp` and `.git`. Tokens are never in the image; they arrive at runtime as `S2M_USERS`.
`config/users.yml` is included: the app reads it at boot, and the usernames are public anyway.
`bin/smoke-image` checks the built image for all of this.

## Rolling back

```bash
bin/kamal app containers       # versions still on the host (Kamal keeps the last 5)
bin/kamal rollback <version>
```

A rollback starts the old image with today’s secrets and today’s proxy hosts. The image
carries the roster it was built with, so if users have been added or removed since, the boot
check fails and the current container keeps running.

Rolling back across a protocol change cuts off every client that has updated: each stops,
and its user has to restart it once server and client agree again.

## Staying current

Production runs the Ruby on the `FROM` line of the `Dockerfile`; nothing else decides it.
`mise.toml` pins the same version for work on this machine, and CI fails when the two differ.
Dependabot changes only the `Dockerfile`, so its Ruby pull request stays red until a commit on
its branch changes `mise.toml` to match.

- **Dependabot** (`.github/dependabot.yml`) opens a pull request for each new Ruby 4.0.x image
  (daily), for gem updates (weekly, grouped), and for the actions CI uses (weekly). A new
  minor or major Ruby is left for a deliberate upgrade.
- **Security updates** from Dependabot cover the gems and the actions, not the Docker image:
  for Docker, Dependabot raises version updates only. Security updates are switched on in the
  repository’s settings, not in a file.
- **CI** (`.github/workflows/ci.yml`) runs on every pull request and push to `main`: the checks
  listed in the README, `bin/smoke-image` among them. It also runs weekly, because
  advisories are published against versions already in use, but GitHub switches a public
  repository’s scheduled workflows off after 60 days without activity in it.
- **A Kamal update can require a newer kamal-proxy.** After merging one, the next deploy may
  stop and ask for `kamal proxy reboot` (see “The shared proxy”).
- **Merging does not deploy.** After merging an update, `bin/kamal deploy`.

## Let’s Encrypt rate limits

At most 50 new certificates per registered domain, and 5 per hostname, every 7 days. More than
50 new users in a week, or wiping kamal-proxy’s certificate storage and redeploying, hits them.

## Operations

- Logging is at `info`; `S2M_LOG_LEVEL=debug` logs every message from every client. Docker
  keeps at most 10MB of the container’s log.
- An inbound request waits 30 seconds for the client to answer, then gets a 504.
- Settings, each an environment variable (`env.clear` in `deploy.yml`), besides the memory
  ones above:

  | Setting | Default | What it does |
  |---|---|---|
  | `S2M_QUEUE_SECONDS` | 5 | How long a request waits for room before a 503. |
  | `S2M_AUTH_TIMEOUT` | 10 | Seconds a new connection has to log in. |
  | `S2M_MAX_PENDING_LOGINS` | 64 | Connections that may be waiting to log in at once; past it, the one that has waited longest is closed. |
  | `S2M_PING_SECONDS` | 15 | How often the server pings each client. |
  | `S2M_LIVENESS_SECONDS` | 45 | A client is dropped when, for this long, nothing has arrived from it, its ping has had neither a pong nor any ack progress, or the server has been held up waiting for it to acknowledge request-body bytes. |
  | `S2M_LOG_LEVEL` | `info` | Logger level. |

## Known limits

- **A client that is dropped while not reading** keeps its connection open until the client
  closes it. What it pins in memory is bounded by the 1MB of request body that may be sent and not
  acknowledged.
- **Cookies from JavaScript.** The server removes a `Domain` attribute naming anything but the
  user’s own host from `Set-Cookie`, but a page on one user’s subdomain can still set a cookie
  for the whole domain from JavaScript, and browsers will send it to every other user’s
  subdomain. Listing the domain on the Public Suffix List would stop that. It is not listed:
  an entry is a reviewed, public submission that commits the owner to keeping a `_psl` DNS
  record and the registration in good standing, takes time to reach browsers, and changes how
  others (Let’s Encrypt’s rate limits among them) treat the domain.
- **Bodies must cross in 30 seconds.** The request body going out and the response body coming
  back must both cross the tunnel within the 30-second wait. Over a slow link, a large body
  gets a 504.
