#!/usr/bin/env bash
# Runs on any Linux box (or git-bash) - no docker, no ansible, no network.
#
# It proves the control loop that makes this project work:
#   init-content.sh  adopts a git remote into an empty checkout
#   git-poll.sh      pull -> path filter -> deploy -> status, and keeps running
#                    through failures, unreachable remotes and diverged trees
#   deploy.sh        the gates: lint, path filter, AUTO_DEPLOY, CHECK_MODE, tags
#   health.sh        healthy / stale / failing / conflicted
#   backup.sh        snapshots
#
# ansible-playbook and ansible-lint are always shimmed (this must never touch a
# real device). jq and flock are shimmed only when the host lacks them, so on a
# Linux server the real flock lock semantics are exercised too.
#
#   make test            or    bash tests/watcher-sandbox.sh
set -uo pipefail

PROJ="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
T="${TMPDIR:-/tmp}/ansible-in-docker-test.$$"
export T PROJ
rm -rf "$T"; mkdir -p "$T/bin" "$T/home" "$T/origin.git"
export HOME="$T/home"
export GIT_CONFIG_GLOBAL="$T/home/gitconfig"
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=t@e GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=t@e
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=input

say() { printf '\n=== %s\n' "$*"; }
fail=0
check() { if bash -c "$2" >/dev/null 2>&1; then printf 'PASS  %s\n' "$1"; else printf 'FAIL  %s   [%s]\n' "$1" "$2"; fail=1; fi; }
runs()    { [ -f "$T/playbook.calls" ] && wc -l < "$T/playbook.calls" || echo 0; }
lints()   { [ -f "$T/lint.calls" ] && wc -l < "$T/lint.calls" || echo 0; }
status()  { jq -r .status "$REPO_DIR/.deploy/status.json" 2>/dev/null; }
wait_for_head() { for _ in $(seq 60); do
                    [ "$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)" = "$(git -C "$T/seed" rev-parse HEAD)" ] && return 0
                    sleep 1; done; return 1; }
wait_for_status() { for _ in $(seq 60); do [ "$(status)" = "$1" ] && return 0; sleep 1; done; return 1; }
wait_for_runs() { for _ in $(seq 60); do [ "$(runs)" -gt "$1" ] && return 0; sleep 1; done; return 1; }
clear_status() { rm -f "$REPO_DIR/.deploy/status.json"; }
export -f runs lints status wait_for_head wait_for_status wait_for_runs

# ---------------------------------------------------------------- shims
cat > "$T/bin/ansible-playbook" <<EOF
#!/bin/sh
echo "ansible-playbook \$*"
echo "\$*" >> "$T/playbook.calls"
exit \${FAKE_RC:-0}
EOF
cat > "$T/bin/ansible-lint" <<EOF
#!/bin/sh
echo "ansible-lint \$*" >> "$T/lint.calls"
exit \${FAKE_LINT_RC:-0}
EOF
shims=""
if ! command -v flock >/dev/null 2>&1; then
    printf '#!/bin/sh\nexit 0\n' > "$T/bin/flock"
    shims="flock"
fi
if ! command -v jq >/dev/null 2>&1; then
    printf '%s\n' \
'#!/usr/bin/perl' \
'use strict; use warnings; use JSON::PP;' \
'my (@a,%v,$n,@rest); @a=@ARGV;' \
'for (my $i=0;$i<@a;$i++){ my $x=$a[$i];' \
'  if($x eq "--arg" or $x eq "--argjson"){ $v{$a[$i+1]}=$a[$i+2]; $i+=2; next }' \
'  if($x eq "-n"){ $n=1; next }' \
'  next if substr($x,0,1) eq "-"; push @rest,$x; }' \
'if($n){ my %o; for my $k (keys %v){ my $v=$v{$k}; $o{$k} = ($v =~ /^[0-9-]+$/) ? 0+$v : $v }' \
'        print encode_json(\%o),"\n"; exit 0 }' \
'my $filter = @rest ? $rest[0] : "";' \
'my ($file) = grep { -f $_ } @rest;' \
'if($file){' \
'  open my $fh,"<",$file or exit 1; local $/; my $c=<$fh>; close $fh;' \
'  if(substr($filter,0,1) eq "."){' \
'    my $key = substr($filter,1);' \
'    if($key =~ /^[A-Za-z0-9_]+$/){' \
'      my $d = eval { decode_json($c) };' \
'      my $o = (defined $d && defined $d->{$key}) ? $d->{$key} : "null"; print $o, "\n"; exit 0' \
'    }' \
'  }' \
'  print $c; exit 0' \
'}' \
'print "null\n";' > "$T/bin/jq"
    shims="$shims jq"
