#!/usr/bin/env bash
# Docker healthcheck for the autodeploy container.
# Healthy = the poll loop touched its marker recently, and we are not stuck in a
# git conflict or a long failure streak.
set -uo pipefail

REPO_DIR="${REPO_DIR:-/workspace/repo}"
STATE_DIR="$REPO_DIR/.deploy"
INTERVAL="${POLL_INTERVAL:-15}"
MAX_AGE=$(( INTERVAL * 6 + 30 ))

fail() { echo "$1"; exit 1; }

[ -f "$STATE_DIR/.last-check" ] || fail "poller has not run a check yet"
age=$(( $(date +%s) - $(stat -c%Y "$STATE_DIR/.last-check") ))
[ "$age" -le "$MAX_AGE" ] || fail "poller stalled: last check ${age}s ago (limit ${MAX_AGE}s)"

if [ -f "$STATE_DIR/.state" ] && grep -q conflict "$STATE_DIR/.state"; then
    fail "checkout diverged from origin - manual fix needed"
fi

status=$(jq -r '.status // "unknown"' "$STATE_DIR/status.json" 2>/dev/null || echo unknown)
fails=$(cat "$STATE_DIR/.fail-count" 2>/dev/null || echo 0)
if [ "${fails:-0}" -ge 5 ]; then
    fail "${fails} consecutive deploy failures (last status: $status)"
fi

echo "ok last_check=${age}s status=${status} failures=${fails}"
