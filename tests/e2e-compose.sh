#!/usr/bin/env bash
# End-to-end proof, in real containers, of the promise on the front page:
#
#   someone pushes -> the control node pulls, lints and deploys it, by itself
#
# The sandbox test (tests/watcher-sandbox.sh) proves the loop's *decisions* with
# ansible-playbook shimmed. This one proves the loop with the real thing: a real
# image, a real git remote, a real ansible-playbook, a real lint gate.
#
# It needs docker and compose and nothing else - no devices, no inventory hosts,
# no credentials. The deployed payload is one playbook that writes a file into
# ./backups, which is bind-mounted, so the test reads the result from outside the
# container: push on one side, observable effect on the other.
#
# CHECK_MODE is deliberately false here. In --check the copy task would not write
# anything, and the whole point is to see the payload land. The payload writes one
# marker file inside this checkout; nothing else can be reached.
#
# It is safe to run on a laptop and rude to run on a control node: it brings the
# stack down and deletes the content volume, so it refuses to start when one
# already exists (E2E_FORCE=1 to insist), and it restores your .env and
# docker-compose.override.yml afterwards instead of deleting them.
#
#   bash tests/e2e-compose.sh
set -uo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
ROOT=$PWD
T=$(mktemp -d)
MARKER="$ROOT/backups/e2e-marker"
PASS=0
FAIL=0

