#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/pre-commit-hooks.sh — when the validate-skill hook runs.
#
# validate-skill.sh reads nearly the whole repository, so its hook runs on every
# commit. The validator comes from main and a file filter from the pinned rev, so
# the filter would lag behind what the validator reads. A deleted file never
# matches one, although it can leave a dead reference.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SHIPPED="$ROOT/.pre-commit-hooks.yaml"
# This repository runs the hook from its working copy.
OWN="$ROOT/.pre-commit-config.yaml"

fail=0
check() { # check <name> <expected> <actual>
    local name="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: expected '$expected', got '$actual'"
        fail=1
    fi
}

# hook <file> <id>: the lines of one hook, without their indentation
hook() {
    local file="$1" id="$2"
    sed 's/^ *//' "$file" | awk -v start="- id: $id" '/^- (id|repo): / { on = ($0 == start) } on'
}

for file in "$SHIPPED" "$OWN"; do
    name="$(basename "$file")"
    validate="$(hook "$file" validate-skill)"
    check "$name: the validate-skill hook is found" yes "$([[ -n "$validate" ]] && echo yes || echo no)"
    check "$name: validate-skill runs whatever a commit touches" 1 "$(grep -cx 'always_run: true' <<<"$validate")"
    check "$name: validate-skill has no file filter" 0 "$(grep -cE '^(files|types|types_or|exclude):' <<<"$validate")"
    check "$name: validate-skill gets no file names" 1 "$(grep -cx 'pass_filenames: false' <<<"$validate")"
done
check "validate-skill runs once per commit, also for a merge" 1 \
    "$(hook "$SHIPPED" validate-skill | grep -cxF 'stages: [pre-commit, pre-merge-commit]')"
for id in validate-evals check-version-parity; do
    check "$id keeps its file filter" 1 "$(hook "$SHIPPED" "$id" | grep -cE '^files: ')"
done

echo ""
if [[ "$fail" -eq 0 ]]; then
    echo "All pre-commit hook tests passed"
else
    echo "pre-commit hook tests FAILED"
fi
exit "$fail"
