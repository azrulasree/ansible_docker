#!/usr/bin/env bash
# One command to go from a fresh clone to a running control node.
#
#   ./bootstrap.sh              check prerequisites, build, start, prove it works
#   ./bootstrap.sh --no-build   use an image you already have
#   ./bootstrap.sh --no-smoke   start it, skip the self-test
#   ./bootstrap.sh --install-docker  offer to install Docker Engine first
#
# Deliberate choices: no make, no python, no pip on your host; plain bash and
# docker only. Everything else lives in the image. Idempotent - safe to re-run.
set -uo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1

build=1
smoke=1
install_docker=0
for arg in "$@"; do
    case "$arg" in
        --no-build)      build=0 ;;
        --no-smoke)      smoke=0 ;;
        --install-docker) install_docker=1 ;;
        -h|--help)       grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $arg (try --help)" >&2; exit 2 ;;
    esac
done

step() { printf '\n\033[1;36m==>\033[0m %s\n' "$*"; }
ok()   { printf '    \033[32mok\033[0m     %s\n' "$*"; }
warn() { printf '    \033[33mwarn\033[0m   %s\n' "$*"; }
die()  { printf '\n\033[31mERROR\033[0m %s\n\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- docker
step "checking prerequisites"
if ! command -v docker >/dev/null 2>&1; then
    if [ "$install_docker" = 1 ]; then
        echo "Docker is not installed. Official script (needs sudo):"
        echo "  curl -fsSL https://get.docker.com | sudo sh"
        echo "then re-run: ./bootstrap.sh"
        exit 1
    fi
    die "Docker is not installed. Run './bootstrap.sh --install-docker' for the one-liner, install it yourself, then re-run. Nothing else needs to be installed on this host."
fi
ok "docker $(docker --version | sed 's/Docker version //;s/,.*//')"

if ! docker info >/dev/null 2>&1; then
    die "the Docker daemon is not reachable. Start it ('sudo systemctl start docker') or add yourself to the docker group ('sudo usermod -aG docker $USER', then re-login)."
fi
ok "daemon reachable"

compose="docker compose"
if ! docker compose version >/dev/null 2>&1; then
    if command -v docker-compose >/dev/null 2>&1; then
        compose="docker-compose"
        warn "using legacy 'docker-compose'. Compose v2.24+ is recommended."
    else
        die "neither 'docker compose' nor 'docker-compose' was found. Install the Docker Compose plugin."
    fi
fi
ok "compose: $($compose version --short 2>/dev/null || echo unknown)"

if [ ! -f Makefile ] || [ ! -f docker-compose.yml ]; then
    die "run this script from the root of the cloned repository."
fi

# ---------------------------------------------------------------- config
step "preparing local config"
if [ ! -f .env ]; then
    cp .env.example .env
    ok "created .env from .env.example (edit it to set GIT_REPO and flip CHECK_MODE)"
else
    ok ".env already present, left untouched"
fi
mkdir -p secrets/ssh secrets/vault backups
ok "secrets/ and backups/ exist (both are git-ignored)"

if ! git -C . rev-parse HEAD >/dev/null 2>&1; then
    warn "this is not a git checkout: the auto-deploy watcher has nothing to poll. Either clone the repo or set GIT_REPO in .env."
elif [ -z "$(git config --get remote.origin.url 2>/dev/null)" ]; then
    warn "no 'origin' remote. The watcher will pull nothing; 'make push' needs a remote. See the README, section 'The daily loop'."
fi

# ---------------------------------------------------------------- build
if [ "$build" = 1 ]; then
    step "building the control-node image (one-off, 2-4 minutes: ansible-core + collections)"
    # shellcheck disable=SC2086
    $compose build || die "image build failed. Check the output above; 'docker compose build --progress=plain' gives the full log."
    ok "image built"
else
    step "skipping build (--no-build)"
fi

# ---------------------------------------------------------------- start
step "starting the containers"
# shellcheck disable=SC2086
$compose up -d || die "'$compose up -d' failed. See '$compose ps' and '$compose logs'."

for _ in $(seq 60); do
    if [ -n "$($compose ps -q control 2>/dev/null)" ]; then
        state=$(docker inspect --format '{{.State.Status}}' "$($compose ps control | awk 'NR>1{print $1}' | head -n1)" 2>/dev/null || echo "")
        [ "$state" = "running" ] && break
    fi
    sleep 1
done
ok "control + autodeploy are up"

# ---------------------------------------------------------------- prove
if [ "$smoke" = 1 ]; then
    step "self-test: running a playbook inside the container (no remote hosts needed)"
    # shellcheck disable=SC2086
    if $compose exec -T control ansible-playbook -i inventory/localhost.yml playbooks/ping.yml; then
        ok "the control node can run playbooks"
    else
        die "the self-test failed. Show the reason with: $compose logs control"
    fi
fi

# ---------------------------------------------------------------- report
step "status"
$compose ps

cat <<'DONE'

  Up and running. Next steps
  --------------------------
    make shell        edit inventory and playbooks inside the container
    make help         every command, explained
    make status       last deploy, its result, container health
    make poll         watch the git poller decide to deploy (Ctrl-C to leave)

  To point it at your own repo (so pushes auto-deploy):
    1. set GIT_REPO=... in .env            (https://user:token@host/org/repo.git
                                            or git@host:org/repo.git)
    2. make up                            the watcher picks the remote up
    3. make ping                          prove reachability to your hosts

  Before real changes:
    - add your devices and servers to ansible/inventory/lab.yml
    - make key                            ssh keypair for targets and for git
    - make known-hosts && make push       commit reviewed host keys
    - flip CHECK_MODE=false in .env once a few dry runs look right

  Nothing here sends credentials to the image: ./secrets is git-ignored and
  mounted read-only.
DONE
