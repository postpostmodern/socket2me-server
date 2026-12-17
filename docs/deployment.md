# Deployment

Kamal to a single Linode shared with other apps (`exquisiteapp`, `apple_music_mcp`), behind
the **shared kamal-proxy**. There is no nginx and no certbot: kamal-proxy terminates TLS with
one Let’s Encrypt certificate per user subdomain. **No infrastructure identifiers live in this
repo** — host, domain, registry user and 1Password references are all in `.kamal/env`, which
is gitignored. See `.kamal/env.example` for the keys.

```bash
bin/check-roster          # roster valid and deploy.yml hosts match (tokens too, if S2M_USERS is set)
bin/kamal deploy          # never `setup` — Docker, the network and the proxy already exist
bin/kamal app logs -n 50
bin/kamal app details
```

Before deploying a change to the Dockerfile or the gems, `bin/smoke-image` builds the image
and tests it under the same restrictions as production. CI runs it on every pull request.

## Preconditions

| | |
|---|---|
| DNS | wildcard **A and AAAA** for `*.socket2me.dev` both point at the deploy host — see below |
| 1Password | desktop app **unlocked**, item holds `KAMAL_REGISTRY_PASSWORD` and `S2M_USERS` |
| `.kamal/env` | copied from `.kamal/env.example` and filled in |
| Roster | `config/users.yml` has at least one user, and `S2M_USERS` has a token for exactly those users |
| Clients | everyone has pulled a client that speaks the same protocol version — see below |

There are no volumes, so there is no directory to create or `chown` on the host. Two things
do end up there, both put there by Kamal on each deploy:

- the app’s secrets, in an env file under `.kamal/apps/socket2me/` on the host. That file
  holds every user’s token.
- the registry token, because Kamal logs Docker in to the registry on the host.

## How users, hosts and certificates fit together

```
config/users.yml  ──ERB──▶  proxy.hosts in config/deploy.yml  ──▶  one certificate and one route per user
      │
      └── checked at boot: the usernames in S2M_USERS must equal this list exactly
```

- **`config/users.yml`** (committed) is the single source of truth for which subdomains exist.
  Usernames are **opaque handles**: every per-host certificate is published to Certificate
  Transparency logs, so this list is publicly enumerable and real names would publish the
  team roster.
- **`S2M_USERS`** (1Password → Kamal secret) is `user:token,user:token`. Its usernames must
  equal the roster.

## Adding a user

```bash
bin/new-user          # prints the users.yml line, the S2M_USERS fragment, and the client credentials
```

1. Add the username to `config/users.yml`; commit.
2. Append `user:token` to `S2M_USERS` in 1Password.
3. `bin/check-roster`.
4. `bin/kamal deploy`.
5. Give the user their username and token for the client’s `config/client.yml`.

Removing a user is the reverse. Remove the token from `S2M_USERS` in the same change, or the
boot check fails the deploy.

## The traps

### The shared proxy

One `kamal-proxy` container serves every app on the host, routing by `Host` header.

- **Never `kamal proxy reboot` as part of deploying this app.** It stops the one proxy
  container and starts a new one, which interrupts every app on the host. Kamal itself asks
  you to confirm “a brief outage”.
- **Never `kamal setup`.** The host is already set up.
- **A deploy checks the proxy’s version first.** Kamal 2.12 needs kamal-proxy v0.9.2 or newer.
  If the one running is older, the deploy stops and tells you to run `kamal proxy reboot`.
  Do not do that in passing: upgrading the proxy is maintenance for the whole host, to be
  planned with the other apps in mind. `bin/kamal proxy details` shows what is running.
- `kamal deploy` from this repo does not disturb the neighbours. Deploy locks and
  `kamal prune` are both per-service.

### DNS wildcards

