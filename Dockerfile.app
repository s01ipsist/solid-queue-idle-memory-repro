# Shared image for both apps. The only difference between containers is the
# bind-mounted source directory and a couple of env vars.
FROM ruby:4.0-slim

RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends \
      build-essential libyaml-dev sqlite3 libsqlite3-dev libjemalloc2 procps && \
    ln -s /usr/lib/$(uname -m)-linux-gnu/libjemalloc.so.2 /usr/local/lib/libjemalloc.so && \
    rm -rf /var/lib/apt/lists/*

# Match the production runtime image jemalloc preload that real apps use,
# so we're not measuring glibc-malloc fragmentation by accident.
ENV LD_PRELOAD=/usr/local/lib/libjemalloc.so

WORKDIR /app

# Run-time bundle install on first boot so a fresh clone of this repo
# doesn't need a host Ruby. This adds ~30s to first start; subsequent
# starts skip if Gemfile.lock didn't change.
CMD ["bash", "-lc", "bundle check || bundle install --quiet && \
                     bin/rails db:prepare && \
                     bin/rails server -b 0.0.0.0 -p 3000"]
