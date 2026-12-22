#!/usr/bin/env bash
# The single definition of "deploy".
#   called by git-poll.sh  -> DEPLOY_REASON=auto   (+ PREV/NEW sha of the change)
#   called by make deploy  -> DEPLOY_REASON=manual
#
# Guarantees:
#   * one run at a time (flock), so a burst of pushes cannot stack playbooks
#   * optional lint gate: broken YAML never reaches the devices
#   * optional path filter: README-only commits do not re-run the playbook
#   * every run is recorded in .deploy/status.json and .deploy/history.jsonl
set -uo pipefail

REPO_DIR="${REPO_DIR:-/workspace/repo}"
CONTENT_DIR="${CONTENT_DIR:-$REPO_DIR/ansible}"
STATE_DIR="$REPO_DIR/.deploy"
LOG="$STATE_DIR/deploy.log"
STATUS="$STATE_DIR/status.json"
HISTORY="$STATE_DIR/history.jsonl"

REASON="${DEPLOY_REASON:-manual}"
NEW_SHA="${DEPLOY_NEW_SHA:-$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo unknown)}"
PREV_SHA="${DEPLOY_PREV_SHA:-}"
START_EPOCH=$(date +%s)
START_ISO=$(date -Is)

AUTO_DEPLOY="${AUTO_DEPLOY:-true}"
CHECK_MODE="${CHECK_MODE:-true}"
LINT_BEFORE_DEPLOY="${LINT_BEFORE_DEPLOY:-true}"
DEPLOY_PLAYBOOK="${DEPLOY_PLAYBOOK:-site.yml}"
INVENTORY="${INVENTORY:-inventory/lab.yml}"
DEPLOY_LIMIT="${DEPLOY_LIMIT:-all}"
DEPLOY_TAGS="${DEPLOY_TAGS:-}"
DEPLOY_SKIP_TAGS="${DEPLOY_SKIP_TAGS:-}"
DEPLOY_EXTRAS="${DEPLOY_EXTRAS:-}"
FORKS="${FORKS:-20}"
DEPLOY_PATHS="${DEPLOY_PATHS:-}"
VAULT_PASSWORD_FILE="${VAULT_PASSWORD_FILE:-}"

mkdir -p "$STATE_DIR"
log() { printf '[deploy %s] %s\n' "$(date -Is)" "$*"; }

# keep the log from growing without bound
if [ -f "$LOG" ] && [ "$(stat -c%s "$LOG" 2>/dev/null || echo 0)" -gt 5242880 ]; then
    mv "$LOG" "$LOG.1"
fi

write_status() {
    local status=$1 exit_code=$2 detail=${3:-} end duration
    end=$(date +%s)
    duration=$(( end - START_EPOCH ))
    case "$exit_code" in (*[!0-9]*|'') exit_code=0 ;; esac
    jq -n \
        --arg status "$status" \
        --arg reason "$REASON" \
        --arg sha "$NEW_SHA" \
        --arg previous "$PREV_SHA" \
        --arg started "$START_ISO" \
        --arg finished "$(date -Is)" \
        --arg playbook "$DEPLOY_PLAYBOOK" \
        --arg inventory "$INVENTORY" \
        --arg limit "$DEPLOY_LIMIT" \
        --arg check "$CHECK_MODE" \
        --arg host "$(hostname)" \
        --arg detail "$detail" \
        --argjson exit "$exit_code" \
        --argjson duration "$duration" \
        '{status:$status, exit:$exit, reason:$reason, sha:$sha, previous:$previous,
          started:$started, finished:$finished, duration_seconds:$duration,
          playbook:$playbook, inventory:$inventory, limit:$limit,
          check_mode:($check=="true"), host:$host, detail:$detail}' \
        | tee "$STATUS"
    printf '%s\n' "$(jq -c . "$STATUS")" >> "$HISTORY"
    # history cap
    if [ "$(wc -l < "$HISTORY")" -gt 1000 ]; then
        tail -n 500 "$HISTORY" > "$HISTORY.tmp" && mv "$HISTORY.tmp" "$HISTORY"
    fi
}

