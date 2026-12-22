#!/usr/bin/env bash
# Snapshot / restore the content volume.
# Matters when GIT_REPO is unset: then the volume is the only copy of your work.
#
#   backup.sh save              -> /workspace/backups/content-<utc>.tar.gz
#   backup.sh list
#   backup.sh prune 10          -> keep the 10 newest snapshots
#   backup.sh extract <file>    -> unpack to /workspace/backups/restore-<ts> for diffing
#
# Nothing is ever extracted over the live checkout on purpose: restore by
# copying the files you want back into /workspace/repo, then `make push`.
set -uo pipefail

REPO_DIR="${REPO_DIR:-/workspace/repo}"
BACKUP_DIR="${BACKUP_DIR:-/workspace/backups}"
action="${1:-list}"

mkdir -p "$BACKUP_DIR"

case "$action" in
    save)
        out="$BACKUP_DIR/content-$(date -u +%Y%m%dT%H%M%SZ).tar.gz"
        tar --exclude=.deploy --exclude='./.git/objects' -czf "$out" -C "$REPO_DIR" .
        echo "wrote $out ($(du -h "$out" | cut -f1))"
        ;;
    list)
        ls -lh "$BACKUP_DIR"/content-*.tar.gz 2>/dev/null || echo "no snapshots yet"
        ;;
    prune)
        keep="${2:-10}"
        ls -1t "$BACKUP_DIR"/content-*.tar.gz 2>/dev/null | tail -n "+$(( keep + 1 ))" | while read -r f; do
            echo "removing $f"
            rm -f "$f"
        done
        ;;
    extract)
        src="${2:-}"
        [ -f "$src" ] || { echo "usage: backup.sh extract /workspace/backups/<file>.tar.gz"; exit 1; }
        dest="$BACKUP_DIR/restore-$(date -u +%Y%m%dT%H%M%SZ)"
        mkdir -p "$dest"
        tar -xzf "$src" -C "$dest"
        echo "extracted to $dest"
        echo "compare with:  diff -ru $REPO_DIR $dest"
        ;;
    *)
        echo "usage: backup.sh {save|list|prune N|extract <file>}"
        exit 1
        ;;
esac