ok()   { printf '  ok   %s\n' "$*"; PASS=$((PASS + 1)); }
bad()  { printf '  FAIL %s\n' "$*"; FAIL=$((FAIL + 1)); }
note() { printf '\n== %s\n' "$*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

status_field() {
    docker compose exec -T control cat /workspace/repo/.deploy/status.json 2>/dev/null \
        | python3 -c "import json,sys; print(json.load(sys.stdin).get('$1',''))" 2>/dev/null
}

show_state() {
    echo "    ---- what the containers say ----"
    docker compose ps 2>&1 | sed 's/^/    /'
    echo "    status.json: $(status_field status) sha=$(status_field sha) exit=$(status_field exit)"
    docker compose logs --tail=25 autodeploy 2>&1 | sed 's/^/    /'
}

cleanup() {
    cd "$ROOT" || exit
    docker compose down -v >/dev/null 2>&1
    rm -f docker-compose.override.yml .env "$MARKER"
    # Whatever the operator had before is put back exactly as it was: this test
    # must never cost someone their real config.
    for f in .env docker-compose.override.yml; do
        [ -f "$f.e2e-backup" ] && mv -f "$f.e2e-backup" "$f"
    done
    rm -rf "$T"
}
trap cleanup EXIT

stash() { # move an existing local config aside, to be restored by cleanup
    [ -f "$ROOT/$1" ] && mv "$ROOT/$1" "$ROOT/$1.e2e-backup"
}

wait_for() { # seconds, description, command
    local left=$1 what=$2 i=0
    while [ "$i" -lt "$left" ]; do
        eval "$3" && return 0
        sleep 2
        i=$((i + 2))
    done
    bad "timed out after ${left}s: $what"
    return 1
}

# ---------------------------------------------------------------- prerequisites
note "prerequisites"
docker info >/dev/null 2>&1 || { echo "docker daemon not reachable; this test needs one" >&2; exit 2; }
docker compose version >/dev/null 2>&1 || { echo "docker compose v2 required" >&2; exit 2; }
git -C "$ROOT" rev-parse HEAD >/dev/null 2>&1 || { echo "run this from a git checkout" >&2; exit 2; }
ok "docker, compose and a git checkout"

if ! docker image inspect local/ansible-control:1 >/dev/null 2>&1; then
    note "building the image (one-off)"
    docker compose build >/dev/null || { echo "image build failed" >&2; exit 2; }
fi
ok "image present"

# This test brings the stack down and deletes the content volume when it finishes,
# so it refuses to start on a host that is already running one. Nothing you have
# deployed should be recoverable only by re-running a test.
note "checking nothing of yours is in the way"
if [ "${E2E_FORCE:-0}" != 1 ]; then
    if docker ps -a --format '{{.Names}}' | grep -qx -e ansible-control -e ansible-autodeploy -e ansible-bootstrap \
       || docker volume ls -q | grep -qx ansible-in-docker_ansible_content; then
        echo ""
        echo "An ansible-in-docker stack or content volume already exists here."
        echo "This test tears that down and deletes the volume, so it will not do it to a"
        echo "control node you are using. Re-run with E2E_FORCE=1 if that is what you want."
        rm -rf "$T"
        trap - EXIT
        exit 2
    fi
    ok "no existing stack or content volume"
fi

# ---------------------------------------------------------------- a git remote
# Only tracked files are copied, so .env, secrets/, backups/ and .deploy/ stay
# out of the fake origin exactly as they would in a real clone.
note "creating a throwaway origin at $T/origin"
rm -f "$MARKER"
git init -q --bare -b main "$T/origin"
git init -q "$T/work"
git -C "$T/work" remote add origin "$T/origin"
git -C "$ROOT" ls-files -z | tar --null -T - -cf - | tar -xf - -C "$T/work"

cat > "$T/work/ansible/playbooks/e2e-probe.yml" <<'YAML'
---
# Written by tests/e2e-compose.sh into a throwaway repo; it is the payload the
# auto-deploy loop is told to run. Its only effect is a marker file in the
# bind-mounted /workspace/backups, which the test reads from the outside.
- name: E2E probe
  hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - name: Record the commit that was deployed
      ansible.builtin.copy:
        dest: /workspace/backups/e2e-marker
        content: "{{ lookup('pipe', 'git -C /workspace/repo rev-parse HEAD') }}\n"
        mode: "0644"
YAML

commit_and_push() { # message
    git -C "$T/work" add -A
    git -C "$T/work" -c user.email=e2e@example.invalid -c user.name=e2e commit -qm "$1"
    git -C "$T/work" push -q origin HEAD:refs/heads/main
}
commit_and_push "e2e: initial content"
SHA1=$(git -C "$T/work" rev-parse HEAD)
ok "origin seeded at ${SHA1:0:8}"

# ---------------------------------------------------------------- config
# CHECK_MODE=false: see the header. USER_UID/GID match the host so the bind
# mounts and the git objects stay readable to the container user.
stash .env
stash docker-compose.override.yml
# GIT_REPO is the path the *containers* see: the origin is bind-mounted from
# $T/origin to /e2e/origin. Handing them the host path here would leave
# init-content.sh unable to reach it, and it would fall back to the image seed
# with a warning - a green-looking stack that was never attached to this test.
cat > "$ROOT/.env" <<EOF
GIT_REPO=/e2e/origin
GIT_BRANCH=main
POLL_INTERVAL=5
AUTO_DEPLOY=true
CHECK_MODE=false
LINT_BEFORE_DEPLOY=true
DEPLOY_PLAYBOOK=playbooks/e2e-probe.yml
INVENTORY=inventory/localhost.yml
DEPLOY_LIMIT=localhost
DEPLOY_TAGS=
DEPLOY_SKIP_TAGS=
DEPLOY_EXTRAS=
FORKS=5
DEPLOY_PATHS=^(ansible/|scripts/|site\.yml)
VAULT_PASSWORD_FILE=/secrets/vault/.vault_pass
TZ=Etc/UTC
USER_UID=$(id -u)
USER_GID=$(id -g)
GIT_AUTHOR_NAME=e2e
GIT_AUTHOR_EMAIL=e2e@example.invalid
EOF

# The origin lives on the host filesystem, so the containers need it mounted.
# Everything nests under `services:`: compose rejects a file whose top level is a
# list of service names, and this file is generated rather than reviewed by eye.
{
    printf 'services:\n'
    for svc in bootstrap control autodeploy; do
        printf '  %s:\n    volumes:\n      - %s/origin:/e2e/origin:ro\n' "$svc" "$T"
    done
} > "$ROOT/docker-compose.override.yml"
if ! docker compose config -q 2>"$T/config.err"; then
    echo "the generated docker-compose.override.yml is not valid:" >&2
    cat "$ROOT/docker-compose.override.yml" >&2
    sed 's/^/    /' "$T/config.err" >&2
    exit 2
fi
ok "compose accepts the generated .env and override"

# ---------------------------------------------------------------- bring it up
note "starting the control node (bootstrap.sh's path, from a clean volume)"
docker compose down -v >/dev/null 2>&1
if ! up_out=$(docker compose up -d 2>&1); then
    echo "$up_out"
    echo "---- bootstrap container log (it prepares the content volume) ----"
    docker compose logs --tail=40 bootstrap 2>&1 | sed 's/^/    /'
    echo "'docker compose up -d' failed" >&2
    exit 2
fi

running() { [ "$(docker inspect --format '{{.State.Status}}' "$1" 2>/dev/null)" = running ]; }
if wait_for 90 "the control container to run" 'running ansible-control'; then
    ok "control container running"
fi
if wait_for 90 "the autodeploy container to run" 'running ansible-autodeploy'; then
    ok "autodeploy container running"
fi
if wait_for 90 "the checkout to exist and carry this origin" \
    'docker compose exec -T control test -f /workspace/repo/ansible/site.yml'; then
    ok "the content volume was populated"
fi
check "the volume cloned this origin, not the image's seed" \
    'docker compose exec -T control git -C /workspace/repo rev-parse HEAD | grep -q "^'"$SHA1"'"'

note "waiting for the loop to deploy ${SHA1:0:8} on its own"
if wait_for 240 "the first deploy to reach $MARKER" '[ -f "$MARKER" ]'; then
    check "the deployed commit is the pushed one" \
        '[ "$(cat "$MARKER")" = "'"$SHA1"'" ]'
    check "status.json says success" \
        '[ "$(status_field status)" = success ]'
    check "status.json records the sha" \
        '[ "$(status_field sha)" = "'"$SHA1"'" ]'
    check "the lint gate actually ran" \
        'docker compose logs autodeploy 2>&1 | grep -q "linting"'
    check "ansible-lint passed in the container" \
        '! docker compose logs autodeploy 2>&1 | grep -q "LINT FAILED"'
else
    show_state
fi

health() { docker inspect --format '{{.State.Health.Status}}' ansible-autodeploy 2>/dev/null; }
if wait_for 120 "autodeploy to report healthy" '[ "$(health)" = healthy ]'; then
    ok "the poller reports itself healthy"
fi

# ---------------------------------------------------------------- a real change
note "pushing a content change"
printf '\n# e2e second revision\n' >> "$T/work/ansible/site.yml"
commit_and_push "e2e: second revision"
SHA2=$(git -C "$T/work" rev-parse HEAD)
if wait_for 240 "the redeploy to pick up ${SHA2:0:8}" \
    '[ "$(cat "$MARKER" 2>/dev/null)" = "'"$SHA2"'" ]'; then
    ok "the change deployed without anyone touching the server"
    check "the deploy was recorded as automatic" \
        '[ "$(status_field reason)" = auto ]'
else
    show_state
fi

# ---------------------------------------------------------------- path filter
note "pushing a docs-only change (must pull, must not deploy)"
printf '\n<!-- e2e docs only -->\n' >> "$T/work/README.md"
commit_and_push "e2e: docs only"
SHA3=$(git -C "$T/work" rev-parse HEAD)
if wait_for 60 "the poller to pull ${SHA3:0:8}" \
    'docker compose exec -T control git -C /workspace/repo rev-parse HEAD | grep -q "^'"$SHA3"'"'; then
    ok "the docs commit was pulled"
    sleep 20
    check "but it did not trigger a deploy (DEPLOY_PATHS)" \
        '[ "$(cat "$MARKER")" = "'"$SHA2"'" ]'
else
    show_state
fi

# ---------------------------------------------------------------- lint gate
note "pushing a playbook that fails lint (the gate must stop it)"
cat >> "$T/work/ansible/playbooks/e2e-probe.yml" <<'YAML'
# deliberately violates ansible-lint's name[missing] rule
- name: e2e unlabelled play
  hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - ansible.builtin.command: whoami
YAML
commit_and_push "e2e: unlintable"
if wait_for 240 "the lint gate to reject the change" \
    '[ "$(status_field status)" = lint_failed ]'; then
    ok "deploy refused: status is lint_failed"
    check "the previous good state is still what ran" \
        '[ "$(cat "$MARKER")" = "'"$SHA2"'" ]'
    check "the failure is explained in the log" \
        'docker compose logs autodeploy 2>&1 | grep -q "LINT FAILED"'
else
    show_state
fi

# ---------------------------------------------------------------- verdict
printf '\n=========================================\n'
if [ "$FAIL" -eq 0 ]; then
    printf 'E2E-PASS  (%d checks)\n' "$PASS"
else
    printf 'E2E-FAIL  %d of %d checks failed\n' "$FAIL" "$((PASS + FAIL))"
fi
[ "$FAIL" -eq 0 ]
