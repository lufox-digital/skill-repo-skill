#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/check-before-push.sh — check-before-push.sh on fixture repositories.
#
# npm and uvx are stand-ins that log their arguments, so no case needs network.
# The last cases compare the commands with validate.yml: a pipeline that lints
# differently makes the script say "passed" for a red pull request.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SCRIPTS="$ROOT/skills/skill-repo/scripts"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

fail=0
check() { # check <name> <expected> <actual>
    if [ "$2" = "$3" ]; then
        echo "  ok   $1"
    else
        echo "  FAIL $1: expected '$2', got '$3'"
        fail=1
    fi
}

# The script beside stand-ins for its two siblings.
mkdir -p "$WORK/scripts" "$WORK/bin"
cp "$SCRIPTS/check-before-push.sh" "$WORK/scripts/"
for s in validate-skill.sh sync-plugin-manifest.sh; do
    # shellcheck disable=SC2016  # the stand-in expands them, not this script
    printf 'echo "%s $*" >>"%s"\nexit "${RC_%s:-0}"\n' "$s" "$WORK/log" "$(tr -d '-' <<<"${s%.sh}")" >"$WORK/scripts/$s"
done
# npm installs a stand-in for markdownlint-cli2 and says where it ran.
cat >"$WORK/bin/npm" <<STUB
#!/usr/bin/env bash
echo "\$PWD" >"$WORK/npm-cwd"
[ "\${RC_npm:-0}" = 0 ] || exit "\$RC_npm"
while [ "\$1" != --prefix ]; do shift; done
mkdir -p "\$2/node_modules/.bin"
cp "$WORK/mdlint" "\$2/node_modules/.bin/markdownlint-cli2"
STUB
cat >"$WORK/mdlint" <<STUB
#!/usr/bin/env bash
echo "markdownlint-cli2\$(printf ' [%s]' "\$@")" >>"$WORK/log"
[ -z "\${FIX:-}" ] || echo fixed >>README.md
while [ \$# -gt 0 ]; do [ "\$1" = --config ] && cp "\$2" "$WORK/config"; shift; done
exit "\${RC_mdlint:-0}"
STUB
cat >"$WORK/bin/uvx" <<STUB
#!/usr/bin/env bash
case "\$*" in *ruff*--version) exit "\${RC_ruffload:-0}" ;; *--version) exit "\${RC_tyload:-0}" ;; esac
echo "uvx \$* venv=\${VIRTUAL_ENV:-none} dotvenv=\$([ -e .venv ] && echo yes || echo no)" >>"$WORK/log"
[ -z "\${FIX:-}" ] || echo fixed >>a.py
case "\$*" in *" format "*) exit "\${RC_format:-0}" ;; *ruff*) exit "\${RC_ruff:-0}" ;; *) exit "\${RC_ty:-0}" ;; esac
STUB
chmod +x "$WORK/bin/npm" "$WORK/bin/uvx" "$WORK/mdlint"

repo="$WORK/repo"
git init -q "$repo"
mkdir -p "$repo/docs"
echo '# A' >"$repo/README.md"
echo '# B' >"$repo/docs/a b.md"
echo 'x = 1' >"$repo/a.py"
git -C "$repo" add .
echo '# new, not added yet' >"$repo/notes.md"
echo '# ignored by git' >"$repo/ignored.md"
printf '%s\n' ignored.md .venv >>"$repo/.git/info/exclude"
mkdir "$repo/.venv"
before=$(git -C "$repo" status --porcelain)

run() { # run [VAR=value...] -- [args]; sets OUT and RC
    local env=()
    while [ "$1" != "--" ]; do env+=("$1"); shift; done
    shift
    : >"$WORK/log"
    rm -f "$WORK/config"
    OUT=$(env PATH="$WORK/bin:$PATH" ${env[@]+"${env[@]}"} bash "$WORK/scripts/check-before-push.sh" "$@" 2>&1)
    RC=$?
}
logged() { grep -cF -- "$1" "$WORK/log"; }
says() { grep -cF -- "$1" <<<"$OUT"; }

run VIRTUAL_ENV=/some/venv -- "$repo"
check "clean repository: exit 0" 0 "$RC"
check "and it says so" 1 "$(says 'All checks passed.')"
check "every check ran" 6 "$(wc -l <"$WORK/log" | tr -d ' ')"
check "markdownlint gets each tracked file, also one with a space" 1 "$(logged '[:README.md] [:docs/a b.md]')"
check "and a new one that is not added yet" 1 "$(logged '[:notes.md]')"
check "and not one that git ignores" 0 "$(logged 'ignored.md')"
check "no venv of the caller and no .venv of the checkout counts" 3 "$(logged ' venv=none dotvenv=no')"
check "uncommitted files are named" 1 "$(says 'NOTE: the checkout has changes that are not committed')"
check "the checkout is unchanged" "$before" "$(git -C "$repo" status --porcelain)"

