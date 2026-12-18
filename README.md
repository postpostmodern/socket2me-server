# Socket2Me server

A simple Ruby-based HTTPS-to-local tunnel using a Rack WebSocket server and a Ruby client.

> [!WARNING]
> This is a nascent experiment. There may be security issues. Use at your own risk.

A request for `https://<username>.<domain>/…` reaches this server, which relays it over a
WebSocket to that user’s [client](https://github.com/postpostmodern/socket2me) on their own
machine. The client forwards it to a local app and sends the response back the same way.

- Routing is by the `Host` header: the username is the first label of a host with at least
  three. `/up` (the health check) and `/ws` (where clients connect) are answered by the
  server on every subdomain and never forwarded. In production kamal-proxy also answers
  `/.well-known/acme-challenge/` itself, for its certificates.
- One process, one thread: `falcon serve --count 1`, never `--threaded` or `--hybrid`. Who is
  connected is kept in memory with no locks (see the note at the top of `Socket2Me::App`).
- What travels over the WebSocket is defined in `lib/wire.rb`, which also carries the
  protocol version. The client has an identical copy.

Production runs in a container behind kamal-proxy, deployed with Kamal: see
[`docs/deployment.md`](docs/deployment.md).

## Running it locally

Needs Ruby 4.0 and Bundler.

```bash
bundle install
cp config/server.example.yml config/server.yml   # username → token, gitignored
bundle exec falcon serve --bind http://127.0.0.1:5050 --count 1
```

Point a client at it with `server: lvh.me:5050` and `insecure: true` in its
`config/client.yml`, using the username and token from `config/server.yml`. `lvh.me` and
every name under it resolve to `127.0.0.1`, which gives the three-label host the server
routes by. Then:

```bash
curl http://k7x2pq9wz3ma.lvh.me:5050/your/path
```

## Checks

```bash
bundle exec rake test                     # unit tests against the Rack app
bin/smoke                                 # a real server and tunnel, checked over the wire
bin/smoke-image                           # the production image, run as production runs it (needs Docker)
bundle exec rubocop                       # lint
bundle exec bundler-audit check --update  # known vulnerabilities in the gems
```

CI runs all five on every pull request, and checks that `lib/wire.rb`, `lib/limited_framer.rb`
and `.rubocop.yml` are the same as the client’s.

## What a caller can get from the server itself

| Status | When |
|---|---|
| 503 | No client is connected for that username. |
| 503, `retry-after: 1` | The tunnel is busy: no room for the request within `S2M_QUEUE_SECONDS`. Nothing was sent to the local app. |
| 504 | The client did not answer within 30 seconds. |
| 502 | The client disconnected with the request in flight, its answer was not a valid response, or there was no room to hold its response body (the local app has already run). |
| 413 | The request body is larger than `S2M_MAX_BODY`. |
| 431 | The request’s path and headers are too large to send to the client. |
| 400 | An upgrade request for anything but `/ws`. |

The limits behind these are listed under “Operations” in `docs/deployment.md`. Responses the
client produces (403 for a path it does not allow, among others) are in its README.
