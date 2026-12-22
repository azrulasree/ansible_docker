# Everything you should need to run this, through docker compose.
# `.RECIPEPREFIX` lets the recipes below use spaces instead of tabs.
SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help
.RECIPEPREFIX := >

COMPOSE ?= docker compose
INV     ?= inventory/lab.yml
PB      ?= site.yml
LIMIT   ?= all
FORKS   ?= 20
CHECK   ?=
MSG     ?= ansible content update from control node
MOD     ?= ansible.builtin.ping
ARG     ?=
FILE    ?=
URL     ?=
WRITE   ?=

# --check --diff when CHECK=1
CHECKFLAG = $(if $(filter 1 true yes on,$(CHECK)),--check --diff,)
# start the control node if it is not running yet
ENSURE = $(COMPOSE) up -d control >/dev/null &&

.PHONY: help init build up down restart ps logs poll status shell \
        ping run adhoc check lint content syntax smoke test e2e deploy force \
        pull push commit diff remote known-hosts freeze \
        key vaultpass vault-new vault-edit vault-view \
        backup backups-list clean

help: ## show this help
 @awk 'BEGIN{FS=":.*## "}/^[a-zA-Z0-9_.-]+:.*## /{printf "  \033[36m%-16s\033[0m %s\n",$$1,$$2}' $(MAKEFILE_LIST)

# ------------------------------------------------------------------ setup
init: ## create .env and the secrets/backups dirs
 @test -f .env || (cp .env.example .env && echo "created .env -> set GIT_REPO, POLL_INTERVAL, CHECK_MODE")
 @mkdir -p secrets/ssh secrets/vault backups
 @echo "next: make build && make key && make up"

build: ## build the image (tooling + collections). Rerun after editing Dockerfile or ansible/requirements.yml
 $(COMPOSE) build

up: ## bootstrap -> control + autodeploy (the watcher starts here)
 $(COMPOSE) up -d

down: ## stop containers; the content volume and ./backups are kept
 $(COMPOSE) down

restart: ## restart everything
 $(COMPOSE) restart

ps: ## container and health status
 $(COMPOSE) ps

# ------------------------------------------------------------------- run
shell: ## interactive shell in the control node, in ansible/
 $(ENSURE) $(COMPOSE) exec control bash

ping: ## reachability + credential check for every host in the inventory
 $(ENSURE) $(COMPOSE) exec -T control ansible-playbook -i $(INV) playbooks/ping.yml

run: ## run a playbook now: make run PB=site.yml LIMIT=app01 CHECK=1
 $(ENSURE) $(COMPOSE) exec -T control ansible-playbook -i $(INV) $(PB) --limit $(LIMIT) --forks $(FORKS) $(CHECKFLAG)

check: ## dry run of the deploy playbook (--check --diff)
 $(ENSURE) $(COMPOSE) exec -T control ansible-playbook -i $(INV) $(PB) --limit $(LIMIT) --forks $(FORKS) --check --diff

adhoc: ## ad-hoc module: make adhoc LIMIT=sw-core-01 MOD=ansible.netcommon.cli_command ARG="show version"
 $(ENSURE) $(COMPOSE) exec -T control ansible $(LIMIT) -i $(INV) -m $(MOD) -a "$(ARG)"

syntax: ## parse the playbook without connecting: make syntax PB=site.yml
 $(ENSURE) $(COMPOSE) exec -T control ansible-playbook -i $(INV) $(PB) --syntax-check

lint: ## ansible-lint the content (the same gate the deployer uses)
 $(ENSURE) $(COMPOSE) exec -T control bash -c 'cd /workspace/repo/ansible && ansible-lint --config-file ../.ansible-lint .'

content: ## static check of playbooks, roles, templates, handlers and group_vars
 python3 tests/check-content.py

smoke: ## prove the container works with zero remote targets
 $(ENSURE) $(COMPOSE) exec -T control ansible-playbook -i inventory/localhost.yml playbooks/ping.yml

test: ## exercise the watcher logic on the host (no docker, no devices touched)
 bash tests/watcher-sandbox.sh

e2e: ## real containers + a real push, and the deploy is read back from ./backups
 bash tests/e2e-compose.sh

# --------------------------------------------------------------- deploy
deploy: ## run the deploy hook immediately (same code path the watcher uses)
 $(COMPOSE) exec -T autodeploy /scripts/deploy.sh

