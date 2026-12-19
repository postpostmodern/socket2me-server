# syntax=docker/dockerfile:1
# check=error=true

# Production image, deployed with Kamal. bin/smoke-image builds it and runs it
# the way production does.

# The Ruby version is written out here, not passed in as a build argument, so
# that Dependabot can see it and open a pull request for each new 4.0.x release
# (.github/dependabot.yml). This line is what production runs.
FROM docker.io/library/ruby:4.0.10-slim AS base

WORKDIR /app

# jemalloc, preloaded (LD_PRELOAD below) in place of glibc’s malloc for this
# long-running process. How it compares with glibc’s has not been measured.
#
# MALLOC_CONF (below) sets jemalloc’s two decay times for freed pages to zero.
# It is there for the measured effect: in a local container under the
# deploy.yml limits, with the budget full, refused bodies streaming in and 64
# connections waiting to log in, the peak was 352–365MB with it and 423–481MB
# without (the budget then 96MB). What it costs in CPU has not been measured.
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y libjemalloc2 && \
    ln -s /usr/lib/$(uname -m)-linux-gnu/libjemalloc.so.2 /usr/local/lib/libjemalloc.so && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

ENV RACK_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT="development:test" \
    LD_PRELOAD="/usr/local/lib/libjemalloc.so" \
    MALLOC_CONF="dirty_decay_ms:0,muzzy_decay_ms:0"

# Throw-away build stage to keep native-extension toolchains out of the final image
FROM base AS build

# io-event, json, bigdecimal and openssl compile native extensions; libssl-dev
# is for openssl.
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential libssl-dev && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

COPY Gemfile Gemfile.lock ./
RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git

COPY . .

# Final stage for app image
FROM base

# Links the ghcr.io package to this repository, so that the package takes its
# access permissions from the repository (not its visibility: a new package is
# private).
LABEL org.opencontainers.image.source="https://github.com/postpostmodern/socket2me-server"

# Run as a non-root user. The code and the gems stay owned by root, so the app
# can read them and cannot change them. (In production the whole filesystem is
# read-only as well; see config/deploy.yml.)
RUN groupadd --system --gid 1000 app && \
    useradd app --uid 1000 --gid 1000 --create-home --shell /bin/bash

COPY --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --from=build /app /app

# The official Ruby image leaves the gem directory writable by everyone, so
# that any user can `gem install` into it. Nothing should here.
RUN chmod -R go-w "${BUNDLE_PATH}"

USER 1000:1000

# One worker process with one reactor, on port 80, Kamal’s default app_port.
# The port is not published on the host: only kamal-proxy and containers on the
# same Docker network reach it. --count 1 keeps the in-memory registry correct
# (see Socket2Me::App).
EXPOSE 80
CMD ["bundle", "exec", "falcon", "serve", "--bind", "http://0.0.0.0:80", "--count", "1"]
