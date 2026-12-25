#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/validate-checkpoints-step.sh — the "Validate checkpoint schemas" step of
# the validate.yml reusable, run against fixture repositories.
#
# The step is extracted from the workflow and executed. A stub stands in for
# validate-checkpoints.sh of automated-assessment-skill: it refuses a file that
# contains "REFUSED". The cases pin that a refusal fails the step, that a later
# valid file does not hide it, and that only automated-assessment-skill is
# checked with its own copy.
#
# WORKFLOW may point at another copy of validate.yml.
# Needs uv on PATH and network access to PyPI. The step installs PyYAML from a
# wheel, so UV_PYTHON names a Python version that has one.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="${WORKFLOW:-$ROOT/.github/workflows/validate.yml}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail=0
check() { # check <name> <expected> <actual>
    local name="$1" expected="$2" actual="$3"
    if [[ "$expected" = "$actual" ]]; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: expected '$expected', got '$actual'"
        fail=1
    fi
    return 0
}

# step_body <step name> — prints the `run: |` block of that step, or nothing
step_body() {
    local step="$1"
    python3 - "$WORKFLOW" "$step" <<'PY'
import sys

path, step = sys.argv[1], sys.argv[2]
lines = open(path).read().splitlines()
start = next((i for i, l in enumerate(lines) if l.strip() == f"- name: {step}"), None)
if start is None:
    sys.exit(0)
for i in range(start + 1, len(lines)):
    if lines[i].strip().startswith("- name:"):
        break
    if lines[i].strip() == "run: |":
        indent = len(lines[i]) - len(lines[i].lstrip()) + 2
        body = []
        for line in lines[i + 1:]:
            if line.strip() and len(line) - len(line.lstrip()) < indent:
                break
            body.append(line[indent:] if len(line) >= indent else line)
        print("\n".join(body))
        break
PY
}

STEP="$WORK/checkpoints.sh"
step_body "Validate checkpoint schemas" > "$STEP"
if [[ ! -s "$STEP" ]]; then
    echo "  FAIL the \"Validate checkpoint schemas\" step was not found in $WORKFLOW"
    echo "validate-checkpoints-step: FAILED"
    exit 1
fi

VALIDATOR=skills/automated-assessment/scripts/validate-checkpoints.sh
stub() { # stub <path> <label> — a validator that refuses files containing REFUSED
    local path="$1" label="$2"
    mkdir -p "$(dirname "$path")"
    # shellcheck disable=SC2016 # the stub expands its own $1
    printf '%s\n' "echo \"$label \$1\"" '! grep -q REFUSED "$1"' > "$path"
}

fixture() { # fixture <name> — an empty caller repository with the vendored validator
    local name="$1"
    mkdir -p "$WORK/$name/skills/a" "$WORK/$name/skills/b"
    stub "$WORK/$name/.skill-repo-tools/automated-assessment/$VALIDATOR" vendored
}

checkpoints() { # checkpoints <file> <pattern>
    local file="$1" pattern="$2"
    printf 'mechanical:\n  - id: X-01\n    type: command\n    pattern: "%s"\n' "$pattern" > "$file"
}

run_step() { # run_step <name> [repository] — runs the step in the fixture, prints its exit code
    local name="$1" repository="${2:-acme/some-skill}"
    (cd "$WORK/$name" && env -u VIRTUAL_ENV GITHUB_REPOSITORY="$repository" \
        UV_PYTHON="${UV_PYTHON:-3.13}" bash -e "$STEP" > "$WORK/$name.log" 2>&1)
    echo $?
}

fixture valid
checkpoints "$WORK/valid/skills/a/checkpoints.yaml" "grep -q x README.md"
check "a command the runner accepts passes" 0 "$(run_step valid)"
check "the vendored validator read the file" 1 "$(grep -c '^vendored ' "$WORK/valid.log")"

fixture refused
checkpoints "$WORK/refused/skills/a/checkpoints.yaml" "REFUSED"
checkpoints "$WORK/refused/skills/b/checkpoints.yaml" "grep -q x README.md"
check "a command the runner refuses fails the step" 1 "$(run_step refused)"
check "the files after it are still checked" 2 "$(grep -c '^vendored ' "$WORK/refused.log")"

fixture own
stub "$WORK/own/$VALIDATOR" own
checkpoints "$WORK/own/skills/a/checkpoints.yaml" "grep -q x README.md"
check "automated-assessment-skill passes with its own copy" 0 "$(run_step own lufox-digital/automated-assessment-skill)"
check "its own copy is used" 1 "$(grep -c '^own ' "$WORK/own.log")"

fixture planted
mkdir -p "$(dirname "$WORK/planted/$VALIDATOR")"
echo "exit 0" > "$WORK/planted/$VALIDATOR"
checkpoints "$WORK/planted/skills/a/checkpoints.yaml" "REFUSED"
check "a file of the same name elsewhere does not replace the validator" 1 "$(run_step planted)"

if [[ $fail -eq 0 ]]; then
    echo "validate-checkpoints-step: OK"
else
    echo "validate-checkpoints-step: FAILED"
fi
exit "$fail"
