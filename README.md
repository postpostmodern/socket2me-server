# Socket2Me

A simple Ruby-based HTTPS-to-local tunnel using a Rack WebSocket server and a Ruby client.

> [!WARNING]
> This is a nacent experiment. There may be security issues. Use at your own risk.

## Server

A single [Falcon](https://github.com/socketry/falcon) reactor process in a
container, deployed with [Kamal](https://kamal-deploy.org) behind the shared
kamal-proxy, which terminates TLS with one Let's Encrypt cert per user
subdomain. There is no nginx and no certbot. See `docs/deployment.md`.

- Usernames live in `config/users.yml` (committed, opaque handles — they are
  public via Certificate Transparency); tokens arrive as the `S2M_USERS` secret.
  The app refuses to serve if the two disagree (the deploy fails its
  healthcheck). Mint a user with `bin/new-user`.
- Routing is by the `Host` header only. The server answers `/up` (the proxy’s
  health check) and `/ws` (where clients connect) itself on every subdomain;
  those two paths are reserved and never forwarded to a tunnel.
- One process, one thread: `falcon serve --count 1`, never `--threaded` or
  `--hybrid`. Who is connected is kept in memory with no locks.
- The container runs with a memory limit, no capabilities and a read-only
  filesystem, because the host is shared (`config/deploy.yml`).

Deploy:

```bash
bin/check-roster     # roster valid and deploy.yml hosts match (tokens too, if S2M_USERS is set)
bin/kamal deploy
```

Local development, without Kamal (tokens from the gitignored `config/server.yml`):

```bash
bundle exec falcon serve --bind http://127.0.0.1:5050 --count 1
```

Checks:

```bash
bundle exec rake test                     # unit tests against the Rack app
bin/smoke                                 # boots a real server and tunnel and checks them over the wire
bin/smoke-image                           # builds the production image and checks it as production runs it
bundle exec bundler-audit check --update  # known vulnerabilities in the gems
```

CI runs all four on every pull request. Dependabot opens pull requests for new
Ruby 4.0.x images and for gem updates; see “Staying current” in
`docs/deployment.md`.

## Client

The socket2me client can be found at https://github.com/postpostmodern/socket2me

- Configure `config/client.yml` with your username, key, server, and local target.

Run:

```bash
./socket2me
```

## Flow

- kamal-proxy terminates TLS and passes `https://{username}.socket2me.dev/*` to the server.
- Server relays the HTTP request over WebSocket to the client, along with the
  caller’s address.
- Client forwards to local server and returns the response.

Each message between server and client is a small piece of JSON, followed by
the body as raw bytes when there is one. `lib/wire.rb` describes the format and
carries its version number; the server refuses a client that speaks another
version.

## Notes

- Auth via shared token on WebSocket `ready` message.
- 503 if no client connected, or if that client already has too many requests
  unanswered. 504 on client timeout. 502 if the client’s answer is not a valid
  response.
- Max request body: 10MB (override `S2M_MAX_BODY`). The other limits are
  listed under “Operations” in `docs/deployment.md`.
