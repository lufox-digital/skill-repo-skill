#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# check-before-push.sh — run the text and format checks of validate.yml on the
# files of a checkout before you push, each tool in its newest release.
#
# Usage: check-before-push.sh [REPO]
#
# REPO is the checkout, by default the current directory. The checks:
#   validate-skill.sh and sync-plugin-manifest.sh --check, the copies beside
#   this script; markdownlint-cli2 on every Markdown file (the workflow
#   reads those in the root directory and those that the configuration names);
#   ruff check, ruff format --check and ty, when Python files are there.
# All of them run, also after one failed. No file of the checkout changes.
#
# The hooks of .pre-commit-config.yaml pin their tools, and the workflow runs
# ruff and ty in their newest release: a commit that passes the hooks can still
# turn the pipeline red. markdownlint can be newer here than in the workflow.
# The other steps of validate.yml, ShellCheck, yamllint and actionlint among
# them, run only in the workflow and partly in those hooks.
#
# It reads the files as they are. With changes that are not committed it says so:
# what you push is then something else.
#
# Needs python3, npm and, with Python files, uvx, and downloads the tools.
# Run it on your own checkout only: a markdownlint configuration can load code
# from the repository, here as in the workflow.
#
# Exit codes: 0 = every check passed, 1 = a check has findings, 2 = a check
# could not run, or a wrong call. 2 is no pass: fix the cause and run it again.

set -uo pipefail

case "${1:-}" in
  -h|--help) sed -n '5,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
  -*) echo "ERROR: unknown option $1" >&2; exit 2 ;;
  *) ;;
esac
[[ $# -le 1 ]] || { echo "ERROR: one checkout at a time, got $#" >&2; exit 2; }
# An empty variable must not check the current directory instead.
[[ $# -eq 0 || -n "$1" ]] || { echo "ERROR: the name of the checkout is empty" >&2; exit 2; }
command -v python3 >/dev/null || { echo "ERROR: python3 is missing, the checks of the skill need it" >&2; exit 2; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
cd "${1:-.}" || exit 2
REPO="$PWD"
WORK="$(mktemp -d)" || exit 2
trap 'rm -rf "$WORK"' EXIT
# An empty list of files must mean "none", never "git did not answer".
# New files count before "git add" too, files that git ignores do not.
if ! git ls-files --cached --others --exclude-standard -z >"$WORK/list" 2>"$WORK/error"; then
  echo "ERROR: $PWD is no git checkout: $(cat "$WORK/error")" >&2
  exit 2
fi
markdown=()
python=""
: >"$WORK/present"
while IFS= read -r -d '' f; do
  # A file that is deleted but not yet committed is still in the list.
  [[ -f "$f" || -L "$f" ]] || continue
  printf './%s\0' "$f" >>"$WORK/present"
  # ":" in front: markdownlint-cli2 then takes the name as it is, not as a glob.
  case "$f" in
    *.[Mm][Dd]|*.[Mm][Aa][Rr][Kk][Dd][Oo][Ww][Nn]) markdown+=(":$f") ;;
    *.py) python=1 ;;
  esac
done <"$WORK/list"
# The linters run on a copy: "fix = true" in a configuration would change the
# files of the checkout, and a .venv there would answer for a missing import.
mkdir "$WORK/copy" || exit 2
if [[ -s "$WORK/present" ]] && ! tar --null -T "$WORK/present" -cf - | tar -xf - -C "$WORK/copy"; then
  echo "ERROR: the files of $PWD cannot be copied" >&2
  exit 2
fi

findings=""
broken=""
# run NAME COMMAND... — 1 is a finding for every tool here; any other failure
# (2 of ruff, ty and markdownlint, 127 of the shell) means that it did not check.
run() {
  local name="$1" rc=0
  shift
  echo "=== $name"
  "$@" || rc=$?
  case "$rc" in
    0) ;;
    1) findings+=" $name," ;;
    *) broken+=" $name (exit $rc)," ;;
  esac
}

run validate-skill bash "$HERE/validate-skill.sh" .
run plugin-manifest bash "$HERE/sync-plugin-manifest.sh" --check

cd "$WORK/copy" || exit 2
if ((${#markdown[@]})); then
  config=()
  # The same default as the step "Markdown lint defaults" of validate.yml.
  if [[ ! -f .markdownlint-cli2.jsonc && ! -f .markdownlint-cli2.yaml && ! -f .markdownlint.jsonc && ! -f .markdownlint.json ]]; then
    echo '{"config":{"MD013":false,"MD024":false,"MD033":false,"MD036":false,"MD040":false,"MD041":false,"MD060":false}}' >"$WORK/.markdownlint-cli2.jsonc"
    config=(--config "$WORK/.markdownlint-cli2.jsonc")
  fi
  # Installed in a directory of its own: inside the copy, npx takes the
  # registry from its .npmrc and the program from its node_modules.
  if (cd "$WORK" && npm install --prefix "$WORK" --ignore-scripts --no-audit --no-fund --silent markdownlint-cli2@latest >&2); then
    run markdownlint "$WORK/node_modules/.bin/markdownlint-cli2" ${config[@]+"${config[@]}"} --no-globs "${markdown[@]}"
  else
    broken+=" markdownlint (npm install failed),"
  fi
fi

if [[ -n "$python" ]]; then
  unset VIRTUAL_ENV CONDA_PREFIX
  # uvx ends with 1 when it cannot load a tool, and 1 is a finding of the tool.
  if uvx --no-build ruff@latest --version >/dev/null; then
    run ruff-check uvx --no-build ruff@latest check --extend-exclude .skill-repo-tools .
    run ruff-format uvx --no-build ruff@latest format --check --extend-exclude .skill-repo-tools .
  else
    broken+=" ruff (uvx cannot load it),"
  fi
  if uvx --no-build ty@latest --version >/dev/null; then
    run ty uvx --no-build ty@latest check --exclude .skill-repo-tools .
  else
    broken+=" ty (uvx cannot load it),"
  fi
fi
cd "$REPO" || exit 2

[[ -z "$(git status --porcelain 2>&1)" ]] \
  || echo "NOTE: the checkout has changes that are not committed. This checked the files, not the commits." >&2
[[ -z "$findings" ]] || echo "FINDINGS:${findings%,}" >&2
if [[ -n "$broken" ]]; then
  echo "DID NOT RUN:${broken%,}" >&2
  exit 2
fi
[[ -z "$findings" ]] || exit 1
echo "All checks passed."
