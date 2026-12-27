#!/usr/bin/env bash
# Runs the image the way the cluster does and checks what the cluster depends
# on: with no network and an empty data volume it comes up (so it downloads
# nothing at startup), memories are saved, keyword and semantic search both
# answer, and the vector index survives a restart without re-embedding.
#
# Usage: tests/smoke.sh <image>
set -euo pipefail

image="${1:?usage: tests/smoke.sh <image>}"
secret=smoke
app=agentmemory-smoke
data=agentmemory-smoke-data

cleanup() {
  docker rm -f "$app" >/dev/null 2>&1 || true
  docker volume rm "$data" >/dev/null 2>&1 || true
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; docker logs "$app" 2>&1 | tail -40 >&2; exit 1; }

cleanup
docker volume create "$data" >/dev/null

# --network none leaves only loopback, which is all the container's engine,
# workers and REST API need. Verbose boot logging reports how the vector index
# was loaded.
start_app() {
  docker run -d --name "$app" --network none -v "$data:/data" \
    -e EMBEDDING_PROVIDER=local -e AGENTMEMORY_SECRET="$secret" -e AGENTMEMORY_VERBOSE=1 \
    "$image" >/dev/null
  for _ in $(seq 90); do
    if docker exec "$app" node -e 'fetch("http://127.0.0.1:3111/agentmemory/livez").then(r=>process.exit(r.ok?0:1),()=>process.exit(1))' 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  fail "agentmemory never became live"
}

# Calls the REST API from inside the container and prints the JSON body.
api() {
  docker exec "$app" node -e '
    const [method, path, body] = process.argv.slice(1);
    fetch("http://127.0.0.1:3111/agentmemory" + path, {
      method,
      headers: { Authorization: "Bearer '"$secret"'", "Content-Type": "application/json" },
      body: body || undefined,
    }).then(async (r) => {
      const text = await r.text();
      if (!r.ok) { console.error(r.status, text); process.exit(1); }
      console.log(text);
    });' "$@"
}
status() { api GET /status | node -e 'const s=JSON.parse(require("fs").readFileSync(0));console.log(s.index.vectorDocuments, s.index.pendingVectorBackfill)'; }

start_app
# Upstream's entrypoint drops to node (UID 1000) for compose and its workers.
uids="$(docker exec "$app" node -e '
  const fs = require("fs");
  const uids = new Set();
  for (const pid of fs.readdirSync("/proc").filter((p) => /^\d+$/.test(p) && p !== String(process.pid))) {
    try {
      if (!fs.readFileSync(`/proc/${pid}/cmdline`, "utf8").includes("dist/index.mjs")) continue;
      uids.add(fs.readFileSync(`/proc/${pid}/status`, "utf8").match(/^Uid:\s+(\d+)/m)[1]);
    } catch {}
  }
  console.log([...uids].join(","));')"
[ "$uids" = 1000 ] || fail "the agentmemory worker runs as UID '$uids', expected 1000"

api POST /remember '{"title":"ZFS padding","content":"The flashstor pool filled up because RAIDZ2 padded every 4K block","type":"fact"}' >/dev/null
api POST /remember '{"title":"Factorio restart","content":"The Factorio server was restarted after a config change","type":"fact"}' >/dev/null

api POST /search '{"query":"RAIDZ2 padded","limit":5}' | grep -q 'flashstor' || fail "keyword search missed the saved memory"
top="$(api POST /smart-search '{"query":"disk running out of space","limit":1}' | node -e 'console.log(JSON.parse(require("fs").readFileSync(0)).results[0]?.title ?? "")')"
case "$top" in *ZFS*|*flashstor*) ;; *) fail "semantic search ranked '$top' first" ;; esac

expect_vectors() {
  local vectors pending
  read -r vectors pending < <(status)
  if [ "$vectors" != 2 ] || [ "$pending" != 0 ]; then
    fail "$1: expected 2 vectors and none pending, got $vectors/$pending"
  fi
}
expect_vectors "after saving"

# A clean shutdown must persist the index; the next boot loads it as is.
docker stop -t 60 "$app" >/dev/null
docker rm "$app" >/dev/null
start_app
expect_vectors "after restart"
# Compose keeps each worker's output under its state directory on /data.
worker_log="$(docker exec "$app" sh -c 'cat /data/compose-state/*/agentmemory/logs/agentmemory.log')"
grep -q 'Loaded persisted vector index (2 vectors)' <<<"$worker_log" || fail "restart did not load the saved vector index"
grep -q 'Vector backfill' <<<"$worker_log" && fail "restart queued embeddings instead of loading the saved index"

echo "smoke test passed"
