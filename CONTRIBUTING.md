# Contributing

Start by cloning and running it:

```bash
git clone https://github.com/azrulasree/ansible_docker.git
cd ansible_docker
./bootstrap.sh          # needs only Docker: builds, starts, self-tests
make help               # every operator command
```

You do not need Ansible, Python or an SSH key on your host to work on this. The
tooling lives in the image; your host needs Docker, git and bash.

## The checks before a pull request

```bash
bash tests/watcher-sandbox.sh   # the deploy loop, against a throwaway git repo
python3 tests/check-content.py  # playbooks, roles, templates, handlers, group_vars
make lint                       # ansible-lint, the same gate the deployer uses
bash tests/e2e-compose.sh       # real containers: push -> pulled -> linted -> deployed
```

The first three are cheap and run in CI on every push, so nothing is wasted by
letting CI catch it. `tests/watcher-sandbox.sh` never invokes real Ansible or
touches a device: `ansible-playbook` and `ansible-lint` are shimmed.
`tests/e2e-compose.sh` is the opposite - it uses the real image and the real
`ansible-playbook`, against a git origin it creates in a temp directory, and is the
slowest check here (a few minutes, mostly building).

## Where to put things

| change | goes in |
|--------|---------|
| new playbooks, roles, inventory | `ansible/` |
| how deploys are triggered or gated | `scripts/` plus a case in `tests/watcher-sandbox.sh` |
| a new knob | `.env.example` (with a comment), `scripts/`, and the README table |
| a new collection | `ansible/requirements.yml`, then `make build` |
| operator command | `Makefile`, with a `## ` help string |

Anything with an `.env` switch needs three things to agree: the default in
`.env.example`, the fallback inside the script, and the README line. When they
disagree, the script's inline default wins at runtime - which is exactly the kind
of bug a test catches.

## Rules of the repo

- **No credentials, ever.** Hostnames, IP ranges, tokens and device passwords stay
  out. Playbooks must read them from vault or `.env`. `secrets/` is git-ignored.
- **Idempotent or it does not go in `site.yml`.** The deploy playbook runs on every
  push; anything destructive belongs in its own playbook that a human runs.
- **New behaviour gets a check.** If you change when a deploy happens, add a case
  to `tests/watcher-sandbox.sh`. Untested trigger logic is how an automation
  quietly stops deploying.
- **Do not break a fresh clone.** `./bootstrap.sh` on a machine that has never
  seen this repo is the contract. Anything that requires hand-editing before the
  first successful `up` is a bug.
- Fully qualified module names (`ansible.builtin.copy`, not `copy`).
- Shell scripts stay LF (`.gitattributes` enforces it) and must pass `bash -n`.

## Style, briefly

Explain *why* in comments when a line is not obvious; the code already says what.
Prefer a boring solution that an on-call engineer can read at 3am over a clever one.

## License

By opening a pull request you agree that your contribution is licensed under the
MIT license in [LICENSE](LICENSE).
