# AgentMemory

The container image for the cluster's [agentmemory](https://github.com/rohitg00/agentmemory)
worker, built from a pinned upstream commit and published to
`ghcr.io/reclyptor/agentmemory`.

Deployed by Flux from [`Reclyptor/Kubernetes`](https://github.com/Reclyptor/Kubernetes)
as `infra/agentmemory`. The pod runs it next to an `iiidev/iii` engine container,
whose version has to match the image's bundled `iii-sdk`.

## What the image carries

- agentmemory, built from `AGENTMEMORY_COMMIT` in the [`Dockerfile`](Dockerfile)
  using upstream's own release steps, with its test suite run during the build.
- The local embedding model (`Xenova/all-MiniLM-L6-v2`), so the pod never
  downloads anything at startup.

The current pin is v0.9.30 plus upstream #1507, which fixes 0.9.30 completing a
session at its first Stop (upstream issue #745). Move to the first npm release
that contains it once one ships.

`patches/` holds changes applied on top of the pin, each carrying only source
and test changes. Open upstream PRs are named `<PR number>-<slug>.patch`;
fixes with no upstream PR are named `local-<slug>.patch` and apply after them.
The build fails if one stops applying.

- `1496-openai-extra-body.patch`: upstream #1496, `OPENAI_EXTRA_BODY`, a JSON
  object merged into every OpenAI-compatible chat request. The cluster uses it
  to send a vLLM `priority`, so agentmemory's background work yields to
  interactive agents.
- `local-force-proxy-no-fallback.patch`: with `AGENTMEMORY_FORCE_PROXY` set,
  a failed or timed-out server call is returned as an error instead of being
  answered from the shim's local in-memory store. The fallback returned empty
  searches as if nothing matched, and kept saves where no server would see
  them. The cluster's claude.ai bridge sets the variable.
- `local-graph-retrieval-shared-index.patch`: graph retrieval builds the node
  index and adjacency once per query instead of once per matched entity.
  Search runs graph retrieval whenever the query names an entity (any
  capitalized word), and each traversal rebuilt both maps from the whole graph,
  so a query matching many nodes spent minutes in rebuilds and garbage
  collection with the event loop blocked ("Silver" took 45 s, "Kubernetes"
  over 3 min). Upstream has since replaced this traversal with indexed
  adjacency postings; drop the patch when the pin moves past that.
- `local-observation-scope-reads.patch`: `mem::observe` and `mem::compress`
  stop listing the session's whole observation scope on every write. Observe
  dedups a durable id with one `state::get`; the per-session cap and the source
  budget read running per-session totals (`src/state/observation-tally.ts`)
  that `StateKV` keeps current on every observation write, loaded with one list
  per session. Upstream lists the scope on every observation and compression,
  which is quadratic over a session and, once the scope passes the SDK's
  100 MiB frame limit, drops the worker connection on every capture into that
  session. Upstream v0.9.33 still does this.
- `local-reflect-bounds.patch`: the reflection bounds from upstream #1544,
  ported to the pin (#1544 itself targets a newer tree). A cluster's concepts
  are capped at 32, its evidence at 20 records per type within byte budgets,
  the prompt at 64 KiB, the model response at 64 KiB, and an insight's title
  and content at 256 B and 4 KiB. Reinforcing an insight refreshes its tags and
  provenance to the bounded set, which shrinks legacy records. Insight list and
  search validate `limit` (capped at 500) and refuse a response over the frame
  guard. Without it, every insight carried its whole graph cluster as tags and
  provenance (up to 5,784 concepts and 1,449 memory ids), and the insights
  scope outgrew what the engine can serialize. Drop it once the pin moves past
  a release that contains #1544.

## Tags

- `<version>-<upstream commit>[-pr<N>...][-<slug>...]` (for example
  `0.9.30-df3d4a8-pr1496-observation-scope-reads`) is the pin the cluster
  references, with one `-pr<N>` per upstream PR patch and one `-<slug>` per
  local patch.
- `<version>-<upstream commit>-<timestamp>-<repo commit>` is immutable per
  build.

## Testing

```bash
docker build -t agentmemory:local .
tests/smoke.sh agentmemory:local
```

The smoke test runs the image against the matching iii engine and checks
saving, keyword and semantic search, and that the vector index survives a
restart. CI runs the same script before anything is pushed.

## Bumping

1. Change `AGENTMEMORY_COMMIT` in the `Dockerfile`, and delete any patch whose
   PR the new commit contains.
2. Push to `master`. CI builds, tests and publishes.
3. In the same change set, update the image tag (and the engine version if the
   bundled `iii-sdk` moved) in `Reclyptor/Kubernetes` `infra/agentmemory`, and
   the client pin in `modules/home/agentmemory.nix` in the nixos repo.