fi
chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH"
say "shims:${shims:-none (real jq and flock in use)}"
printf '{"status":"probe"}' > "$T/probe.json"
check "jq can read .status" '[ "$(jq -r .status "$T/probe.json")" = "probe" ]'

# ---------------------------------------------------------------- origin
say "origin repo, seeded with this project's ansible content"
git init -q --bare "$T/origin.git"
git clone -q "$T/origin.git" "$T/seed" 2>/dev/null
cp -r "$PROJ/ansible" "$T/seed/"
cp "$PROJ/.ansible-lint" "$PROJ/.gitignore" "$T/seed/"
printf '# project\n' > "$T/seed/README.md"
( cd "$T/seed" && git add -A >/dev/null && git commit -qm "initial content" && git branch -M main && git push -q origin main )
sha1=$(git -C "$T/seed" rev-parse HEAD)

export REPO_DIR="$T/repo" CONTENT_DIR="$T/repo/ansible" GIT_REPO="$T/origin.git" GIT_BRANCH=main
export POLL_INTERVAL=1 AUTO_DEPLOY=true CHECK_MODE=true LINT_BEFORE_DEPLOY=true
export DEPLOY_PLAYBOOK=site.yml INVENTORY=inventory/lab.yml DEPLOY_LIMIT=all FORKS=4
export DEPLOY_PATHS='^(ansible/|scripts/)' VAULT_PASSWORD_FILE="$T/novault"
export BACKUP_DIR="$T/backups" DEPLOY_SCRIPT="$PROJ/scripts/deploy.sh"

push() { ( cd "$T/seed" && printf '\n<!-- %s -->\n' "$1" >> "$2" && git add -A >/dev/null \
           && git commit -qm "$1" && git push -q origin main ); }

# =============================================================== part A
say "init-content.sh adopts the remote (seed-vs-remote collision case)"
"$PROJ/scripts/init-content.sh"
check "checkout created"       '[ -d "$REPO_DIR/.git" ]'
check "content present"        '[ -f "$REPO_DIR/ansible/site.yml" ]'
check "HEAD is the remote sha" '[ "$(git -C "$REPO_DIR" rev-parse HEAD)" = "'"$sha1"'" ]'
check "remote url set"         'git -C "$REPO_DIR" remote get-url origin | grep -q origin.git'
check "tree is clean"          '[ -z "$(git -C "$REPO_DIR" status --porcelain)" ]'
check "known_hosts adopted"    'grep -q "Regenerate with" "$REPO_DIR/ansible/inventory/known_hosts"'

say "watcher: push to ansible/ deploys"
: > "$T/playbook.calls"; : > "$T/lint.calls"; clear_status
DEPLOY_SCRIPT="$PROJ/scripts/deploy.sh" "$PROJ/scripts/git-poll.sh" > "$T/poll.log" 2>&1 &
poller=$!
sleep 4
before=$(runs)
push "add ntp to site" ansible/site.yml
check "pulled to new sha"              'wait_for_head'
check "deploy ran"                     'wait_for_runs '"$before"
check "status success"                 'wait_for_status success'
check "ran in check mode"              'grep -q -- "--check" "$T/playbook.calls"'
check "correct playbook and inventory" 'grep -q -- "-i inventory/lab.yml site.yml --limit all --forks 4" "$T/playbook.calls"'
check "lint gate ran first"            '[ "$(lints)" -ge 1 ]'
check "history appended"               '[ "$(wc -l < "$REPO_DIR/.deploy/history.jsonl")" -ge 1 ]'
check "tree clean after deploy"        '[ -z "$(git -C "$REPO_DIR" status --porcelain)" ]'