Each user’s hostname must resolve to the deploy host over **both** IPv4 and IPv6. The zone’s
wildcard `A` and `AAAA` records used to point at the old nginx server; both have to be
repointed (or the `AAAA` removed). Let’s Encrypt prefers IPv6 when a `AAAA` exists, so a stale
one sends the ACME challenge to the wrong server and issuance fails with an error that looks
nothing like a DNS problem.

At Cloudflare the records must stay **DNS-only (grey cloud)**. With the proxy on, Cloudflare
terminates TLS and sees every token and payload.

### Roster drift fails the deploy

If `S2M_USERS` and `config/users.yml` disagree, or no users are configured at all, the app
raises while booting. The container is up but never answers `/up`, so the deploy fails on its
health check. Kamal prints the failed container’s log when that happens, and the reason is
in it: look for `S2M_USERS does not match config/users.yml`.

`bin/check-roster` catches the roster half before you deploy. It compares the tokens too, but
only when `S2M_USERS` is in its environment; run plainly, it says that the tokens were not
checked.

### One process, one thread

The container runs `falcon serve --count 1`. Do not raise `--count` and do not add
`--threaded` or `--hybrid`: who is connected is kept in memory, in one process, with no locks.
The reasoning is in the comment at the top of `Socket2Me::App`.

### Deploys drop every tunnel

A deploy replaces the container, which closes every client’s WebSocket. Clients reconnect on
their own with backoff. Requests in flight at that moment fail.

### The client and the server change together

The two speak a numbered protocol (`lib/wire.rb`; currently 2). A client from before the
current version is refused at login with a message telling its user to update, and a current
client stops if the server is the older one. So when the protocol number changes, deploying
the server cuts off everyone who has not pulled the new client. Tell them first.

## The container is fenced in

The host is shared, so `config/deploy.yml` starts the container with limits that Kamal’s
defaults leave off (`servers.web.options`; each is a `docker run` flag):

| | |
|---|---|
| `memory: 512m`, `memory-swap: 512m` | Past 512MB the kernel kills this container and Docker restarts it; every tunnel reconnects. Without the limit a runaway would take memory from the neighbours. |
| `pids-limit: 256` | A ceiling on processes and threads. |
| `cap-drop: ALL`, `security-opt: no-new-privileges` | No Linux capabilities, and no way to gain any. |
| `read-only: true`, `tmpfs` on `/tmp` | Nothing in the image can be changed at runtime. `/tmp` is 16MB of memory. |

The image helps: the app runs as uid 1000, and the code and gems are owned by root.

What these do not do: the container is on the same Docker network as the other apps, so they
can connect to each other directly, without going through the proxy.

Idle, the app uses about 55MB. What grows it is bodies in flight, and those have their own
limits (below). If the container is ever killed for memory, `docker inspect` on the host
shows `OOMKilled`; raise the limit, or lower the body limits, deliberately.

## Registry

`ghcr.io`, private — the same arrangement as the other apps on the host.

`KAMAL_REGISTRY_PASSWORD` is a GitHub **personal access token (classic)** made for this
purpose, with the `write:packages` scope and nothing else. Kamal logs in with it on the deploy
host on every deploy, so it stays there, and it should be able to do no more than push and
pull images.

Do not use `gh auth token` for this. That is the GitHub CLI’s own token, which can also read
and write every repository the account can; adding `write:packages` to it and handing it to
Kamal would put all of that on a shared host.

The image path is `.downcase`d in `deploy.yml` because ghcr.io rejects uppercase.

### What ships in the image

`.dockerignore` excludes `/.kamal`, `config/deploy*.yml`, `config/server.yml`, `/test`,
`/docs`, `/tmp` and `.git`. Tokens are never in the image; they arrive at runtime as
`S2M_USERS`. `config/users.yml` is included, which is correct: the app reads it at boot, and
the usernames are public anyway. `bin/smoke-image` checks all of this against the built image.

## Staying current

The version of Ruby that production runs is the one on the `FROM` line of the `Dockerfile`.
Nothing else decides it (`mise.toml` only picks a Ruby for this machine).

