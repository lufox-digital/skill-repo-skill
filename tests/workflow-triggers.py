#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
"""When the reusable workflows for skill repositories run.

The files are read line by line, because the suite needs no YAML parser.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = REPO_ROOT / ".github/workflows"
TEMPLATES = REPO_ROOT / "skills/skill-repo/templates/.github/workflows"

REUSABLES = ("tests.yml", "validate.yml", "eval-validate.yml")
CALL = re.compile(
    r"^    uses: (?:\./|[\w-]+/skill-repo-skill/)\.github/workflows/"
    rf"(?:{'|'.join(map(re.escape, REUSABLES))})(?:@\S+)?$",
    re.MULTILINE,
)
NOT_QUEUE_PUSH = (
    "${{ !(github.event_name == 'push' && github.actor == 'github-merge-queue[bot]') }}"
)

failures = 0


def check(label: str, expected: object, actual: object) -> None:
    global failures
    if actual == expected:
        print(f"  ok   {label}")
    else:
        print(f"  FAIL {label}: expected {expected!r}, got {actual!r}")
        failures += 1


def section(text: str, key: str) -> str:
    """The indented lines below the top-level `key:`."""
    match = re.search(rf"^{key}:\n((?:[ #].*\n|\n)*)", text, re.MULTILINE)
    return match.group(1) if match else ""


def children(block: str) -> list[str]:
    """The keys at the first level of a section."""
    return re.findall(r"^  ([\w-]+):", block, re.MULTILINE)


def check_triggers() -> None:
    for name in REUSABLES:
        triggers = children(section((WORKFLOWS / name).read_text("utf-8"), "on"))
        check(f"{name} runs only when it is called", ["workflow_call"], triggers)

    callers = []
    for path in sorted([*WORKFLOWS.glob("*.yml"), *TEMPLATES.glob("*.template")]):
        text = path.read_text("utf-8")
        triggers = children(section(text, "on"))
        if CALL.search(text) and "push" in triggers:
            callers.append(path.name)
            check(
                f"{path.name} runs in the merge queue", True, "merge_group" in triggers
            )
    # A pattern that matches nothing would pass every check in the loop.
    check(
        "the callers on push are found",
        [
            "eval-validate-caller.yml",
            "lint.yml",
            "self-test.yml",
            "tests-caller.yml",
            "validate.yml.template",
        ],
        sorted(callers),
    )


def check_queue_push() -> None:
    """Every job skips on a push by the merge queue, and on nothing else."""
    for name in REUSABLES:
        jobs = section((WORKFLOWS / name).read_text("utf-8"), "jobs")
        conditions = re.findall(r"^    if: (.*?)(?: #.*)?$", jobs, re.MULTILINE)
        check(
            f"{name}: the jobs skip on a push by the merge queue",
            [NOT_QUEUE_PUSH] * len(children(jobs)),
            conditions,
        )


def main() -> int:
    check_triggers()
    check_queue_push()
    print(
        f"{failures} check(s) FAILED" if failures else "workflow-triggers: all passed"
    )
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
