#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# run-hook.sh — entry point of the hooks in .pre-commit-hooks.yaml.
#
# Runs one script of skills/skill-repo/scripts/ in its version on main, where
# validate.yml and eval-validate.yml take theirs from too. If that version
# cannot be loaded, for example offline, it runs the copy of the pinned rev.
# A consumer's rev therefore never has to be raised for a changed check.
#
# Usage: run-hook.sh <script name> [arguments for the script]
#
# Loads the file with curl, not with git: a commit hook inherits GIT_INDEX_FILE,
# and in a linked worktree GIT_DIR, so a git command here would work on the
# repository that is being committed.

set -u

name="$1"
shift
script="$(dirname "$0")/../skills/skill-repo/scripts/$name"
base="${SKILL_REPO_SCRIPTS_URL:-https://raw.githubusercontent.com/lufox-digital/skill-repo-skill/main/skills/skill-repo/scripts}"

if latest="$(mktemp)"; then
  trap 'rm -f "$latest"' EXIT
fi
# The first line is checked because a proxy can answer 200 with a text of its
# own, and "bash -n" accepts plain text.
if [ -n "$latest" ] &&
  curl -fsS --connect-timeout 2 --max-time 5 -o "$latest" "$base/$name" &&
  head -n 1 "$latest" | grep -q '^#!.*bash' && bash -n "$latest"; then
  script="$latest"
else
  echo "skill-repo-skill: could not load $name from main, running the copy of the pinned rev" >&2
fi

bash "$script" "$@"