exec 9>"$STATE_DIR/.lock"
if ! flock -n 9; then
    log "another deploy is already running - skipping this trigger"
    exit 0
fi

log "=== reason=$REASON sha=${NEW_SHA:0:8} playbook=$DEPLOY_PLAYBOOK inventory=$INVENTORY limit=$DEPLOY_LIMIT check_mode=$CHECK_MODE"

if [ "$REASON" != manual ] && [ "$AUTO_DEPLOY" != true ]; then
    log "AUTO_DEPLOY=false -> change pulled but playbook not run. Flip it in .env or use 'make deploy'."
    write_status disabled 0 "auto deploy disabled"
    exit 0
fi

cd "$REPO_DIR" || { write_status error 1 "cannot cd $REPO_DIR"; exit 1; }

# ---------------------------------------------------------------- path filter
if [ "$REASON" = auto ] && [ -n "$DEPLOY_PATHS" ] && [ -n "$PREV_SHA" ] && [ "$PREV_SHA" != "$NEW_SHA" ]; then
    changed=$(git diff --name-only "$PREV_SHA" "$NEW_SHA" 2>/dev/null || echo "")
    if [ -n "$changed" ] && ! printf '%s\n' "$changed" | grep -Eq "$DEPLOY_PATHS"; then
        log "changed files do not match DEPLOY_PATHS ($DEPLOY_PATHS) - nothing to do"
        printf '%s\n' "$changed" | sed 's/^/[deploy]   /'
        write_status skipped 0 "no relevant paths changed"
        exit 0
    fi
fi

cd "$CONTENT_DIR" || { write_status error 1 "cannot cd $CONTENT_DIR"; exit 1; }

# ---------------------------------------------------------------- lint gate
if [ "$LINT_BEFORE_DEPLOY" = true ]; then
    log "linting (ansible-lint)"
    # cwd is the content dir: that is what makes ansible pick up ansible.cfg, and
    # therefore roles_path = roles, so roles referenced by name resolve. Linting an
    # absolute path from elsewhere loses both and reports "role not found".
    lint_cmd=(ansible-lint --offline --quiet .)
    if [ -f ../.ansible-lint ]; then
        lint_cmd+=(--config-file ../.ansible-lint)
    fi
    "${lint_cmd[@]}" 2>&1 | sed 's/^/[lint]    /' | tee -a "$LOG"
    if [ "${PIPESTATUS[0]}" -ne 0 ]; then
        log "LINT FAILED - playbook not run. Fix with: make lint"
        write_status lint_failed 1 "ansible-lint returned non-zero"
        exit 1
    fi
fi

# ---------------------------------------------------------------- run
cmd=(ansible-playbook -i "$INVENTORY" "$DEPLOY_PLAYBOOK" --limit "$DEPLOY_LIMIT" --forks "$FORKS")
if [ "$CHECK_MODE" = true ]; then cmd+=(--check --diff); fi
if [ -n "$DEPLOY_TAGS" ]; then cmd+=(--tags "$DEPLOY_TAGS"); fi
if [ -n "$DEPLOY_SKIP_TAGS" ]; then cmd+=(--skip-tags "$DEPLOY_SKIP_TAGS"); fi
if [ -n "$VAULT_PASSWORD_FILE" ] && [ -f "$VAULT_PASSWORD_FILE" ]; then
    cmd+=(--vault-password-file "$VAULT_PASSWORD_FILE")
fi
if [ -n "$DEPLOY_EXTRAS" ]; then cmd+=(-e "$DEPLOY_EXTRAS"); fi

log "running: ${cmd[*]}"
"${cmd[@]}" 2>&1 | sed 's/^/[play]    /' | tee -a "$LOG"
rc=${PIPESTATUS[0]}

if [ "$rc" -eq 0 ]; then
    log "OK (rc=0, $(( $(date +%s) - START_EPOCH ))s)"
    write_status success 0 ""
else
    log "FAILED (rc=$rc). Last deploy state kept in $STATUS; rerun by hand: make run"
    write_status failed "$rc" "ansible-playbook returned $rc"
fi
exit "$rc"
