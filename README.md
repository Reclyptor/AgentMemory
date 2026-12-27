# AgentMemory

The container image for the cluster's [agentmemory](https://github.com/rohitg00/agentmemory)
server, built from a pinned upstream release and published to
`ghcr.io/reclyptor/agentmemory`.

Deployed by Flux from [`Reclyptor/Kubernetes`](https://github.com/Reclyptor/Kubernetes)
as `infra/agentmemory`.

## What the image carries

The image follows upstream's own `deploy/Dockerfile` and `deploy/runtime/` at the
pin: one container in which tini starts upstream's entrypoint, which drops to
`node` (UID 1000) and runs `iii compose --up`. Compose owns the iii engine
(0.25.1) and supervises the `state` (0.22.22) and `http` (0.22.8) registry
workers and the agentmemory worker. The four pins live together at the top of
the [`Dockerfile`](Dockerfile).

- agentmemory, built from `AGENTMEMORY_COMMIT` using upstream's deploy build,
  with its test suite run during the build.
- The local embedding model (`Xenova/all-MiniLM-L6-v2`), warmed into the
  package's cache with the options agentmemory's local provider uses.
- The `state` and `http` registry workers, downloaded at build time by
  `iii compose build` and checked against the registry's checksums, with the
  compose lock that pins them. Upstream's runtime downloads them on first start;
  [`runtime/seed-registry-workers.sh`](runtime/seed-registry-workers.sh)
  installs them into `/data/compose-state/packages` and the lock next to the
  served compose file before handing over to upstream's entrypoint.

So the pod needs no npm, GitHub, Hugging Face or iii registry egress: the image
starts with `--network none` on an empty volume.

The current pin is v0.9.40.

Everything persistent lives on `/data`: the state store
(`/data/state_store.db`, the same file-based store the 0.22.1 engine wrote, read
in place), the compose state and worker cache, logs, and the engine
configuration. The previous runtime wrote the volume as UID 65532; on first
start upstream's entrypoint changes the whole tree to 1000 once and writes
`/data/.ownership-migrated-node-v1`. Don't run an older image against the volume
after that.

Ports: 3111 is the REST API, including the native MCP endpoint at
`/agentmemory/mcp`; 3113 is the viewer; the engine listens on 49134 on loopback
only.

The compose manifest forwards an explicit list of variables to the agentmemory
worker (`environment` in upstream's `deploy/runtime/worker-compose.yaml`);
anything else set on the container doesn't reach it. A provider key alone no
longer turns on LLM features: set `AGENTMEMORY_LLM_PROVIDER` too (`openai` for an
OpenAI-compatible endpoint such as vLLM).

## Patches

`patches/` holds changes applied on top of the pin, each carrying only source
and test changes. Open upstream PRs are named `<PR number>-<slug>.patch`;
fixes with no upstream PR are named `local-<slug>.patch` and apply after them.
The build fails if one stops applying.

- `1496-openai-extra-body.patch`: upstream #1496, `OPENAI_EXTRA_BODY`, a JSON
  object merged into every OpenAI-compatible chat request, and forwarded by the
  compose manifest. The cluster uses it to send a vLLM `priority`, so
  agentmemory's background work yields to interactive agents.
- `local-observation-scope-reads.patch`: `mem::observe` and `mem::compress`
  stop listing the session's whole observation scope on every write. `StateKV`
  keeps running per-session totals of the observation scopes it writes
  (`src/state/observation-tally.ts`), loaded with one list per session; the
  source budget reads them, and a durable id the point read misses is looked up
  through them. A capped session lists its scope only when it reaches the cap,
  to pick eviction victims. Upstream lists the scope on every new observation
  and every compression, which is quadratic over a session and, once the scope
  passes the SDK's frame limit, drops the worker connection on every capture
  into that session. Upstream v0.9.40 still does this.

## Tags

- `<version>-<upstream commit>[-pr<N>...][-<slug>...]` (for example
  `0.9.40-43a6748-pr1496-observation-scope-reads`) is the pin the cluster
  references, with one `-pr<N>` per upstream PR patch and one `-<slug>` per
  local patch.
- `<pin>-<timestamp>-<repo commit>` is immutable per build. Docker caps a tag
  at 128 characters, so keep patch names short.

## Testing

```bash
docker build -t agentmemory:local .
tests/smoke.sh agentmemory:local
```

The smoke test starts the image with `--network none` on an empty volume, and
checks that the worker runs as UID 1000, saving, keyword and semantic search,
and that the vector index survives a restart without re-embedding. CI runs the
same script before anything is pushed.

## Bumping

1. Change `AGENTMEMORY_COMMIT` and, with upstream's `deploy/Dockerfile`, the
   iii engine and registry worker pins in the `Dockerfile`, and delete any
   patch whose PR the new release contains.
2. Push to `master`. CI builds, tests and publishes.
3. In the same change set, update the image tag in `Reclyptor/Kubernetes`
   `infra/agentmemory`, and the client pin in `modules/home/agentmemory.nix` in
   the nixos repo.