say "watcher: README-only push is pulled but not deployed"
before=$(runs); clear_status
push "docs only" README.md
check "status skipped"        'wait_for_status skipped'
check "README commit pulled"  '[ "$(git -C "$REPO_DIR" log -1 --format=%s)" = "docs only" ]'
check "no extra deploy"       '[ "$(runs)" = '"$before"' ]'

say "watcher: force file deploys without a push"
before=$(runs); clear_status
touch "$REPO_DIR/.deploy/force"
check "force triggered"       'wait_for_runs '"$before"
check "force file consumed"   '[ ! -f "$REPO_DIR/.deploy/force" ]'
check "reason recorded"       'wait_for_status success && grep -q force "$REPO_DIR/.deploy/status.json"'

say "watcher: a diverged checkout is reported, not silently merged"
( cd "$REPO_DIR" && printf 'local\n' > local-only.txt && git add local-only.txt && git commit -qm "unwanted local commit" )
clear_status
push "remote advance" ansible/site.yml
check "conflict recorded"     'wait_for_status conflict'
check "health reports it"     '! POLL_INTERVAL=300 "$PROJ/scripts/health.sh"'
check "watcher alive"         'kill -0 '"$poller"
( cd "$REPO_DIR" && git reset -q --hard origin/main && rm -f local-only.txt )
check "recovers after reset"  'wait_for_head'
check "in-sync logged"        'for _ in $(seq 20); do grep -q "in sync with origin" "$T/poll.log" && exit 0; sleep 1; done; exit 1'
check "conflict flag cleared" '[ ! -f "$REPO_DIR/.deploy/.state" ]'
check "health recovers"       'POLL_INTERVAL=300 "$PROJ/scripts/health.sh"'

say "watcher: unreachable origin is logged, loop survives"
git -C "$REPO_DIR" remote set-url origin "$T/gone.git"
for _ in $(seq 20); do grep -q "fetch failed" "$T/poll.log" && break; sleep 1; done
check "fetch failure logged"  'grep -q "fetch failed" "$T/poll.log"'
check "watcher alive"         'kill -0 '"$poller"
git -C "$REPO_DIR" remote set-url origin "$T/origin.git"

# =============================================================== part B
say "stopping the watcher (part B calls deploy.sh directly)"
kill -TERM $poller 2>/dev/null; wait $poller 2>/dev/null
check "clean shutdown" 'grep -q stopping "$T/poll.log"'

auto_run() { # one simulated watcher-triggered deploy
  DEPLOY_REASON=auto DEPLOY_PREV_SHA="${1:-$sha1}" DEPLOY_NEW_SHA="$(git -C "$REPO_DIR" rev-parse HEAD)" \
      "$PROJ/scripts/deploy.sh" > "$T/deploy.out" 2>&1; }

say "deploy.sh: playbook failure is recorded and reported"
: > "$T/playbook.calls"
FAKE_RC=2 auto_run
check "exit code non-zero"   'grep -q FAILED "$T/deploy.out"'
check "status failed"        '[ "$(status)" = "failed" ]'
check "playbook was called"  '[ -s "$T/playbook.calls" ]'

say "deploy.sh: lint failure blocks the playbook"
: > "$T/playbook.calls"
FAKE_LINT_RC=3 auto_run
check "lint failure logged"  'grep -q "LINT FAILED" "$T/deploy.out"'
check "status lint_failed"   '[ "$(status)" = "lint_failed" ]'
check "playbook not called"  '[ ! -s "$T/playbook.calls" ]'

