# Security policy

## Reporting a problem

Please do not open a public issue for anything that could leak credentials or run a
playbook without authorisation. Use
**GitHub → Security → Report a vulnerability** on this repository, or reach the
maintainer directly. You should get a reply within a few days; fixed advisories get
a published security advisory and a release note.

## What this project gives you

- Credentials never live in git. `./secrets/` (SSH keys, the vault password file) is
  git-ignored and mounted read-only; vault-encrypted files are the only credential
  material in the tree.
- Host keys are pinned in a committed `known_hosts`, so a first connection is a
  reviewable diff instead of a prompt nobody reads.
- The long-lived containers (`control`, `autodeploy`) run as a non-root user with
  no Docker socket, no host filesystem and no inbound ports. The one-shot
  `bootstrap` service runs as root for exactly one reason: Docker hands a fresh
  named volume over root-owned, so somebody has to claim it once before an
  unprivileged first run can write to it. It touches only that content volume,
  does no network work beyond the `git fetch` you configured, and exits.
- Nothing deploys without passing the lint gate, and dry-run is the default.

## What this project cannot give you

It is an automation runner, so treat it like one. The hard boundary is this:

> **Whoever can push to the branch a control node polls can run arbitrary code on
> every host in that node's inventory.**

That is inherent to GitOps, not a flaw in these scripts. For a public repository
this matters twice over, so the intended split is:

- This public repo holds the *tooling and example content*. Anyone may clone it.
- Your *real* inventories, vault files and playbooks live in a **private** repo, and
  each production control node polls a **protected branch** there that requires
  review. See `GIT_REPO` in `.env.example`.

Recommended, at minimum:

1. Branch protection on the polled branch: required review, required status checks,
   no force-push. (`gh api` snippet in `.github/CODEOWNERS`.)
2. A read-only deploy key for the poller; grant write only where `make push` is
   meant to run. Fine-grained tokens scoped to a single repository beat org-wide ones.
3. A dedicated Ansible account on the targets, with only the sudo/enable privileges
   the playbooks actually need. Rotate it on suspicion, not annually.
4. Pin your collections (`make freeze WRITE=1`) so a rebuild cannot pull a
   different version than the one you tested - supply chain, not just reproducibility.
5. Keep `.env` out of backups that leave your boundary; it can hold a git token.

`ansible-lint`'s `risky-*` rules exist for a reason; if you suppress one, leave a
comment saying why.
