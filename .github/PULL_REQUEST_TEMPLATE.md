<!--
Thanks for contributing. Delete any instruction comments before submitting.
-->

## What this changes

<!-- One or two sentences. What breaks today, and what behaviour do you want instead? -->

## How it was verified

Put an `x` in the boxes you actually ran, and add the command output where useful.

- [ ] `bash tests/watcher-sandbox.sh` → `ALL-PASS`
- [ ] `python3 tests/check-content.py` → `no cross-reference problems`
- [ ] `make lint` (or `cd ansible && ansible-lint --config-file ../.ansible-lint .`) clean
- [ ] `make smoke` passes inside the container
- [ ] `make run PB=... CHECK=1` against a real host, and I checked the diff
- [ ] I ran this change against a device I own and it did what I said

If a box is unchecked, say why in one line rather than leaving it a mystery.

## Notes for the reviewer

- Does this change what the deployer runs, or when? (`scripts/`, `.env.example`, `ansible.cfg`)
- Does it touch how credentials or host keys are handled? If yes, describe it.
- Anything a reader of `git log` in six months should know.

## Checklist

- [ ] No secrets, tokens, hostnames of real systems, or real IP ranges committed
- [ ] New behaviour has a check in `tests/` so it cannot silently regress
- [ ] Docs updated (README section, `.env.example` comments, `make help` text)
