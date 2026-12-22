#!/usr/bin/env python3
"""Static cross-reference check for the Ansible content in this repo.

Fast, dependency-light guard that catches the boring-but-frequent breakage
before it reaches a device:

  * site.yml only imports playbooks that exist
  * every play has 'hosts', every task uses a fully qualified module name
  * roles referenced by a play exist, with tasks/main.yml
  * templates referenced by a task exist, and no template is orphaned
  * every 'notify' names a handler that exists, and no handler is dead code
  * every inventory/group_vars/<name>.yml matches a real group

Run from the repo root:  python3 tests/check-content.py
Also used by CI (.github/workflows/ci.yml) and `make content`.
"""
from __future__ import annotations

import glob
import os
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    print("pyyaml is required: pip install pyyaml (or run 'make content' inside the container)")
    sys.exit(2)

A = "ansible"
NON_MODULE = {
    "name", "when", "notify", "register", "changed_when", "failed_when", "become",
    "become_method", "become_user", "delegate_to", "loop", "vars", "tags",
    "environment", "block", "rescue", "always", "listen", "ignore_errors",
    "until", "retries", "delay", "run_once", "throttle", "when_overrides",
    "no_log", "timeout", "poll", "async", "any_errors_fatal", "connection",
    "collections", "module_defaults", "ignore_unreachable", "args", "pipefail",
    "changed_when_result", "loop_control", "notify_when_skipped", "local_action",
    "action", "meta",
}
problems: list[str] = []
# every module name referenced by the content; CI feeds these to `ansible-doc`
# so a plausible-but-nonexistent module (e.g. ansible.netcommon.cli_ping) fails
# a build instead of failing someone's first real run
modules: set[str] = set()
# flow-control actions that are valid in a task but have no ansible-doc entry
UNDOCUMENTED = {"ansible.builtin.meta"}
# Ansible magic variables. `register:` or `set_fact:` of one of these names is
# shadowed by the real thing, so the variable silently holds something else. The
# bug this catches is quiet: ping.yml registered into ansible_version and only
# failed two tasks later, far from the cause.
MAGIC_VARS = {
    "ansible_version", "ansible_check_mode", "ansible_diff_mode", "ansible_facts",
    "ansible_limit", "ansible_loop_var", "ansible_parent_list_loop", "ansible_run_tags",
    "ansible_search_path", "ansible_task", "environment", "failed_when_result",
    "groups", "hostvars", "inventory_dir", "inventory_file", "inventory_hostname",
    "inventory_hostname_short", "omit", "play_hosts", "role_names",
}
LIST_MODULES = "--list-modules" in sys.argv


def check_var_name(where: str, how: str, name: str) -> None:
    if name in MAGIC_VARS:
        problems.append(f"{where}: {how} '{name}' shadows an Ansible magic variable")
    elif name.startswith("ansible_"):
        problems.append(f"{where}: {how} '{name}' uses the reserved ansible_ prefix")


def info(msg: str) -> None:
    """Progress for humans. With --list-modules it goes to stderr, so stdout is a
    clean list of module names that CI can pipe straight into ansible-doc."""
    print(msg, file=sys.stderr if LIST_MODULES else sys.stdout)


def load(path: str):
    with open(path, encoding="utf-8") as fh:
        return yaml.safe_load(fh)


def read(path: str) -> str:
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def check_tasks(where: str, tasks, base: str, handlers_text: str | None) -> None:
    for task in tasks or []:
        if not isinstance(task, dict):
            problems.append(f"{where}: task is not a mapping: {task!r}")
            continue
        for key in ("block", "rescue", "always"):
            if key in task:
                check_tasks(where, task[key], base, handlers_text)
        mods = [k for k in task if k not in NON_MODULE and not k.startswith("with_")]
        if not mods:
            continue  # block/rescue containers
        if len(mods) > 1:
            problems.append(f"{where}: multiple modules in one task: {mods}")
        mod = mods[0]
        if "." not in mod:
            problems.append(f"{where}: use the fully qualified module name, got '{mod}'")
        elif mod not in UNDOCUMENTED:
            modules.add(mod)
        reg = task.get("register")
        if isinstance(reg, str):
            check_var_name(where, "register", reg)
        facts = task.get("ansible.builtin.set_fact") or task.get("set_fact")
        if isinstance(facts, dict):
            for name in facts:
                check_var_name(where, "set_fact", name)
        args = task[mod]
        if not isinstance(args, dict):
            args = {"_raw": args} if args is not None else {}
        if isinstance(args, dict) and "template" in mod and args.get("src"):
            if not os.path.exists(os.path.join(base, "templates", args["src"])):
                problems.append(f"{where}: template not found: {args['src']}")
        if mod.endswith(".shell"):
            body = str(args.get("cmd", "")) + str(args.get("_raw", ""))
            if "|" in body and not (task.get("pipefail") or args.get("pipefail")):
                problems.append(f"{where}: .shell with a pipe needs 'pipefail: true'")
        targets = task.get("notify")
        if isinstance(targets, str):
            targets = [targets]
        for target in targets or []:
            if handlers_text is not None and target not in handlers_text:
                problems.append(f"{where}: notifies an undefined handler: {target}")


