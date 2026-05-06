# Triggers ObjectSpace.dump_all on SIGURG — both Puma and Solid Queue
# children inherit this handler from the forking parent. Output goes to
# storage/heaps/heap-<pid>-<ts>.ndjson, which heapy can diff.
#
# SIGURG (rather than SIGUSR1 / SIGUSR2) because Puma claims both USR
# signals for its restart machinery and would overwrite our trap.
#
#   docker exec <container> bash -c \
#     'for p in $(pgrep -f "puma|solid"); do kill -URG $p; done'
#
# Safe to leave installed; the handler is a no-op until signalled.
require "objspace"
require "fileutils"

# Capture file:line for every allocation so heapy diff can attribute
# retained objects to source locations. Adds ~10–20% allocation overhead;
# only worth it during a leak hunt, not for production.
ObjectSpace.trace_object_allocations_start

Signal.trap("URG") do
  dir = "/app/storage/heaps"
  begin
    FileUtils.mkdir_p(dir)
    # Full GC before dumping, otherwise heapy diff over-reports retention:
    # young-generation objects allocated since the last GC will appear in
    # both A and B and be miscounted as "still alive" without ever being
    # promoted. This makes "did it survive GC" the actual filter.
    GC.start(full_mark: true, immediate_sweep: true)
    ts = Time.now.utc.strftime("%Y%m%dT%H%M%S")
    path = "#{dir}/heap-#{Process.pid}-#{ts}.ndjson"
    File.open(path, "w") { |f| ObjectSpace.dump_all(output: f) }
    STDERR.puts "[heap-dump] pid=#{Process.pid} -> #{path}"
  rescue => e
    STDERR.puts "[heap-dump] pid=#{Process.pid} error: #{e.class}: #{e.message}"
  end
end
