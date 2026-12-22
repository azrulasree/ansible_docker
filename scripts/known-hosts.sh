#!/usr/bin/env bash
# Rebuild ansible/inventory/known_hosts from the inventory. Run this when you add
# new switches/servers so the first deploy is not interrupted by host-key prompts
# and so the fingerprints are reviewed once, in a diff, instead of per-run.
#
#   make known-hosts                 # uses INVENTORY from .env
#   make known-hosts INV=inventory/prod.yml PORT=22022
set -uo pipefail

CONTENT_DIR="${CONTENT_DIR:-/workspace/repo/ansible}"
INVENTORY="${INVENTORY:-inventory/lab.yml}"
PORT="${PORT:-22}"
OUT="$CONTENT_DIR/inventory/known_hosts"
TIMEOUT=5

cd "$CONTENT_DIR" || exit 1
mkdir -p "$(dirname "$OUT")"; touch "$OUT"

hosts=$(ansible-inventory -i "$INVENTORY" --list 2>/dev/null | jq -r '
    .. | objects | select(has("ansible_host")) | .ansible_host // empty' | sort -u)

if [ -z "$hosts" ]; then
    echo "No ansible_host values found in $INVENTORY - nothing to scan."
    exit 0
fi

echo "Scanning (port $PORT):"
printf '  %s\n' $hosts

tmp=$(mktemp)
for h in $hosts; do
    keys=$(ssh-keyscan -T "$TIMEOUT" -p "$PORT" "$h" 2>/dev/null)
    if [ -n "$keys" ]; then
        printf '%s\n' "$keys" >> "$tmp"
        echo "  ok   $h"
    else
        echo "  MISS $h (unreachable, or ssh on a different port)"
    fi
done

if [ -s "$tmp" ]; then
    cat "$OUT" "$tmp" | grep -v '^#' | sort -u > "$OUT.new"
    mv "$OUT.new" "$OUT"
    rm -f "$tmp"
    echo "Wrote $OUT ($(wc -l < "$OUT") lines). Review and commit it."
else
    rm -f "$tmp"
    echo "Nothing reachable - $OUT unchanged."
fi
