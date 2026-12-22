# Ansible control node in Docker, with push-to-deploy

[![ci](https://github.com/azrulasree/ansible_docker/actions/workflows/ci.yml/badge.svg)](https://github.com/azrulasree/ansible_docker/actions/workflows/ci.yml)
![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)

An Ansible control node that lives in a container, keeps its playbooks in git, and
redeploys itself within seconds of a push. Nothing about the tooling changes when
your content changes, so **deploys never need an image rebuild**.

## Try it in one command

```bash
git clone https://github.com/azrulasree/ansible_docker.git
cd ansible_docker
./bootstrap.sh
```

**Docker is the only prerequisite.** No Ansible, no Python, no pip, not even `make`:
the script builds the image, starts the containers and runs a playbook inside the
container to prove it works. If Docker is missing it says how to get it
(`--install-docker`) instead of failing somewhere confusing. Then:

```bash
make status   # last deploy, its result, container health
make shell    # the control node itself
make help     # everything else, explained
```

## What this repo is, and what it is not

It is the **control-node tooling plus a worked example**: the image, the
poll-and-deploy loop, a sample inventory for Linux and network devices, and the
tests that prove the loop still behaves. Your own inventories and playbooks come
later - point `GIT_REPO` in `.env` at a repo that holds them.

The boundary that matters, doubly so in a public repo: **whoever can push to the
branch a control node polls can run code on every host in that node's inventory.**
That is inherent to GitOps, not a quirk of these scripts. Keep the tooling public,
keep real inventories in a private repo on a protected branch, and read
[SECURITY.md](SECURITY.md).

```
   your laptop / editor                    Linux server you control
   ┌────────────────────┐    git push    ┌───────────────────────────────────────┐
   │  edit ansible/**    │ ───────────►   │  origin (bare repo, Gitea, GitLab...) │
   └────────────────────┘                 └───────────────┬───────────────────────┘
                                                          │ git fetch (every POLL_INTERVAL)
                                          ┌───────────────▼───────────────┐
   docker compose up                      │ container: ansible-autodeploy │
   ─────────────────►  ┌──────────────┐   │  pull -> lint -> playbook      │
                       │ ansible-     │   └───────────────┬───────────────┘
                       │ control (sh) │◄── shared volume  │ ansible-playbook
                       └──────────────┘   /workspace/repo │
                                                          ▼
                                              Linux hosts (ssh) · network devices (network_cli)
```

Three containers from one image:

| service      | life      | role                                                    |
|--------------|-----------|---------------------------------------------------------|
| `bootstrap`  | runs once | clones or seeds the content volume, then exits          |
| `control`    | long-lived| the box you `make shell` into to run playbooks by hand   |
| `autodeploy` | long-lived| polls git, pulls, lints, runs the playbook, records status |

---

## 1. Bring it up on the server

```bash
git clone https://github.com/azrulasree/ansible_docker.git && cd ansible_docker
./bootstrap.sh            # .env + build + up + self-test, in one go
```

Or step by step, which is the same thing `bootstrap.sh` does:

```bash
make init                 # creates .env from .env.example, plus secrets/ and backups/
$EDITOR .env              # set GIT_REPO, GIT_BRANCH, POLL_INTERVAL; leave CHECK_MODE=true
make build                # image + ansible collections (a few minutes, once)
make key                  # SSH keypair in ./secrets/ssh for targets and for git over ssh
make up                   # bootstrap, then control + autodeploy
make smoke                # proves the container works: no remote hosts needed
make status               # last deploy, history, health, current commit
```

Give the public key to what you manage, then prove reachability:

```bash
cat secrets/ssh/id_ed25519.pub
#   Linux:           ssh-copy-id -i secrets/ssh/id_ed25519.pub ansible@10.10.10.11
#   Cisco/Junos/EOS: add it to the device, or use vault'd passwords (below)
#   git host:        a read-only deploy key is enough for the poller; grant
#                    write only if `make push` should run inside the container

make ping                 # self-test, then ping + a read-only show per host
```

## 2. The daily loop

Everything below happens **inside the container**, in the git checkout at
`/workspace/repo`:

```bash
make shell                # edit ansible/site.yml, add a role, add hosts...
make lint                 # same gate the deployer uses
make diff                 # review
make push MSG="add vlan 200 to access switches"
```

The moment the commit lands on the remote, `autodeploy` fetches it (default every
15s), pulls, lints and runs `DEPLOY_PLAYBOOK`. Watch it happen:

```bash
make poll                 # the watcher's decision log
make logs                 # the playbook output of the last deploy
```

Only want it to react to real changes? `DEPLOY_PATHS` in `.env` filters commits, so
README or docs-only pushes are pulled but do not re-run the playbook.

Run something right now, out of band:

```bash
make run PB=playbooks/ping.yml
make run LIMIT=sw-access-01 CHECK=1        # --check --diff
make deploy                                # exactly what the watcher would do
```

## 3. Turn dry-run off, for real

`.env` ships with `CHECK_MODE=true`, so every automatic run is `--check --diff`:
informative, harmless. Read a few `make logs`, then:

```bash
CHECK_MODE=false       # in .env
make up                # recreate with the new setting
```

Second safety gate: `LINT_BEFORE_DEPLOY=true` means a commit with broken YAML or a
bad role name is pulled but **never executed**; the deploy is marked `lint_failed`.

## 4. Secrets

`./secrets/` is git-ignored and mounted read-only at `/secrets`.

| what | how |
|------|-----|
| SSH key for targets + git | `make key`, then `cat secrets/ssh/id_ed25519.pub` |
| vault password file | `make vaultpass` (writes `/secrets/vault/.vault_pass`, prints it once) |
| device / server credentials | `make vault-new FILE=inventory/group_vars/network_devices/vault.yml` |

Vault-encrypted files live **in git**, the passwords do not. `network_devices.yml`
already expects `vault_network_user`, `vault_network_password`, `vault_network_enable`.

Host keys are not a secret: keep them in `ansible/inventory/known_hosts` and
generate them in one reviewable step:

```bash
make known-hosts && make push MSG="host keys for lab devices"
```

## 5. Layout

```
Dockerfile                      tooling: ansible-core, collections, git, ssh, lint
bootstrap.sh                    one-command first run on a fresh clone
docker-compose.yml              bootstrap / control / autodeploy + keygen helpers
.env                            your knobs (git-ignored, from .env.example)
Makefile                        the whole operator interface (make help)
ansible/                        <-- the content; lives in the git repo
  ansible.cfg                   paths are relative, so the repo works anywhere
  requirements.yml              collections baked into the image (make build)
  site.yml                      what the deployer runs (DEPLOY_PLAYBOOK)
  inventory/lab.yml             groups: linux_servers, network_devices (+ per-vendor)
  inventory/group_vars/*.yml    per-group vars, vault files alongside
  inventory/known_hosts         committed host keys
  playbooks/ping.yml            reachability + credential check
  playbooks/linux-base.yml      role: common (packages, tz, hosts, motd, timesync)
  playbooks/network-backup.yml  ansible-config collect -> ./backups/configs
  roles/common/                 the only example role; add yours next to it
scripts/
  init-content.sh               first-run: clone or seed the volume
  git-poll.sh                   the watcher loop
  deploy.sh                     the single definition of "deploy" (locked, logged)
  entrypoint.sh                 git identity + ssh keys per container
  health.sh                     container health = poller is alive and not stuck
  known-hosts.sh                ssh-keyscan everything in the inventory
  backup.sh                     snapshot / restore the content volume
  freeze-collections.sh         pin exact collection versions for reproducible builds
tests/
  watcher-sandbox.sh            drives the whole loop against a throwaway git repo
  check-content.py              playbooks, roles, templates, handlers, group_vars
secrets/                        ssh keys + vault password (git-ignored)
backups/                        config backups and volume snapshots (git-ignored)
.github/                        CI, issue and PR templates, CODEOWNERS
LICENSE CONTRIBUTING.md SECURITY.md
```

The **content volume** holds the only checkout when running in default mode, so:

```bash
make backup           # tar.gz into ./backups
make backups-list
```

## 6. Adding a host

```bash
make shell
vi /workspace/repo/ansible/inventory/lab.yml     # add the host to a group
vi /workspace/repo/ansible/inventory/group_vars/<group>.yml   # optional vars
ansible-vault edit inventory/group_vars/<group>/vault.yml     # optional creds
make lint && make ping LIMIT=<new-host>          # test before you publish
make push MSG="inventory: add <new-host>"
```

New collections? Add to `ansible/requirements.yml`, then `make build` (that is the
one change that needs an image rebuild). `make freeze WRITE=1` pins exact versions.

## 7. Rollback

```bash
make status                    # which sha is live?
make shell
git -C /workspace/repo revert <bad-sha>
make push MSG="revert <bad-sha>"
```

The watcher pulls the revert and re-runs. Or fix forward - the loop tolerates a
failed deploy and backs off (2x, 4x ... max 5 min), so the next good push lands
immediately after.

## 8. Dev mode (host owns the checkout)

Prefer editing with your normal editor and IDE plugins? Bind-mount the clone you
made on the host instead of using the volume:

```bash
cp docker-compose.override.example.yml docker-compose.override.yml
make up
```

`git pull` on the host now triggers the same deploy path, and the repo you edit is
the repo the container runs. Match `USER_UID`/`USER_GID` in `.env` to your host user.

## 9. Troubleshooting

| symptom | cause and fix |
|---------|---------------|
| `bootstrap` fails: "cannot write /workspace/repo" | A fresh named volume is root-owned and nothing had claimed it. `bootstrap` runs as root and repairs this by itself; if it still fails, set `USER_UID`/`USER_GID` in `.env` to your host user and `make build up`. A volume created before this existed may need `docker volume rm ansible-in-docker_ansible_content` once |
| `git: detected dubious ownership` | entrypoint already whitelists the repo; if you mounted extra paths, add them to `safe.directory` |
| poller logs `CONFLICT: cannot fast-forward` | someone committed or edited tracked files locally: `make shell`, `git -C /workspace/repo status`, then `make push` or `git checkout -- .` |
| `UNREACHABLE ... Host key ... unknown` | `make known-hosts`, commit the result. network_cli uses `ANSIBLE_KNOWN_HOSTS_FILE`, not `ssh` config |
| devices time out on first task | bump `ansible_command_timeout` in `group_vars/network_devices.yml`; older gear also needs `ansible_ssh_type: paramiko` |
| healthcheck keeps failing | `docker inspect --format '{{json .State.Health}}' ansible-autodeploy`; usually a stalled git host or 5 failed deploys in a row |
| deploy does nothing on push | `make poll`: it says exactly why (`AUTO_DEPLOY=false`, path filter, lint gate, no remote) |
| `bootstrap` exits: "could not be adopted" | You set `GIT_REPO` but this node could not clone it, so it refuses to run on the image's example content instead. Reachable from inside the container? `GIT_BRANCH` exists? Credentials in `secrets/` mounted? Unset `GIT_REPO` to run standalone |
| poller logs `Permission denied` inside `/workspace/repo` | The volume belongs to a uid other than the one that runs playbooks. `make build` after changing `USER_UID`, or `docker volume rm ansible-in-docker_ansible_content` to let `bootstrap` claim it again |
| playbook runs but no changes | `CHECK_MODE=true` is a dry run; look for `CHECK MODE` in `make logs` |

Useful state files (inside the container, in the volume):

```
/workspace/repo/.deploy/status.json     last run: status, sha, duration, exit code
/workspace/repo/.deploy/history.jsonl   last 500 runs, one JSON per line
/workspace/repo/.deploy/deploy.log      full playbook output (rotates at 5 MB)
```

## 10. Checking the automation itself

The watcher is the part that can quietly stop deploying, so it has a test that needs
no docker and no devices:

```bash
make test
```

It builds a throwaway git remote in a temp directory, points `init-content.sh` and
`git-poll.sh` at it, and asserts the behaviour you depend on:

- a push to `ansible/` is pulled and deployed; a README-only commit is not
- the lint gate blocks the playbook, and the failure is recorded
- `AUTO_DEPLOY=false` pulls but holds the playbook; manual runs still go through
- a diverged checkout is reported as `conflict` instead of being force-merged, and
  clears itself once you fix it
- an unreachable remote is logged and the loop keeps running
- `health.sh` goes unhealthy on a stalled poller, a conflict, or repeated failures
- `--check --diff`, `--tags`, `--limit` and `--forks` reach `ansible-playbook`

`ansible-playbook` and `ansible-lint` are always shimmed, so it cannot touch a
device. Run it after any change to `scripts/`, and add a case when you add a rule.

Two more checks cover the content rather than the loop:

```bash
make content    # tests/check-content.py: references, handlers, templates, group_vars
make lint       # ansible-lint, the same gate the deployer applies before running
```

And one that needs docker but no devices, because the sandbox shims
`ansible-playbook` while this one does not:

```bash
make e2e        # real containers, a real git origin, commits pushed at a running
                # control node; the deploy is read back from ./backups
```

`make e2e` starts the stack against a throwaway origin, then proves the four
behaviours that matter: a content commit is pulled, linted and deployed on its own;
the deployed commit is the one that was pushed; a README-only commit is pulled but
deliberately *not* deployed; and a playbook that fails `ansible-lint` is refused,
leaving the last good state in place.

CI runs all of the above on every push and pull request - content lint and
module existence, the 54-check sandbox, a clean `docker build` plus a playbook run
inside the built image, `docker compose config`, and the end-to-end deploy - so a
fresh clone is either known-good or visibly red.

## 11. Worth knowing before this goes to production

- Run one control node per environment (`INVENTORY=inventory/prod.yml`) and let it
  poll a protected branch; require review before merge so the loop is your gatekeeper.
- `site.yml` should stay idempotent and boring: config you want enforced on every
  push, plus read-only collection. Destructive work goes in its own playbook,
  run by hand.
- Keep `secrets/ssh/id_ed25519` scoped: a read-only deploy key on the git host,
  and a dedicated Ansible account on targets with only the privileges you want automated.
- `backups/` and `./secrets` should be in your host backup job. `make clean` destroys
  the volume.

## 12. Contributing and license

Clone it, run the checks, send a pull request:

```bash
./bootstrap.sh                       # only if you have not already
bash tests/watcher-sandbox.sh        # ALL-PASS
python3 tests/check-content.py       # no cross-reference problems
make lint                            # ansible-lint clean
bash tests/e2e-compose.sh            # E2E-PASS: a push really does deploy (needs docker)
```

[CONTRIBUTING.md](CONTRIBUTING.md) says where each kind of change belongs and what
will make a review go quickly. Anything under `scripts/`, `Dockerfile`, the compose
file, `ansible/ansible.cfg`, the inventory or CI needs a maintainer's approval
([CODEOWNERS](.github/CODEOWNERS)); playbooks, roles and docs are open.

Released under the MIT license - see [LICENSE](LICENSE). Security reports go through
the private flow in [SECURITY.md](SECURITY.md), not the issue tracker.

