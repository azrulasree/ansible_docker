#!/usr/bin/env bash
# Prepares /workspace/repo. Idempotent; runs once per `docker compose up`.
#
#   empty volume + GIT_REPO  -> adopt the remote as the source of truth
#   empty volume, no GIT_REPO-> seed from the image, git init so HEAD exists
#   existing checkout        -> keep it, make sure origin points where .env says
#   always                   -> add files the image ships but the repo lacks
#
# Order matters: adopt the remote BEFORE seeding, otherwise untracked seed files
# collide with tracked ones and the checkout refuses to switch branches.
set -uo pipefail

REPO_DIR="${REPO_DIR:-/workspace/repo}"
SEED_DIR=/opt/seed/project
BRANCH="${GIT_BRANCH:-main}"
GIT_REPO="${GIT_REPO:-}"
log() { printf '[init] %s\n' "$*"; }

mkdir -p "$REPO_DIR" "$REPO_DIR/.deploy" \
    || { log "cannot write $REPO_DIR (uid/GID mismatch? fix USER_UID/USER_GID in .env)"; exit 1; }

adopted=0
fresh=0
[ -d "$REPO_DIR/.git" ] || fresh=1

if [ "$fresh" = 1 ]; then
    git -C "$REPO_DIR" init -q -b "$BRANCH"
    log "initialised git on branch $BRANCH"
    if [ -n "$GIT_REPO" ]; then
        git -C "$REPO_DIR" remote add origin "$GIT_REPO"
        log "fetching $GIT_REPO"
        if git -C "$REPO_DIR" fetch --quiet --prune origin; then
            if git -C "$REPO_DIR" rev-parse --verify -q "origin/$BRANCH" >/dev/null; then
                # -f on purpose: the volume is empty of history, so the remote wins
                if git -C "$REPO_DIR" checkout -f -q -B "$BRANCH" "origin/$BRANCH"; then
                    log "checked out origin/$BRANCH as the source of truth"
                    adopted=1
                fi
            else
                log "WARNING: origin has no branch '$BRANCH' - seed it once from a working node, or fix GIT_BRANCH"
            fi
        else
            log "WARNING: cannot reach $GIT_REPO (auth/network?) - falling back to the image seed"
        fi
    else
        log "GIT_REPO is empty: running standalone, changes stay inside this volume"
    fi
elif [ -n "$GIT_REPO" ]; then
    current_url=$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null || echo "")
    if [ -z "$current_url" ]; then
        git -C "$REPO_DIR" remote add origin "$GIT_REPO"
        log "added remote origin"
    elif [ "$current_url" != "$GIT_REPO" ]; then
        git -C "$REPO_DIR" remote set-url origin "$GIT_REPO"
        log "updated remote origin"
    fi
fi

# Fill in anything missing. --ignore-existing = never clobber your work.
if [ -d "$SEED_DIR" ]; then
    rsync -a --ignore-existing "$SEED_DIR"/ "$REPO_DIR"/
    log "seeded missing files from the image"
fi

mkdir -p "$REPO_DIR/ansible/inventory"
touch "$REPO_DIR/ansible/inventory/known_hosts"

# Make sure HEAD exists so the poller always has something to compare against.
if ! git -C "$REPO_DIR" rev-parse --verify -q HEAD >/dev/null 2>&1; then
    git -C "$REPO_DIR" add -A
    if git -C "$REPO_DIR" commit -qm "seed ansible content into control node"; then
        log "committed seeded content"
    else
        log "WARNING: nothing to commit and no HEAD - the watcher will report it"
    fi
fi

# A fresh checkout that adopted the remote may still carry seed leftovers; keep
# them out of `make diff` by letting git tell us about them instead of hiding it.
log "content ready: dir=$REPO_DIR branch=$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo none) sha=$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo none) remote=$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null || echo none) adopted=$adopted"