force: ## ask the watcher to deploy on its next tick
 $(COMPOSE) exec -T autodeploy bash -c 'mkdir -p /workspace/repo/.deploy && touch /workspace/repo/.deploy/force'

status: ## last deploy result, recent history, health, current commit
 $(COMPOSE) exec -T autodeploy bash -c 'echo "--- last deploy"; jq . /workspace/repo/.deploy/status.json 2>/dev/null || echo "(none yet)"; echo "--- history"; tail -n 5 /workspace/repo/.deploy/history.jsonl 2>/dev/null; echo "--- git"; git -C /workspace/repo log --oneline -3'
 $(COMPOSE) ps

poll: ## follow the watcher; every pull/deploy decision appears here
 $(COMPOSE) logs -f --tail=50 autodeploy

logs: ## follow the deploy output log
 $(COMPOSE) exec -T autodeploy tail -n 80 -f /workspace/repo/.deploy/deploy.log

# ------------------------------------------------------------------ git
pull: ## git pull --ff-only inside the container
 $(ENSURE) $(COMPOSE) exec -T control git -C /workspace/repo pull --ff-only

diff: ## what has changed in the live checkout
 $(ENSURE) $(COMPOSE) exec -T control git -C /workspace/repo status --short

commit: ## stage and commit edits made inside the container
 $(ENSURE) $(COMPOSE) exec -T control bash -c 'git -C /workspace/repo add -A && (git -C /workspace/repo diff --cached --quiet || git -C /workspace/repo commit -m "$(MSG)")'

push: commit ## publish edits; other control nodes pick them up within POLL_INTERVAL
 $(ENSURE) $(COMPOSE) exec -T control git -C /workspace/repo push -u origin HEAD

remote: ## point the checkout at your git host: make remote URL=git@host:team/ansible.git
 $(ENSURE) $(COMPOSE) exec -T control git -C /workspace/repo remote set-url origin $(URL)
 $(MAKE) --no-print-directory pull

known-hosts: ## rebuild inventory/known_hosts from the inventory (then commit it)
 $(ENSURE) $(COMPOSE) exec -T control /scripts/known-hosts.sh

freeze: ## print requirements.yml with exact installed collection versions (WRITE=1 to apply)
 $(ENSURE) $(COMPOSE) exec -T control bash -c 'WRITE=$(WRITE) /scripts/freeze-collections.sh'

# --------------------------------------------------------------- secrets
key: ## create the SSH keypair used for targets and for git over ssh
 $(COMPOSE) run --rm keygen

vaultpass: ## create and print the vault password file (store it somewhere safe)
 $(COMPOSE) run --rm vaultpass

vault-new: ## create an encrypted file: make vault-new FILE=inventory/group_vars/network_devices/vault.yml
 @test -n "$(FILE)" || { echo "usage: make vault-new FILE=inventory/group_vars/<group>/vault.yml"; exit 1; }
 $(ENSURE) $(COMPOSE) exec control bash -c 'cd /workspace/repo/ansible && test -f "$(FILE)" || ansible-vault create "$(FILE)"'

vault-edit: ## decrypt, edit, re-encrypt: make vault-edit FILE=...
 @test -n "$(FILE)" || { echo "usage: make vault-edit FILE=<file>"; exit 1; }
 $(ENSURE) $(COMPOSE) exec control bash -c 'cd /workspace/repo/ansible && ansible-vault edit "$(FILE)"'

vault-view: ## print a vault file without editing: make vault-view FILE=...
 @test -n "$(FILE)" || { echo "usage: make vault-view FILE=<file>"; exit 1; }
 $(ENSURE) $(COMPOSE) exec -T control bash -c 'cd /workspace/repo/ansible && ansible-vault view "$(FILE)"'

# ------------------------------------------------------------- safety net
backup: ## snapshot the content volume into ./backups
 $(COMPOSE) exec -T control /scripts/backup.sh save

backups-list: ## list snapshots
 $(COMPOSE) exec -T control /scripts/backup.sh list

clean: ## DANGER: remove containers AND the content volume (backup first!)
 @echo "This deletes the content volume holding the live checkout."
 @echo "Backup first with 'make backup'. Ctrl-C to abort."
 @sleep 5
 $(COMPOSE) down -v
