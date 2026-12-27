# agentmemory built from an upstream release, for the cluster's agentmemory pod.
#
# This follows upstream's deploy/Dockerfile at the pinned release: one container
# where tini starts upstream's entrypoint, which runs `iii compose --up`. Compose
# owns the iii engine and supervises the registry workers state and http and the
# agentmemory worker. Update the four pins together, as upstream does.
#
# patches/ holds open upstream PRs applied on top of the pin, named
# <PR number>-<slug>.patch, then local fixes with no upstream PR, named
# local-<slug>.patch. Drop each one once a release contains its change.
#
# The pod has no internet egress, so the image carries everything upstream's
# runtime would download: the local embedding model, and the registry workers
# with the compose lock that pins them, which runtime/seed-registry-workers.sh
# installs into /data before handing over to upstream's entrypoint.

ARG AGENTMEMORY_COMMIT=43a6748da1d8237b271fe6263e18e6311bc77198
ARG III_VERSION=0.25.1
ARG STATE_VERSION=0.22.22
ARG HTTP_VERSION=0.22.8

FROM node:24-slim AS agent-build
ARG AGENTMEMORY_COMMIT
# git applies the patches; the test suite shells out to the rest, as upstream's
# CI runner provides them.
RUN apt-get update \
 && apt-get install -y --no-install-recommends git zip unzip python3 \
 && rm -rf /var/lib/apt/lists/*
ADD https://codeload.github.com/rohitg00/agentmemory/tar.gz/${AGENTMEMORY_COMMIT} /tmp/src.tar.gz
COPY patches/ /tmp/patches/
WORKDIR /opt/agentmemory
# Several tests read the checkout through git (ls-files, rev-parse), as in
# upstream's CI, so the patched tree is committed to a fresh repository.
RUN tar xzf /tmp/src.tar.gz --strip-components=1 \
 && for p in /tmp/patches/*.patch; do [ -e "$p" ] || continue; git apply --verbose "$p"; done \
 && git init -q \
 && git add -A \
 && git -c user.name=build -c user.email=build@localhost commit -qm "${AGENTMEMORY_COMMIT} with patches"
# Upstream's deploy build, with its test suite run before the dev dependencies
# are pruned. npm test builds first (pretest).
RUN npm install --no-fund --no-audit --package-lock=false \
 && npm test \
 && npm prune --omit=dev --no-fund --no-audit \
 && node scripts/deploy/prune-onnx.mjs

FROM iiidev/iii:${III_VERSION} AS iii-engine

FROM node:24-slim
ARG AGENTMEMORY_COMMIT
ARG III_VERSION
ARG STATE_VERSION
ARG HTTP_VERSION
# image.source links the ghcr package to this repo; image.url and the upstream
# commit label name what was built.
LABEL org.opencontainers.image.title="agentmemory" \
      org.opencontainers.image.description="agentmemory built from upstream commit ${AGENTMEMORY_COMMIT} on the iii ${III_VERSION} compose runtime" \
      org.opencontainers.image.source="https://github.com/Reclyptor/AgentMemory" \
      org.opencontainers.image.url="https://github.com/rohitg00/agentmemory" \
      io.github.rohitg00.agentmemory.commit="${AGENTMEMORY_COMMIT}"

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates gosu tini \
 && apt-get clean \
 && find /var/lib/apt/lists -mindepth 1 -delete

COPY --from=iii-engine /app/iii /usr/local/bin/iii
RUN iii --version 2>&1 | tr -s " \t" "\n" | grep -qxF "${III_VERSION}" \
 || { echo "iiidev/iii:${III_VERSION} does not contain iii ${III_VERSION}" >&2; exit 1; }

WORKDIR /opt/agentmemory
RUN chown node:node /opt/agentmemory
COPY --from=agent-build --chown=node:node /opt/agentmemory/package.json ./package.json
COPY --from=agent-build --chown=node:node /opt/agentmemory/node_modules ./node_modules
# npm can silently skip failed optional installs; local embeddings must load in the final image.
RUN node --input-type=module -e "await import('@huggingface/transformers')"
COPY --from=agent-build --chown=node:node /opt/agentmemory/dist ./dist
COPY --from=agent-build --chown=node:node --chmod=644 /opt/agentmemory/deploy/runtime/agentmemory.worker.yaml /opt/agentmemory/iii.worker.yaml
COPY --from=agent-build --chown=node:node --chmod=644 /opt/agentmemory/deploy/runtime/worker-compose.yaml /opt/agentmemory/worker-compose.yaml
COPY --from=agent-build --chmod=0755 /opt/agentmemory/deploy/runtime/entrypoint.sh /usr/local/bin/agentmemory-entrypoint
COPY --chmod=0755 runtime/seed-registry-workers.sh /usr/local/bin/agentmemory-seed-registry-workers

# Download the registry workers the compose file pins, verified against the
# registry's checksums, and keep the lock that records them.
RUN STATE_VERSION="${STATE_VERSION}" HTTP_VERSION="${HTTP_VERSION}" \
    III_COMPOSE_STATE_DIR=/opt/iii-compose III_TELEMETRY_ENABLED=false \
    iii compose build --file /opt/agentmemory/worker-compose.yaml \
 && test -s /opt/agentmemory/worker-compose.lock \
 && ls -d "/opt/iii-compose/packages/state-${STATE_VERSION}-"* "/opt/iii-compose/packages/http-${HTTP_VERSION}-"* >/dev/null

# Load the model agentmemory's local provider uses, with the same options
# (src/providers/embedding/local.ts), so its files land in the package's cache,
# and prove an embedding works.
USER node
RUN node --input-type=module -e ' \
      const { pipeline } = await import("@huggingface/transformers"); \
      const extract = await pipeline("feature-extraction", "Xenova/all-MiniLM-L6-v2", { dtype: "q8" }); \
      const out = await extract(["warm the cache"], { pooling: "mean", normalize: true }); \
      if (out.dims.at(-1) !== 384) throw new Error(`unexpected embedding size ${out.dims}`); \
      console.log("embedding ok", out.dims);'
USER root

ENV III_VERSION=${III_VERSION} \
    STATE_VERSION=${STATE_VERSION} \
    HTTP_VERSION=${HTTP_VERSION} \
    AGENTMEMORY_DATA_DIR=/data \
    HOME=/data/home \
    III_COMPOSE_STATE_DIR=/data/compose-state \
    III_ENGINE_PORT=49134 \
    III_REST_PORT=3111 \
    III_VIEWER_PORT=3113 \
    III_TELEMETRY_ENABLED=false \
    MALLOC_ARENA_MAX=2

EXPOSE 3111 3113

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:3111/agentmemory/livez').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/agentmemory-seed-registry-workers"]
