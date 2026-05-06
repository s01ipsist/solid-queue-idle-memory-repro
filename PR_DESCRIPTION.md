# Memoize `Runnable#mode` to stop allocating per poll

## Summary

`SolidQueue::Processes::Runnable#mode` re-runs `(@mode || DEFAULT_MODE).to_s.inquiry`
on every call, allocating a fresh `String` and `ActiveSupport::StringInquirer`.
Because the poll loops invoke `running_as_fork?` / `running_async?` /
`running_inline?` (all of which call `#mode`) from `shutting_down?` on every
iteration, every dispatcher / worker / scheduler tick produces redundant
allocations for a value that never changes after the supervisor sets it.

This PR restores the pre-960694e8 semantic of "compute the inquiry once,
cache it" by moving the inquiry into a custom `mode=` writer and switching
the reader to memoize the default fallback.

## How this regressed

The current per-call allocation was introduced in
[`960694e8`](https://github.com/rails/solid_queue/commit/960694e8dbf42fb87ab2f6ad27aabd54f62d4052)
("Extract Supervised concern from Runnable"). Before that commit, the mode
was set once in `#start`:

```ruby
def start(mode: :supervised)
  @mode = mode.to_s.inquiry
  ...
end

attr_reader :mode
```

After the refactor, the reader was replaced with:

```ruby
attr_writer :mode

def mode
  (@mode || DEFAULT_MODE).to_s.inquiry
end
```

The intent of the change (allowing the writer to be called separately) is
preserved by the patch — the inquiry is just done at write time.

## The diff

```ruby
-    attr_writer :mode
+    def mode=(value)
+      @mode = (value || DEFAULT_MODE).to_s.inquiry
+    end
…
-      def mode
-        (@mode || DEFAULT_MODE).to_s.inquiry
-      end
+      def mode
+        @mode ||= DEFAULT_MODE.to_s.inquiry
+      end
```

Behaviour is identical: `instance.mode = :inline` still results in
`instance.mode.inline?` returning true, and an unset mode still defaults to
`:async`. The only change is *when* the inquiry wrapping happens — once at
write time instead of once per read.

## Reproduction harness

[`solid-queue-idle-memory-repro`](https://github.com/<TODO-fork-url>/solid-queue-idle-memory-repro)
is two minimal Rails 8.1 apps (one with `--skip-solid`, one with the
in-Puma SQ plugin), run side-by-side at zero traffic with summed-RSS
sampling and SIGURG-triggered `ObjectSpace.dump_all`. The README walks
through methodology, results, and caveats; the validation patch in
`app-sq-idle/config/initializers/sq_runnable_memoize.rb` applies the
equivalent of this PR as a monkeypatch and was used to confirm the fix
lands cleanly before this PR was opened.

Headline numbers from the harness:

- `app-async` (control): RSS flat at idle.
- `app-sq-idle` (default config): ~30–50 kB/min RSS growth at idle.
- After 60 minutes of idle, `runnable.rb:36` shows up in `heapy diff`
  with **376 retained Strings** and **367 retained StringInquirers** in
  the dispatcher process alone (per hour).
- With this patch applied as a monkeypatch and `GC.start(full_mark: true)`
  before each heap dump, the line disappears from the diff entirely.

The bigger-picture observation (~3 GB/month allocator-fragmentation drift
from poll-loop churn) is best addressed by process recycling, which is
already proposed as #262 — this PR isn't trying to fix that, just to
remove one specifically-Solid-Queue-side contributor.

## Related issues

This is a small, narrow fix. The broader memory-growth reports in #262,
#330, and #405 likely have additional contributors (allocator
fragmentation under the polling architecture, cumulative AR query cache
growth, etc.) that aren't addressed here. But this is one allocation
hotspot that's clearly attributable to a Solid Queue source line and has
a trivial fix.

## Methodology note

For anyone else doing heap diffs on poll-loop processes: `heapy diff`
will dramatically over-report retention unless you call
`GC.start(full_mark: true, immediate_sweep: true)` immediately before
`ObjectSpace.dump_all`. Without that, young-generation objects allocated
since the last GC appear in both snapshots and look like leaks. With it,
real retention shows up. (My initial diffs against this codebase pointed
at `ActiveSupport::Notifications::Fanout` and `ActiveRecord::Relation`
retention; both turned out to be young-gen artifacts that GC cleanly.)

## Tests

Full test suite passes against SQLite (`227 runs, 1299 assertions, 0
failures, 0 errors`). No new tests added — the existing dispatcher /
worker / scheduler tests already exercise the modes that read this
value.
