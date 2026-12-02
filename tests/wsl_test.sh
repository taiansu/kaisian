#!/bin/bash
# Exercises setup.sh's WSL path in Ubuntu. The fixture repository is created locally;
# only apt and the GNU Stow source archive need network access in the full e2e mode.
set -u

TESTS=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)
REPO=$(cd "$TESTS/.." && pwd -P)
MODE=${1:-full}
case "$MODE" in
  --quick|quick) MODE=quick ;;
  --full|full|--e2e|e2e) MODE=full ;;
  *)
    printf 'usage: %s [--quick|--full]\n' "$0" >&2
    exit 2
    ;;
esac

command -v docker >/dev/null 2>&1 || { echo 'docker is required' >&2; exit 1; }
docker run --rm -v "$REPO:/repo:ro" ubuntu:24.04 \
  bash /repo/tests/wsl/container_test.sh "$MODE"
