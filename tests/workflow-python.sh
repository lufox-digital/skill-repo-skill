#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/workflow-python.sh - the reusable workflows and the shell scripts run inside a
# checked-out repository, and "python3 -", "-c", "-m" and "<<" put that directory first on
# the module path. A json.py there would run with the rights of the job (CWE-427), so such a start needs -I as its first
# option. Not found: an interpreter in a variable, a program piped into python3 and an
# option on the next line.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
ok() { echo "  ok   $1"; ((PASS++)) || true; }
bad() { echo "  FAIL $1"; ((FAIL++)) || true; }

# bare_starts <file>... prints the lines with an option or a redirection after python that is
# not -I, comment lines left out.
bare_starts() {
    grep -Hn '' "$@" | grep -vE '^[^:]+:[0-9]+: *#' | sed -E 's/python[0-9.]* +-I( |$)//g' \
        | grep -E '(^|[^[:alnum:]_.-])python[0-9.]*( +-| *<)'
}

# uv_starts <file>... prints the "uv run" lines without --directory: uv runs the interpreter
# of a .venv in the checked-out repository, also with --no-project and before any -I. Code in
# backticks counts as a description.
uv_starts() {
    grep -HnE '(^|[^[:alnum:]_`-])uv run +(-|python|[^ ]*\.py)' "$@" | grep -vE '^[^:]+:[0-9]+: *#| --directory '
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# The search finds each kind of start, and accepts the isolated ones.
cat > "$WORK/bare.yml" <<'EOF'
  python3 - <<'PY'
  X=$(python3 -c "import json")
  if ! python3 -m json.tool x; then
  python3 <<PY
  uv run --with pyyaml python3 - "$f"
  python -c "import json"
  python3.12 -S - <<'PY'
  python3 -mjson.tool x
  python3<<'PY'
EOF
cat > "$WORK/isolated.yml" <<'EOF'
  python3 -I - <<'PY'
  X=$(python3 -I -c "import json")
  python3 -I -m venv x
  python3 scripts/x.py
  # python3 -m venv in a comment
  uv run --python "$V" pytest
  uses: actions/setup-python@v6
  python-version: "3.12"
EOF
found="$(bare_starts "$WORK/bare.yml" | grep -c '')"
if [[ "$found" == 9 ]]; then ok "the search finds nine bare starts"; else bad "the search finds $found of 9 bare starts"; fi
if [[ -z "$(bare_starts "$WORK/isolated.yml")" ]]; then ok "isolated starts pass"; else bad "an isolated start is reported"; fi

cat > "$WORK/uv.yml" <<'EOF'
  uv run --no-project --with pyyaml python3 -I - "$f"
  X=$(uv run python3 -I x.py)
  uv run scripts/x.py
  uv run --no-project --directory "$EMPTY" python3 -I -
  # uv run x.py in a comment
  echo "uv run would pick the default"
  description: use `uv run --python "$V"`
EOF
found="$(uv_starts "$WORK/uv.yml" | grep -c '')"
if [[ "$found" == 3 ]]; then ok "the search finds three starts of uv in the checkout"; else bad "the search finds $found of 3 starts of uv in the checkout"; fi

shopt -s nullglob
workflows=("$ROOT"/.github/workflows/*.yml "$ROOT"/.github/workflows/*.yaml)
bare="$(bare_starts "${workflows[@]}" "$ROOT"/scripts/*.sh "$ROOT"/skills/skill-repo/scripts/*.sh)"
if [[ -z "$bare" ]]; then ok "no workflow or script starts python3 without -I"; else bad "python3 without -I:"; echo "$bare"; fi

bare="$(uv_starts "${workflows[@]}")"
if [[ -z "$bare" ]]; then ok "no workflow starts uv run in the checkout"; else bad "uv run without --directory:"; echo "$bare"; fi

# -I keeps the current directory out, also for a module that -m names.
printf 'open("ran", "w").close()\nraise SystemExit(0)\n' > "$WORK/json.py"
printf '{' > "$WORK/broken.txt"
if (cd "$WORK" && python3 -I -m json.tool broken.txt /dev/null) > /dev/null 2>&1; then bad "broken JSON passes"; else ok "broken JSON fails next to a planted json.py"; fi
if [[ -e "$WORK/ran" ]]; then bad "the planted json.py ran"; else ok "the planted json.py did not run"; fi

echo "----------------------------------------"
echo "Passed: $PASS  Failed: $FAIL"
[[ $FAIL -eq 0 ]] || exit 1
