#!/usr/bin/env bash
# The "push and it deploys straightaway" loop.
#
# Every POLL_INTERVAL seconds:
#   git fetch -> is origin/<branch> ahead of us? -> ff-only pull -> deploy.sh
# A deploy failure backs off exponentially (2x, 4x ... capped at 5m) so a broken
# commit cannot turn the container into a log-spam machine, and the loop keeps
# running so the next good push still lands.
#
# Touch <repo>/.deploy/force (or `make deploy`) to run right now.
set -uo pipefail

REPO_DIR="${REPO_DIR:-/workspace/repo}"
STATE_DIR="$REPO_DIR/.deploy"
DEPLOY_SCRIPT="${DEPLOY_SCRIPT:-/scripts/deploy.sh}"
INTERVAL="${POLL_INTERVAL:-15}"
MARKER="$STATE_DIR/.last-check"
FORCE="$STATE_DIR/force"
FAIL_FILE="$STATE_DIR/.fail-count"
DIRTY_MARK="$STATE_DIR/.dirty-warned"

mkdir -p "$STATE_DIR"
log() { printf '[poll %s] %s\n' "$(date -Is)" "$*"; }
fail_count() { cat "$FAIL_FILE" 2>/dev/null || echo 0; }
has_remote() { git -C "$REPO_DIR" remote get-url origin >/dev/null 2>&1; }
branch() { git -C "$REPO_DIR" symbolic-ref --quiet --short HEAD || git -C "$REPO_DIR" rev-parse --short HEAD; }

trap 'log "stopping"; exit 0' INT TERM

run_deploy() {
    local reason=$1 prev=$2 next=$3 rc f
    DEPLOY_REASON="$reason" DEPLOY_PREV_SHA="$prev" DEPLOY_NEW_SHA="$next" "$DEPLOY_SCRIPT"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        f=$(( $(fail_count) + 1 ))
        echo "$f" > "$FAIL_FILE"
        log "deploy FAILED (rc=$rc, consecutive=$f) - still watching, next push can fix it"
    else
        echo 0 > "$FAIL_FILE"
    fi
    return "$rc"
}

wait_a_bit() {
    local f backoff
    f=$(fail_count)
    backoff=$INTERVAL
    if [ "$f" -gt 0 ]; then
        backoff=$(( INTERVAL * (2 ** f) ))
        [ "$backoff" -gt 300 ] && backoff=300
        log "backing off ${backoff}s after $f failed deploy(s)"
    fi
    sleep "$backoff" &
    wait $!
}

log "watching $REPO_DIR branch=$(branch) every ${INTERVAL}s auto_deploy=${AUTO_DEPLOY:-true} check_mode=${CHECK_MODE:-true}"
if ! has_remote; then
    log "WARNING: no git remote (set GIT_REPO in .env). Playbooks only run via 'make deploy' or the force file."
fi

while :; do
    date +%s > "$MARKER"

    if [ -f "$FORCE" ]; then
        rm -f "$FORCE"
        sha=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo unknown)
        log "force flag found"
        run_deploy force "$sha" "$sha"
    fi

    if git -C "$REPO_DIR" rev-parse --verify -q HEAD >/dev/null 2>&1; then
        B=$(branch)
        if has_remote; then
            if ! out=$(git -C "$REPO_DIR" fetch --quiet --prune origin 2>&1); then
                log "fetch failed: $(printf '%s' "$out" | head -n 1)"
            else
                local_sha=$(git -C "$REPO_DIR" rev-parse HEAD)
                remote_sha=$(git -C "$REPO_DIR" rev-parse --verify -q "origin/$B" || echo "")
                if [ -z "$remote_sha" ]; then
                    log "origin/$B not found - push the branch once, or fix GIT_BRANCH"
                elif [ "$remote_sha" != "$local_sha" ]; then
                    # report a pending change once; while a conflict sits unresolved
                    # the same message every tick would only be noise
                    if [ ! -f "$STATE_DIR/.state" ]; then
                        log "new commits on origin/$B:"
                        git -C "$REPO_DIR" log --oneline "${local_sha}..${remote_sha}" 2>/dev/null \
                            | head -n 10 | sed 's/^/[poll]     /'
                    fi
                    if out=$(git -C "$REPO_DIR" merge --ff-only --quiet "origin/$B" 2>&1); then
                        rm -f "$STATE_DIR/.state"
                        run_deploy auto "$local_sha" "$remote_sha"
                    else
                        if [ ! -f "$STATE_DIR/.state" ]; then
                            log "CONFLICT: cannot fast-forward (local commits or edited tracked files)."
                            log "  fix inside 'make shell': git -C $REPO_DIR status"
                        fi
                        printf 'conflict\n' > "$STATE_DIR/.state"
                        echo '{"status":"conflict","detail":"local checkout diverged from origin"}' > "$STATE_DIR/status.json"
                    fi
                elif [ -f "$STATE_DIR/.state" ]; then
                    # back in sync: the operator fixed the divergence
                    log "in sync with origin/$B again"
                    rm -f "$STATE_DIR/.state"
                fi
            fi
        fi

        # Uncommitted tracked edits mean the volume drifted from git: warn once.
        if [ -n "$(git -C "$REPO_DIR" status --porcelain --untracked-files=no)" ]; then
            if [ ! -f "$DIRTY_MARK" ]; then
                log "WARNING: tracked files differ from git. Run 'make push' to publish them, or revert."
                touch "$DIRTY_MARK"
            fi
        else
            rm -f "$DIRTY_MARK"
        fi
    else
        log "no commits in $REPO_DIR yet - run 'docker compose up -d --force-recreate bootstrap'"
    fi

    wait_a_bit
done
