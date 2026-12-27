#!/bin/sh
# Installs the registry workers baked into the image where `iii compose` looks
# for them, then hands over to upstream's entrypoint. Compose keeps downloaded
# packages under $III_COMPOSE_STATE_DIR/packages and their pinned resolutions
# in a lock next to the compose file, so with both in place it starts the
# workers without reaching the registry. The pod has no egress to reach it.
set -eu

DATA_DIR="${AGENTMEMORY_DATA_DIR:-/data}"
STATE_DIR="${III_COMPOSE_STATE_DIR:-$DATA_DIR/compose-state}"
packages="$STATE_DIR/packages"

mkdir -p "$packages"
for package in /opt/iii-compose/packages/*; do
  target="$packages/$(basename "$package")"
  [ -e "$target" ] || cp -a "$package" "$target"
done
chown -R node:node "$packages"

# The lock always comes from the image, so the pins move with it. Upstream's
# entrypoint writes the compose file it serves to worker-compose.runtime.yaml.
cp /opt/agentmemory/worker-compose.lock "$DATA_DIR/worker-compose.runtime.lock"
chown node:node "$DATA_DIR/worker-compose.runtime.lock"

exec /usr/local/bin/agentmemory-entrypoint "$@"
