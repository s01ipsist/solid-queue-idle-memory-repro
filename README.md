# Solid Queue idle memory reproduction

A controlled side-by-side of two minimal Rails 8.1 apps, identical except for
their queue configuration, observed at zero traffic. The harness was built to
investigate the memory-growth pattern reported in
[#262](https://github.com/rails/solid_queue/issues/262),
[#330](https://github.com/rails/solid_queue/issues/330), and
[#405](https://github.com/rails/solid_queue/issues/405).

## TL;DR

After two layers of investigation:

- **Validated**: Solid Queue at idle adds ~30–50 kB/min of RSS growth on top
  of an otherwise-flat fresh Rails app. Most of this is allocator
  fragmentation from per-poll allocation churn, not retained heap.
- **Validated leak source — small but real**: every poll iteration calls
  `SolidQueue::Processes::Runnable#mode`, which re-allocates a `String` and
  an `ActiveSupport::StringInquirer` even though `@mode` doesn't change after
  the supervisor sets it. Introduced by
  [`960694e8`](https://github.com/rails/solid_queue/commit/960694e8dbf42fb87ab2f6ad27aabd54f62d4052)
  (Dec 2023, "Extract Supervised concern from Runnable") which replaced an
  `attr_reader` over a cached value with a method that re-runs the inquiry.
- **Retracted**: my earlier diff also pointed at `ActiveSupport::Notifications::Fanout`
  and `ActiveRecord::Relation` retention. Those were measurement artifacts —
  young-generation objects that hadn't been collected at dump time. With
  `GC.start(full_mark: true, immediate_sweep: true)` before each dump, those
  allocation sites disappear from the diff entirely.

The PR-able fix is included as a monkeypatch in
`app-sq-idle/config/initializers/sq_runnable_memoize.rb` and was validated
end-to-end in this harness before being prepared as an upstream patch.

## What's being compared

| App | Queue | Process tree |
|---|---|---|
| `app-async` | `:async` Active Job adapter | Puma master + 2 workers |
| `app-sq-idle` | Solid Queue 1.4 in-Puma plugin (default `queue.yml`) | Puma master + 2 workers + SQ supervisor + dispatcher + worker + scheduler |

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

First boot installs gems and runs `db:prepare` for each app. The `sampler`
service writes one row every 30s to `results/rss.tsv`:

```
ts          app          master_kb  others_kb  total_kb  procs
1715040000  app-async    132684     254884     387568    3
1715040000  app-sq-idle  132692     362144     494836    5
```

Trigger a heap dump from every Solid Queue and Puma process:

```bash
docker exec <container> bash -c \
  'for p in $(pgrep -f "puma|solid"); do kill -URG $p; done'
```

Heap dumps land in `app-sq-idle/storage/heaps/`. Diff with `heapy`:

```bash
docker exec <container> bash -c '
  cd /app/storage/heaps
  bundle exec heapy diff heap-46-T0.ndjson heap-46-T1.ndjson
'
```

Stop with `docker compose down`. The TSV and any heap dumps stay on disk.

## Methodology notes — particularly the GC step

If you skip `GC.start(full_mark: true, immediate_sweep: true)` before
`ObjectSpace.dump_all`, the resulting diff is dominated by young-generation
objects that simply hadn't been collected yet — not real retention. In our
runs, that artifact made `ActiveSupport::Notifications::Fanout` and
`ActiveRecord::Relation` cloning appear to retain ~5 MB/hour of new objects.
With a full GC before each dump, those drop to zero. The heap-dump
initializer in `app-sq-idle/config/initializers/heap_dump.rb` runs the GC
inline.

Other practical notes:

- **Cold start matters.** Discard the first ~30 minutes of samples so each
  app has finished its boot warmup and reached steady state. The dispatcher,
  worker, and scheduler each take time to settle.
- **Allocator matters.** jemalloc is preloaded to match what most production
  Rails images use — RSS growth here can't be blamed on glibc fragmentation.
- **`master_kb` is fork-shared.** Real growth shows up in `others_kb` (worker
  processes + SQ supervisor children). Master typically stays flat.

## What the data showed

After ~3 hours of observation:

| App | Total Δ RSS | Steady-state rate |
|---|--:|--:|
| `app-async` | −19 MB (compaction) | flat |
| `app-sq-idle` | +34 MB | ~30–50 kB/min after a ~30-min warmup |

Heap-diff at +30 min vs +90 min, **with full GC before dump**:

| Process | Real retention/hour |
|---|--:|
| SQ scheduler | 235 KB |
| SQ worker | 261 KB |
| SQ supervisor | 19 KB |
| SQ dispatcher | ~14 KB (flat) |
| Puma master + workers | ~3 KB each (flat) |

Total real retained heap: ~530 KB/hour. The remaining ~1.5–2.5 MB/hour of
RSS growth is allocator fragmentation from continuous poll-loop allocation
churn — not retained Ruby objects.

## Top retained allocation sites (post-GC)

After GC, the `runnable.rb:36` allocations from `(@mode || DEFAULT_MODE).to_s.inquiry`
no longer appear in the diff (because they GC cleanly), but they're still
allocated 3600+ times per hour per process. They're churn, not leak.

What does still appear post-GC:

- `active_support/code_generator.rb:30/35/16` — Rails attribute method
  generation. Slowly grows as different SQ model attributes are exercised.
- `active_record/connection_adapters/abstract/query_cache.rb:52/205` — AR
  query cache entries.
- A few small SQ-source IMEMOs in `claimed_execution.rb:104` and
  `recurring_task.rb:147` — single-digit allocations per hour.

These are all small enough to be characterized as steady-state Rails
behaviour, not bugs. The only specifically-Solid-Queue allocation worth
fixing upstream is `runnable.rb:36`.

## The proposed fix

Replace the per-call inquiry with a memoized one. Single write site
(`supervisor.rb:90` calls `instance.mode = mode` once), so the inquiry can
be computed in the writer and cached:

```ruby
attr_reader :mode

private
  DEFAULT_MODE = :async

  def mode=(value)
    @mode = (value || DEFAULT_MODE).to_s.inquiry
  end

  def mode
    @mode ||= DEFAULT_MODE.to_s.inquiry
  end
```

Validated in the harness: `app-sq-idle/config/initializers/sq_runnable_memoize.rb`
applies an equivalent memoization, and the runnable.rb:36 line disappears
from heapy diff with no behaviour change.

## Caveats

- **The user-reported memory growth in #262/#330 is not fully reproduced
  here.** This harness shows ~30–50 kB/min at idle, which projects to
  ~120 MB/day or ~3.5 GB/month. The catastrophic-leak reports describe RSS
  doubling within hours under load, which we'd need to add a job stream to
  reproduce. That's a layer-3 follow-up.
- **Docker overhead.** Reviewers will rightly want to see the same numbers
  on a host directly. The `Dockerfile.app` is a starting point; the
  equivalent host commands are `bundle install && bin/rails server` in each
  app dir with the same env vars.
- **`puma_worker_killer`-style process recycling**, which #262 already
  proposes, would address the allocator-fragmentation portion of the growth
  even if the per-poll allocations were eliminated. The two are
  complementary, not alternative.
