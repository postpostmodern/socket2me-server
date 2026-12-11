# Deployment

Kamal to a single Linode shared with other apps (`exquisiteapp`, `apple_music_mcp`), behind
the **shared kamal-proxy**. There is no nginx and no certbot: kamal-proxy terminates TLS with
one Let’s Encrypt certificate per user subdomain. **No infrastructure identifiers live in this
repo** — host, domain, registry user and 1Password references are all in `.kamal/env`, which
is gitignored. See `.kamal/env.example` for the keys.

```bash
bin/check-roster          # roster valid, deploy.yml hosts match, S2M_USERS matches
bin/kamal deploy          # never `setup` — Docker, the network and the proxy already exist
bin/kamal app logs -n 50
bin/kamal app details
```

## Preconditions

| | |
|---|---|
| DNS | wildcard **A and AAAA** for `*.socket2me.dev` both point at the deploy host — see below |
| 1Password | desktop app **unlocked**, item holds `KAMAL_REGISTRY_PASSWORD` and `S2M_USERS` |
| `.kamal/env` | copied from `.kamal/env.example` and filled in |
| Roster | `config/users.yml` has at least one user, and `S2M_USERS` has a token for exactly those users |

Nothing is stored on the host: there are no volumes, so there is no bind-mount directory to
create or `chown`.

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

- **Never `kamal proxy reboot`.** It recreates the single proxy and drops the routing table for
  *every* app; each then needs `kamal app boot` to re-register.
- **Never `kamal setup`.** The host is already set up.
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

### Roster drift fails the deploy, quietly

If `S2M_USERS` and `config/users.yml` disagree, or no users are configured at all, the app
raises while booting. The container is up but never answers `/up`, so the deploy fails on its
healthcheck. The reason is in `bin/kamal app logs`, not in the deploy output. `bin/check-roster`
catches it before you deploy.

### One process, one thread

The container runs `falcon serve --count 1`. Do not raise `--count` and do not add
`--threaded` or `--hybrid`: who is connected is kept in memory, in one process, with no locks.
The reasoning is in the comment at the top of `Socket2Me::App`.

### Deploys drop every tunnel

A deploy replaces the container, which closes every client’s WebSocket. Clients reconnect on
their own with backoff. Requests in flight at that moment fail.

## Registry

`ghcr.io`, private — the same arrangement as the other apps on the host.
`KAMAL_REGISTRY_PASSWORD` is a GitHub PAT with `write:packages`. `gh auth refresh -s
write:packages` then `gh auth token` produces one without visiting the web UI.

The image path is `.downcase`d in `deploy.yml` because ghcr.io rejects uppercase.

### What ships in the image

`.dockerignore` excludes `/.kamal`, `config/deploy*.yml`, `config/server.yml`, `/test`,
`/docs` and `.git`. Tokens are never in the image; they arrive at runtime as `S2M_USERS`.
`config/users.yml` is included, which is correct: the app reads it at boot, and the usernames
are public anyway.

## Let’s Encrypt rate limits

50 new certificates per registered domain per 7 days, and 5 per exact hostname per 7 days.
A renewal does not count towards the per-domain limit, and one renewal per hostname every
couple of months is far inside the per-hostname one. The realistic way to hit a limit is the
per-hostname one: kamal-proxy keeps certificates in its own storage, so wiping that storage
and redeploying reissues every hostname.

## Not yet confirmed — check on the first deploy

These follow from reading Kamal’s and kamal-proxy’s source and docs, but have not been seen
working on the host:

- **Several hosts with automatic TLS.** Kamal emits one `--host` per user plus `--tls`, and
  kamal-proxy accepts repeated `--host`. Deploy with **at least two** users in the roster and
  open both subdomains; two valid certificates is the proof.
- **An unlisted subdomain** (`https://www.socket2me.dev`, say) should get no certificate and
  no route. `curl` it once and see what actually comes back.
- **The ghcr.io package is private.** The Dockerfile labels the image with this repository,
  which is public. Check the package’s visibility after the first push.

## Operations

- `bin/kamal logs` tails the app. `bin/kamal shell` opens a shell in the container.
- `/up` and `/ws` are answered by the server itself on every subdomain and are never forwarded
  to a tunnel.
- Logging is at `info`; set `S2M_LOG_LEVEL=debug` to see every message from every client.
- Limits, all overridable with environment variables: request body `S2M_MAX_BODY` (10MB, and
  kamal-proxy’s `max_request_body` in `deploy.yml` should match), message from a client
  `S2M_MAX_MESSAGE` (32MB, which allows a response body of roughly 24MB), time to authenticate
  `S2M_AUTH_TIMEOUT` (10s).
- An inbound request waits 30 seconds for the client to answer. The proxy’s
  `response_timeout` in `deploy.yml` must stay above that.
