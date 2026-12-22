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

# ---------------------------------------------------------------- ownership
# A named volume mounted over /workspace/repo arrives root-owned. Docker copies
# the image's files into a fresh volume but leaves the mountpoint itself owned by
# root, and `install -d` in the image chowns the leaf (/workspace/repo/ansible),
# never the parent it had to create. So the very first `docker compose up` on a
# fresh host has nowhere to write. That is why this service runs as root: it fixes
# the volume once, and control and autodeploy stay unprivileged.
#
# Two shapes to get right, because the same code runs against two kinds of tree:
#   docker's own volume  -> nobody's yet, so claim it for the runner's uid
#   a bind-mounted checkout (dev mode) -> already somebody's, so never rewrite it;
#                                         do the work as that owner instead
OWNER_UID="${USER_UID:-1000}"
OWNER_GID="${USER_GID:-1000}"
take_ownership=0
if [ "$(id -u)" = 0 ]; then
    before=$(stat -c '%u' "$REPO_DIR" 2>/dev/null || echo 0)
    if [ -d "$REPO_DIR" ] && [ "$before" != 0 ]; then
        OWNER_GID=$(stat -c '%g' "$REPO_DIR")
        log "$REPO_DIR belongs to uid $before; working as that user rather than chowning it"
        if command -v setpriv >/dev/null 2>&1; then
            exec env HOME=/tmp setpriv --reuid "$before" --regid "$OWNER_GID" \
                --clear-groups "$0" "$@"
        fi
        # No setpriv (unusual base image): better to warn than to quietly take
        # over a checkout that is not ours.
        log "WARNING: setpriv is unavailable, so this run stays root and its files"
        log "         will be root-owned in that checkout. Match USER_UID to $(id -u "$before" 2>/dev/null || echo "$before")."
    fi
    install -d -o "$OWNER_UID" -g "$OWNER_GID" -m 0775 "$REPO_DIR" "$REPO_DIR/.deploy" \
        || { log "cannot create $REPO_DIR on this volume"; exit 1; }
    # git will not touch a repository owned by another uid without being told
    git config --global --add safe.directory "$REPO_DIR" >/dev/null 2>&1 || true
    take_ownership=1
else
    mkdir -p "$REPO_DIR" "$REPO_DIR/.deploy" || {
        log "cannot write $REPO_DIR (it belongs to $(stat -c '%u:%g' "$REPO_DIR" 2>/dev/null || echo 'unknown'))."
        log "Let the bootstrap service run as root, as it does by default, so it can"
        log "repair the volume; or set USER_UID/USER_GID in .env to match its owner."
        exit 1
    }
fi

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
    # identity on the command line: this service may run as root, whose HOME has
    # no git config, and a commit that fails here leaves the volume with no HEAD
    if git -C "$REPO_DIR" \
            -c "user.name=${GIT_AUTHOR_NAME:-ansible-control}" \
            -c "user.email=${GIT_AUTHOR_EMAIL:-ansible-control@localhost}" \
            commit -qm "seed ansible content into control node"; then
        log "committed seeded content"
    else
        log "WARNING: nothing to commit and no HEAD - the watcher will report it"
    fi
fi

# A fresh checkout that adopted the remote may still carry seed leftovers; keep
# them out of `make diff` by letting git tell us about them instead of hiding it.
# Hand the finished volume to the unprivileged user that control and autodeploy
# run as. Everything above may have written as root.
if [ "$take_ownership" = 1 ]; then
    chown -R "$OWNER_UID:$OWNER_GID" "$REPO_DIR" 2>/dev/null \
        || log "WARNING: could not hand $REPO_DIR to $OWNER_UID:$OWNER_GID"
fi

log "content ready: dir=$REPO_DIR branch=$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo none) sha=$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo none) remote=$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null || echo none) adopted=$adopted"
