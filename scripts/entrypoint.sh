#!/usr/bin/env bash
# Prepended to every command in every service. Keeps per-container state
# (git identity, ssh keys) correct without baking secrets into the image.
set -uo pipefail

REPO_DIR="${REPO_DIR:-/workspace/repo}"
log() { printf '[entrypoint] %s\n' "$*"; }

# ---------------------------------------------------------------- git
# The named volume is created by the image (uid 1000) but a bind-mounted repo
# may be owned by a different uid; git then refuses to operate on it.
git config --global --add safe.directory "$REPO_DIR" >/dev/null 2>&1 || true
git config --global user.name "${GIT_AUTHOR_NAME:-ansible-control}" >/dev/null 2>&1 || true
git config --global user.email "${GIT_AUTHOR_EMAIL:-ansible-control@localhost}" >/dev/null 2>&1 || true
git config --global init.defaultBranch "${GIT_BRANCH:-main}" >/dev/null 2>&1 || true
# Never let a pull silently create merge commits on the control node.
git config --global pull.ff only >/dev/null 2>&1 || true

# ---------------------------------------------------------------- ssh
# /secrets is mounted read-only, so keys are copied (not linked) to get the
# right owner and 0600 mode. Nothing is written back to the host mount.
if [ -d /secrets/ssh ]; then
    mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
    for f in /secrets/ssh/id_* /secrets/ssh/*.pub; do
        [ -f "$f" ] || continue
        case "$f" in
            *.pub) install -m 644 "$f" "$HOME/.ssh/" ;;
            *)     install -m 600 "$f" "$HOME/.ssh/" || log "cannot install key: $f" ;;
        esac
    done
    [ -f /secrets/ssh/config ] && install -m 600 /secrets/ssh/config "$HOME/.ssh/config"
    [ -f /secrets/ssh/known_hosts ] && cat /secrets/ssh/known_hosts >> "$HOME/.ssh/known_hosts"

    # known_hosts lives in the repo: it is not a secret, and this way it
    # survives container rebuilds and is shared between environments.
    if [ -f "$REPO_DIR/ansible/inventory/known_hosts" ]; then
        cat "$REPO_DIR/ansible/inventory/known_hosts" >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
        sort -u -o "$HOME/.ssh/known_hosts" "$HOME/.ssh/known_hosts" 2>/dev/null || true
        chmod 600 "$HOME/.ssh/known_hosts" 2>/dev/null || true
    fi

    if [ ! -f "$HOME/.ssh/config" ]; then
        cat > "$HOME/.ssh/config" <<'SSHEOF'
Host *
    StrictHostKeyChecking accept-new
    UserKnownHostsFile ~/.ssh/known_hosts
    ServerAliveInterval 30
    ServerAliveCountMax 4
SSHEOF
        chmod 600 "$HOME/.ssh/config"
    fi
fi

# ---------------------------------------------------------------- ansible home
# ansible and ansible-galaxy need a writable ~/.ansible/tmp and ~/.ansible/cp.
# The image creates them; re-assert here so a recreated home or an unusual uid
# cannot turn a deploy into "Unable to create local directories".
install -d -m 700 "$HOME/.ansible/tmp" "$HOME/.ansible/cp" 2>/dev/null \
    || log "could not create $HOME/.ansible directories (ansible may fail)"

# ---------------------------------------------------------------- vault
if [ -n "${VAULT_PASSWORD_FILE:-}" ] && [ ! -f "${VAULT_PASSWORD_FILE}" ]; then
    log "note: VAULT_PASSWORD_FILE=${VAULT_PASSWORD_FILE} not present (vault-encrypted vars will fail)"
fi

exec "$@"