run FIX=1 -- "$repo"
check "a tool that repairs files does not reach the checkout" "# A x = 1" "$(cat "$repo/README.md" "$repo/a.py" | tr '\n' ' ' | sed 's/ $//')"

for rc in RC_validateskill RC_syncpluginmanifest RC_mdlint RC_ruff RC_format RC_ty; do
    run "$rc=1" -- "$repo"
    check "$rc=1: exit 1" 1 "$RC"
    check "$rc=1: one FINDINGS line" 1 "$(says 'FINDINGS:')"
    check "$rc=1: the other checks still ran" 6 "$(wc -l <"$WORK/log" | tr -d ' ')"
done

run RC_mdlint=127 RC_ruff=1 -- "$repo"
check "a tool that cannot start is no finding: exit 2" 2 "$RC"
check "it is named with its exit code" 1 "$(says 'DID NOT RUN: markdownlint (exit 127)')"
check "the findings are named too" 1 "$(says 'FINDINGS: ruff-check')"
check "and nothing says passed" 0 "$(says 'passed')"

run RC_ruffload=1 -- "$repo"
check "uvx that cannot load ruff: exit 2, not a finding" "2 1 0" "$RC $(says 'DID NOT RUN: ruff (uvx cannot load it)') $(says FINDINGS)"
run RC_tyload=1 -- "$repo"
check "uvx that cannot load ty: exit 2" "2 1" "$RC $(says 'DID NOT RUN: ty')"
run RC_npm=1 -- "$repo"
check "markdownlint that cannot be installed: exit 2" 2 "$RC"
check "and it is named" 1 "$(says 'DID NOT RUN: markdownlint (npm install failed)')"
check "npm never runs inside the checkout" no "$(grep -qF "$repo" "$WORK/npm-cwd" && echo yes || echo no)"

(cd "$repo" && touch .markdownlint.json)
run -- "$repo"
check "a configuration of the repository is used: no --config" 0 "$(logged '--config')"
rm "$repo/.markdownlint.json"

git init -q "$WORK/plain"
echo text >"$WORK/plain/a.txt"
git -C "$WORK/plain" add .
run -- "$WORK/plain"
check "no Markdown and no Python: only the two skill checks" 2 "$(wc -l <"$WORK/log" | tr -d ' ')"

git init -q "$WORK/umlaut"
echo 'x = 1' >"$WORK/umlaut/prüfen.py"
git -C "$WORK/umlaut" add .
git -C "$WORK/umlaut" -c user.name=t -c user.email=t@example.invalid commit -q -m init
run -- "$WORK/umlaut"
check "a Python file with an umlaut in its name is checked" 3 "$(logged 'uvx ')"
check "a clean checkout gets no note" 0 "$(says NOTE)"
git init -q "$WORK/quoted"
echo 'x = 1' >"$WORK/quoted/has\"quote.py"
echo '#Bad' >"$WORK/quoted/BAD.MD"
echo '# dash' >"$WORK/quoted/-dash.md"
run -- "$WORK/quoted"
check "a Python file with a quote in its name is checked" 3 "$(logged 'uvx ')"
check "so are .MD and a name that starts with a dash" 1 "$(logged '[:-dash.md] [:BAD.MD]')"

echo 'x = 1' >"$WORK/umlaut/new.py"; git -C "$WORK/umlaut" rm -q --cached prüfen.py; rm "$WORK/umlaut/prüfen.py"
echo '# New' >"$WORK/umlaut/new.md"
run -- "$WORK/umlaut"
check "new files that are not added yet are checked" "3 1" "$(logged 'uvx ') $(logged '[:new.md]')"

mkdir "$WORK/nogit"
run GIT_CEILING_DIRECTORIES="$WORK" -- "$WORK/nogit"
check "no git checkout: exit 2" 2 "$RC"
run -- ""
check "an empty name is not the current directory: exit 2" 2 "$RC"
run -- --fix
check "unknown option: exit 2" 2 "$RC"
run -- "$repo" "$repo"
check "two checkouts: exit 2" 2 "$RC"

# The same commands as the workflow.
workflow="$ROOT/.github/workflows/validate.yml"
commands() { grep -oE 'uvx --no-build (ruff|ty)@latest (check|format) .*' "$1" | sed 's/ --output-format github//' | sort; }
check "validate.yml holds the three Python commands" 3 "$(commands "$workflow" | wc -l | tr -d ' ')"
check "the Python commands are those of validate.yml" "$(commands "$workflow")" "$(commands "$SCRIPTS/check-before-push.sh")"
run -- "$repo"
check "the default Markdown configuration is that of validate.yml" \
    "$(grep -oE '\{"config":\{.*\}\}' "$workflow")" "$(cat "$WORK/config")"

if [ "$fail" -eq 0 ]; then echo "check-before-push: all passed"; else echo "check-before-push: FAILURES"; exit 1; fi