- **Dependabot** (`.github/dependabot.yml`) opens a pull request for each new Ruby 4.0.x
  image and, weekly, one for gem updates. A new minor or major Ruby is left for a deliberate
  upgrade.
- **CI** (`.github/workflows/ci.yml`) runs on each of those pull requests: the unit tests,
  `bin/smoke`, `bundler-audit`, and `bin/smoke-image`, which builds the image from the pull
  request’s `Dockerfile` and tests it as production would run it. It also runs weekly on
  `main`, because advisories are published against versions already in use.
- **Merging does not deploy.** After merging an update, `bin/kamal deploy`.
- By hand: `bundle exec bundler-audit check --update`.

Dependabot alerts and security updates are switched on in the repository’s settings on
GitHub, not in a file; they need to be on for security fixes to arrive outside the weekly
schedule.

## Let’s Encrypt rate limits

50 new certificates per registered domain per 7 days, and 5 per exact hostname per 7 days.
A renewal does not count towards the per-domain limit, and one renewal per hostname every
couple of months is far inside the per-hostname one. The realistic way to hit a limit is the
per-hostname one: kamal-proxy keeps certificates in its own storage, so wiping that storage
and redeploying reissues every hostname.

## Not yet confirmed — check on the first deploy

These follow from reading Kamal’s and kamal-proxy’s source and docs, or from running the
image locally, but have not been seen working on the host:

- **Several hosts with automatic TLS.** Kamal emits one `--host` per user plus `--tls`, and
  kamal-proxy accepts repeated `--host`. Deploy with **at least two** users in the roster and
  open both subdomains; two valid certificates is the proof.
- **An unlisted subdomain** (`https://www.socket2me.dev`, say) should get no certificate and
  no route. `curl` it once and see what actually comes back.
- **The ghcr.io package is private.** The Dockerfile labels the image with this repository,
  which is public. Check the package’s visibility after the first push.
- **The container limits on the host’s Docker.** The restricted container boots and passes
  `bin/smoke` on Docker 29 locally. If the host’s Docker refuses one of the flags, or the app
  cannot bind port 80 there with every capability dropped, the deploy fails at boot and says
  so; nothing else on the host is affected.
- **512MB is a guess at a fair share.** Check what the host has (`free -m`) and what the
  neighbours use.
- **`/.well-known/acme-challenge/`** is expected to be answered by kamal-proxy itself, for
  certificate issuance, and so never to reach a tunnel.

## Operations

- `bin/kamal logs` tails the app. `bin/kamal shell` opens a shell in the container.
- `/up` and `/ws` are answered by the server itself on every subdomain and are never forwarded
  to a tunnel.
- Logging is at `info`; set `S2M_LOG_LEVEL=debug` to see every message from every client.
  Docker keeps at most 10MB of the container’s log (Kamal’s default).
- An inbound request waits 30 seconds for the client to answer. The proxy’s
  `response_timeout` in `deploy.yml` must stay above that.
- Limits, all overridable with environment variables (`env.clear` in `deploy.yml`):

  | Setting | Default | What it bounds |
  |---|---|---|
  | `S2M_MAX_BODY` | 10MB | A request body. kamal-proxy’s `max_request_body` in `deploy.yml` should match. |
  | `S2M_MAX_RESPONSE` | 25MB | A response body from a client. A client that sends more is disconnected. |
  | `S2M_MAX_ENVELOPE` | 64KB | The JSON part of a message from a client. |
  | `S2M_MAX_IN_FLIGHT` | 32 | Requests one client may have unanswered. The next gets a 503 at once. |
  | `S2M_MAX_IN_FLIGHT_BYTES` | 32MB | Request bodies one client may have unanswered. |
  | `S2M_AUTH_TIMEOUT` | 10s | Time to log in after connecting. |
  | `S2M_PING_SECONDS` | 15s | How often the server pings each client. |
  | `S2M_LIVENESS_SECONDS` | 45s | A client that answers nothing for this long is disconnected. |
