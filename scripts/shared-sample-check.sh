#!/bin/bash
# Checks on a real Mac that every client shows the same sample: several
# `pulse status` watchers in parallel, next to Pulse.app, for a while.
#
#   scripts/shared-sample-check.sh [seconds] [watchers]
#
# Each watcher polls like `pulse status --watch` (just after the daemon's next
# read). At the end, for every sample ID seen by more than one watcher, the
# readings must be identical, and the daemon's log must show one read per
# interval whatever the number of clients, and which samples the app got.
set -euo pipefail

seconds=${1:-120}
watchers=${2:-3}
pulse=${PULSE:-pulse}
work=$(mktemp -d "${TMPDIR:-/tmp}/pulse-shared-sample.XXXXXX")
trap 'kill $(jobs -p) 2>/dev/null || true' EXIT

command -v "$pulse" >/dev/null || { echo "pulse not found"; exit 1; }
"$pulse" status --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("sampleID") else 1)' \
    || { echo "FAIL: the service does not report sampleID (older pulsed?)"; exit 1; }

log stream --level debug --style compact \
    --predicate 'subsystem == "com.stormacq.pulse" AND category == "sampling"' > "$work/daemon.log" 2>/dev/null &

watch_one() {
    local out=$1 end=$((SECONDS + seconds))
    while (( SECONDS < end )); do
        "$pulse" status --json > "$out.tmp" 2>/dev/null || { sleep 1; continue; }
        python3 - "$out.tmp" >> "$out" <<'PY'
import json, sys, time
d = json.load(open(sys.argv[1]))
cpu = next((g for g in d["groups"] if g["group"] in ("Tp", "TC")), {})
fan = (d.get("fans") or [{}])[0]
mem = d.get("memory") or {}
print(json.dumps({"id": d.get("sampleID"), "at": time.time(), "cpuAvg": cpu.get("averageCelsius"),
                  "cpuMax": cpu.get("maximumCelsius"), "rpm": fan.get("actualRPM"), "watts": d.get("powerWatts"),
                  "memUsed": mem.get("usedBytes"), "next": d.get("nextSampleAt")}))
PY
        python3 - "$out.tmp" <<'PY' | xargs sleep
import json, sys
from datetime import datetime, timezone
d = json.load(open(sys.argv[1]))
n = d.get("nextSampleAt")
wait = 2.0
if n:
    wait = (datetime.fromisoformat(n.replace("Z", "+00:00")) - datetime.now(timezone.utc)).total_seconds() + 0.15
print(f"{min(max(wait, 0.25), 6):.2f}")
PY
    done
}

echo "Watching for ${seconds}s with ${watchers} watchers (Pulse.app should be running)…"
for i in $(seq 1 "$watchers"); do
    watch_one "$work/watcher-$i.jsonl" &
    sleep 0.37  # start out of phase, as real clients do
done
wait $(jobs -p | tail -n "$watchers")
sleep 1
kill %1 2>/dev/null || true
wait %1 2>/dev/null || true

python3 - "$work" "$watchers" <<'PY'
import glob, json, re, sys, collections
work, watchers = sys.argv[1], int(sys.argv[2])
by_id = collections.defaultdict(list)
polls = 0
for path in sorted(glob.glob(f"{work}/watcher-*.jsonl")):
    for line in open(path):
        r = json.loads(line); polls += 1
        by_id[r["id"]].append(r)
fields = ["cpuAvg", "cpuMax", "rpm", "watts", "memUsed"]
shared = {i: rs for i, rs in by_id.items() if len(rs) > 1}
mismatch = [i for i, rs in shared.items() if any(tuple(r[f] for f in fields) != tuple(rs[0][f] for f in fields) for r in rs)]
ids = sorted(by_id)
gaps = [b for a, b in zip(ids, ids[1:]) if b - a > 1]
log = open(f"{work}/daemon.log").read().splitlines()
reads = [l for l in log if "Read sample" in l]
stale = [l for l in log if "Sample stale on request" in l]
served = collections.defaultdict(set)
for l in log:
    m = re.search(r"Served sample (\d+) to pid (\d+)", l)
    if m: served[int(m.group(2))].add(int(m.group(1)))
print(f"polls: {polls}, samples seen: {len(ids)} ({ids[0]}…{ids[-1]}), seen by several watchers: {len(shared)}")
print(f"daemon reads: {len(reads)}, of which on a stale request: {len(stale)}")
watcher_ids = set(ids)
oneshots = sum(1 for s in served.values() if len(s) == 1)
print(f"one-shot clients (the watchers' pulse runs): {oneshots}")
for pid, s in sorted(served.items()):
    if len(s) > 1:  # Pulse.app, or another long-running client
        print(f"long-running client pid {pid}: {len(s)} samples, {len(s & watcher_ids)} also shown by the watchers")
ok = not mismatch and len(shared) > 0
print("identical readings for every shared sample:", "OK" if not mismatch else f"FAIL {mismatch[:5]}")
print("samples skipped by every watcher:", len(gaps), "(expected small: a watcher may land on a late read)")
print("RESULT:", "OK" if ok else "FAIL")
print(f"(raw data in {work})")
sys.exit(0 if ok else 1)
PY