say "deploy.sh: path filter skips irrelevant commits"
: > "$T/playbook.calls"
docs_sha=$(git -C "$T/seed" rev-parse HEAD)
( cd "$T/seed" && printf 'notes\n' >> README.md && git add -A && git commit -qm "notes only" && git push -q origin main )
git -C "$REPO_DIR" fetch -q origin && git -C "$REPO_DIR" merge -q --ff-only origin/main
FAKE_RC=0 auto_run "$docs_sha"
check "status skipped"       '[ "$(status)" = "skipped" ]'
check "playbook not called"  '[ ! -s "$T/playbook.calls" ]'

say "deploy.sh: AUTO_DEPLOY=false pulls but holds the playbook"
: > "$T/playbook.calls"
FAKE_RC=0 AUTO_DEPLOY=false auto_run
check "status disabled"      '[ "$(status)" = "disabled" ]'
check "playbook not called"  '[ ! -s "$T/playbook.calls" ]'
check "logged the reason"    'grep -q "AUTO_DEPLOY=false" "$T/deploy.out"'

say "deploy.sh: manual run honours CHECK_MODE=false and tags"
: > "$T/playbook.calls"
CHECK_MODE=false FAKE_RC=0 AUTO_DEPLOY=false DEPLOY_REASON=manual DEPLOY_TAGS=baseline,ntp \
    "$PROJ/scripts/deploy.sh" > "$T/deploy.out" 2>&1
check "status success"       '[ "$(status)" = "success" ]'
check "no --check passed"    '! grep -q -- "--check" "$T/playbook.calls"'
check "tags passed through"  'grep -q -- "--tags baseline,ntp" "$T/playbook.calls"'

# =============================================================== part C
say "health.sh reflects poller state"
touch "$REPO_DIR/.deploy/.last-check"
check "healthy when fresh"      'POLL_INTERVAL=300 "$PROJ/scripts/health.sh"'
touch -d "1 hour ago" "$REPO_DIR/.deploy/.last-check" 2>/dev/null || sleep 2
check "unhealthy when stale"    '! POLL_INTERVAL=1 "$PROJ/scripts/health.sh"'
touch "$REPO_DIR/.deploy/.last-check"
echo 5 > "$REPO_DIR/.deploy/.fail-count"
check "unhealthy after 5 fails" '! POLL_INTERVAL=300 "$PROJ/scripts/health.sh"'
echo conflict > "$REPO_DIR/.deploy/.state"
check "unhealthy on conflict"   '! POLL_INTERVAL=300 "$PROJ/scripts/health.sh"'
rm -f "$REPO_DIR/.deploy/.state"; echo 0 > "$REPO_DIR/.deploy/.fail-count"
touch "$REPO_DIR/.deploy/.last-check"
check "healthy again when clean" 'POLL_INTERVAL=300 "$PROJ/scripts/health.sh"'

say "backup.sh snapshots and lists"
"$PROJ/scripts/backup.sh" save > "$T/backup.log" 2>&1
check "snapshot written" 'ls "$T"/backups/content-*.tar.gz >/dev/null 2>&1'
check "snapshot listed"  '"$PROJ/scripts/backup.sh" list | grep -q content-'

say "init-content.sh again is harmless"
"$PROJ/scripts/init-content.sh" > "$T/init2.log" 2>&1
check "reports ready"    'grep -q "content ready" "$T/init2.log"'
check "no re-adopt"      '! grep -q "source of truth" "$T/init2.log"'
check "tree still clean" '[ -z "$(git -C "$REPO_DIR" status --porcelain)" ]'

if [ "$fail" -ne 0 ]; then
    say "watcher log tail"
    tail -n 20 "$T/poll.log"
fi
printf '\n%s\n' "$([ $fail -eq 0 ] && echo ALL-PASS || echo SOME-FAILED)"
say "scratch dir left at $T (delete when done reading it)"
exit $fail