def main() -> int:
    if not os.path.isdir(A):
        print(f"run this from the repository root (no '{A}/' directory here)")
        return 2

    # 1. entry point
    site = load(os.path.join(A, "site.yml"))
    for entry in site or []:
        ref = entry.get("ansible.builtin.import_playbook")
        if not ref:
            problems.append(f"site.yml: entry without import_playbook: {list(entry)}")
        elif not os.path.exists(os.path.join(A, ref)):
            problems.append(f"site.yml: imports a missing playbook: {ref}")
    info(f"site.yml imports {len(site or [])} playbook(s)")

    # 2. playbooks
    play_files = sorted(set(glob.glob(f"{A}/playbooks/*.yml")) | {f"{A}/site.yml"})
    for path in play_files:
        if path.endswith("requirements.yml"):
            continue
        for play in load(path) or []:
            if "hosts" not in play and "import_playbook" not in str(play):
                problems.append(f"{path}: play without 'hosts'")
            for role in play.get("roles") or []:
                name = role.get("role") if isinstance(role, dict) else role
                if not os.path.isdir(os.path.join(A, "roles", name)):
                    problems.append(f"{path}: role not found: {name}")
            check_tasks(path, play.get("tasks"), A, None)
    info(f"playbooks checked: {len(play_files)}")

    # 3. roles
    roles = sorted(glob.glob(f"{A}/roles/*"))
    for rdir in roles:
        role = os.path.basename(rdir)
        tasks_file = os.path.join(rdir, "tasks", "main.yml")
        if not os.path.exists(tasks_file):
            problems.append(f"roles/{role}: missing tasks/main.yml")
            continue
        tasks_text = read(tasks_file)
        handlers_file = os.path.join(rdir, "handlers", "main.yml")
        handlers_text = read(handlers_file) if os.path.exists(handlers_file) else ""
        check_tasks(f"roles/{role}", load(tasks_file), rdir, handlers_text)
        if handlers_text:
            for handler in load(handlers_file) or []:
                hname = handler.get("name") or handler.get("listen")
                if hname and hname not in tasks_text:
                    problems.append(f"roles/{role}: handler is never notified: {hname}")
        for tmpl in glob.glob(f"{rdir}/templates/*"):
            if os.path.basename(tmpl) not in tasks_text:
                problems.append(f"roles/{role}: template never used: {os.path.basename(tmpl)}")
    info(f"roles checked: {len(roles)}")

    # 4. inventory <-> group_vars
    groups = {"all"}

    def walk(node) -> None:
        if isinstance(node, dict):
            for key, value in node.items():
                if key == "children" and isinstance(value, dict):
                    groups.update(value)
                walk(value)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    for inv in sorted(glob.glob(f"{A}/inventory/*.yml")):
        walk(load(inv))
    for gv in sorted(glob.glob(f"{A}/inventory/group_vars/*.yml")):
        name = os.path.splitext(os.path.basename(gv))[0]
        if name not in groups:
            problems.append(f"group_vars/{os.path.basename(gv)}: no group named '{name}' in the inventory")
    info(f"inventory groups: {', '.join(sorted(groups))}")

    if LIST_MODULES:
        for mod in sorted(modules):
            print(mod)
        return 0

    print(f"modules referenced: {len(modules)} (verify them with 'tests/check-content.py --list-modules')")
    if problems:
        print("\nPROBLEMS:")
        for p in problems:
            print(" -", p)
        return 1
    print("\nno cross-reference problems")
    return 0


if __name__ == "__main__":
    sys.exit(main())
