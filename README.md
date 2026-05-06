# Solid Queue idle memory reproduction

A controlled side-by-side of two minimal Rails 8.1 apps, identical except for
their queue configuration, observed at zero traffic. The goal is to give the
Solid Queue maintainers a reproducible test harness for the memory-growth
pattern reported in
[#262](https://github.com/rails/solid_queue/issues/262),
[#330](https://github.com/rails/solid_queue/issues/330), and
[#405](https://github.com/rails/solid_queue/issues/405).

## What's being compared

| App | Queue | Process tree | Hypothesis |
|---|---|---|---|
| `app-async` | `:async` Active Job adapter | Puma master + 2 workers | Flat RSS — control |
| `app-sq-idle` | Solid Queue 1.4 in-Puma plugin (default `queue.yml`) | Puma master + 2 workers + SQ supervisor + dispatcher + worker | Climbing RSS — case |

Both apps:

- Generated fresh via `rails new` (Rails 8.1.3, Ruby 4.0). The only generator
  flag that differs is `--skip-solid` on the control.
- SQLite, production environment, eager-loaded, jemalloc preloaded.
- Run `bin/rails server` under Puma cluster mode (2 workers × 3 threads).
- Receive zero HTTP traffic for the duration of the run.

The Solid Queue install generator's default `queue.yml` is left as-shipped:
1s dispatcher polling, 0.1s worker polling, 3 worker threads. This is
deliberately the out-of-the-box configuration most users see first.

## Running

```bash
docker compose up --build -d
```

First boot installs gems and runs `db:prepare` for each app — takes a few
minutes the first time, instant after that.

The `sampler` service writes one row every 30s to `results/rss.tsv`:

```
ts          app          master_kb  others_kb  total_kb  procs
1715040000  app-async    132684     254884     387568    3
1715040000  app-sq-idle  132692     362144     494836    5
…
```

Stop with `docker compose down`. The TSV stays in `results/`.

## What to look at

A flat curve for `app-async` and a climbing curve for `app-sq-idle` confirms
the pattern. Plot quickly with:

```bash
awk -F'\t' 'NR>1 {print $1"\t"$2"\t"$5}' results/rss.tsv \
  | gnuplot -persist -e '
      set datafile separator "\t"
      set xdata time; set timefmt "%s"
      set xlabel "time"; set ylabel "total RSS (kB)"
      plot "<cat" using 1:3:2 with linespoints lc variable title columnheader
    '
```

(Or import the TSV anywhere — Google Sheets, a notebook, etc.)

## Methodology notes

- **Cold start matters.** Discard the first ~10 minutes of samples so each
  app has finished its initial bundle-install / db:prepare / asset
  precompile and reached steady state.
- **Allocator matters.** jemalloc is preloaded to match what most production
  Rails images use — RSS growth here can't be blamed on glibc fragmentation.
  An interesting follow-up is running the same harness without
  `LD_PRELOAD=…libjemalloc.so` to quantify the allocator's contribution.
- **The `master_kb` column is fork-shared.** Real growth shows up in
  `others_kb` (worker processes + SQ supervisor children). Master can stay
  flat indefinitely while workers expand.

## If a signal is found, the next layers

This harness covers layer 1 of a three-layer investigation:

1. **Quantify** that the SQ app climbs while the control stays flat
   (this repo).
2. **Isolate the responsible thread.** SQ runs four kinds of poll loops —
   dispatcher, worker, scheduler, process-registry heartbeat. Stub each
   in turn (monkeypatch the relevant `poll`/`heartbeat` method to
   `sleep` instead) and re-run. Whichever variant flattens identifies
   the responsible loop.
3. **Identify the retained objects.** `ObjectSpace.dump_all` snapshots at
   hour 0 and hour N from the still-leaking variant, diffed with `heapy`.

Layer 2 and 3 will live in branches of this repo if layer 1 lands a signal.

## Caveats

- **A negative result is also useful.** If 24h of idle on this stripped
  harness shows flat RSS for both apps, the issues observed in real apps
  must come from job activity / app-specific code paths, and the harness
  needs to be expanded (e.g. enqueue and process a steady stream of
  no-op jobs) before any conclusions.
- **Docker overhead is real.** Reviewers will rightly want to see the same
  numbers on a host directly. The `Dockerfile.app` is a starting point;
  the equivalent host commands are `bundle install && bin/rails server`
  in each app dir with the same env vars.
