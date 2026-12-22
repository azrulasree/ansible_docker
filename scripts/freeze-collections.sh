#!/usr/bin/env bash
# Turn ansible/requirements.yml into an exact, reproducible manifest by filling in
# the versions actually installed in the image.
#
#   make freeze            # print it, review, paste if you like it
#   make freeze WRITE=1    # overwrite ansible/requirements.yml (commit the diff)
#
# After writing, `make build` produces an image identical to the one you tested.
set -uo pipefail

CONTENT_DIR="${CONTENT_DIR:-/workspace/repo/ansible}"
MANIFEST="$CONTENT_DIR/requirements.yml"
write="${WRITE:-0}"
cd "$CONTENT_DIR" || exit 1
[ -f "$MANIFEST" ] || { echo "no $MANIFEST"; exit 1; }

names=$(yq -r '.collections[]? | select(.name) | .name' "$MANIFEST")
if [ -z "$names" ]; then
    echo "requirements.yml has no collections with a 'name:' key - nothing to freeze"
    exit 1
fi

out="# frozen by scripts/freeze-collections.sh on $(date -Is)
# rebuilds are exact; bump deliberately, not accidentally.
collections:"
for n in $names; do
    v=$(ansible-galaxy collection list "$n" --format json 2>/dev/null \
        | jq -r --arg n "$n" 'to_entries[0].value[$n] // empty')
    if [ -n "$v" ]; then
        out="$out
  - name: $n
    version: $v"
        printf '  %-32s %s\n' "$n" "$v" >&2
    else
        out="$out
  - name: $n   # not installed in this image - check the name"
        printf '  %-32s MISSING\n' "$n" >&2
    fi
done

tmp=$(mktemp)
printf '%s\n' "$out" > "$tmp"
cat "$tmp"

if [ "$write" = 1 ]; then
    cp "$tmp" "$MANIFEST"
    echo "# wrote $MANIFEST - commit it and 'make build'" >&2
else
    echo "# print only; rerun with WRITE=1 to apply" >&2
fi
rm -f "$tmp"
