#!/usr/bin/env bash
# Run a command while holding the rig lock, so only one test run uses the Docker rig at a time.
#   rig/lock.sh make test
# Waits up to RIG_LOCK_WAIT seconds (default 3600). A lock whose holder process is gone is taken over.
set -euo pipefail
LOCK="${TMPDIR:-/tmp}/netsim-rig.lock"
WAIT="${RIG_LOCK_WAIT:-3600}"
[ "${NETSIM_RIG_LOCKED:-}" = 1 ] && exec "$@"   # already held by a parent

start=$(date +%s); said=0
until mkdir "$LOCK" 2>/dev/null; do
  holder="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
    echo "rig lock: holder $holder is gone; taking the lock" >&2
    rm -rf "$LOCK"; continue
  fi
  [ "$said" = 1 ] || { echo "rig lock: waiting for another rig run (pid ${holder:-?}: $(cat "$LOCK/what" 2>/dev/null || true))" >&2; said=1; }
  [ $(( $(date +%s) - start )) -lt "$WAIT" ] || { echo "rig lock: gave up after ${WAIT}s" >&2; exit 75; }
  sleep 5
done
echo $$ > "$LOCK/pid"; echo "$*" > "$LOCK/what"
trap 'rm -rf "$LOCK"' EXIT
NETSIM_RIG_LOCKED=1 "$@"
