#!/usr/bin/env bash
# Runs the plugin's Atuin layer against a REAL atuin binary inside a container:
# no network, read-only repo mount, throwaway HOME. Nothing touches the host's Atuin.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="rex-atuin-e2e"
docker build -q -t "$IMAGE" "$ROOT/tests/e2e" >/dev/null
docker run --rm --network none --read-only --tmpfs /home/tester:uid=1000,gid=1000 \
  --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
  -v "$ROOT:/repo:ro" "$IMAGE"
