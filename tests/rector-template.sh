#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/rector-template.sh — scripts/check-rector-template.sh: how it judges a
# Rector run, and what it hands to Composer and Rector; and the last step of the
# rector-template.yml reusable: which copy of the script it starts.
#
# No network: a stand-in for composer on PATH "installs" a vendor/bin/rector that
# prints FAKE_OUTPUT and exits with FAKE_STATUS. The outputs are lines of Rector
# 2.9.8. SCRIPT and WORKFLOW may point at other copies.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${SCRIPT:-$ROOT/scripts/check-rector-template.sh}"
WORKFLOW="${WORKFLOW:-$ROOT/.github/workflows/rector-template.yml}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail=0
check() { # check <name> <expected> <actual>
    if [[ "$2" = "$3" ]]; then
        echo "  ok   $1"
    else
        echo "  FAIL $1: expected '$2', got '$3'"
        fail=1
    fi
}
has() { grep -qF -- "$1" "$2" && echo yes || echo no; }

mkdir "$WORK/bin" "$WORK/tmp"
cat >"$WORK/bin/composer" <<'STUB'
#!/usr/bin/env bash
echo "composer $*" >>"$STUB_WORK/calls"
case "$1" in
    require)
        [[ "$FAKE_COMPOSER" = ok ]] || exit 2
        mkdir -p vendor/bin
        cp "$STUB_WORK/rector" vendor/bin/rector
        ;;
    show) echo "rector/rector 9.8.7 stand-in" ;;
    *) exit 1 ;;
esac
STUB
cat >"$WORK/rector" <<'STUB'
#!/usr/bin/env bash
echo "rector $*" >>"$STUB_WORK/calls"
find . -path ./vendor -prune -o -type f -print | sort >"$STUB_WORK/files"
cp "$3" "$STUB_WORK/config"
printf '%s\n' "$FAKE_OUTPUT"
exit "$FAKE_STATUS"
STUB
chmod +x "$WORK/bin/composer" "$WORK/rector"
echo '<?php // the template' >"$WORK/template.php"

FAKE_COMPOSER=ok
run() { # run STATUS OUTPUT [arguments] — exit status of the script; its output in $WORK/out
    local status="$1" output="$2" rc=0
    shift 2
    [[ $# -gt 0 ]] || set -- "$WORK/template.php"
    : >"$WORK/calls"
    rm -f "$WORK/config"
    env PATH="$WORK/bin:$PATH" TMPDIR="$WORK/tmp" STUB_WORK="$WORK" FAKE_COMPOSER="$FAKE_COMPOSER" \
        FAKE_STATUS="$status" FAKE_OUTPUT="$output" bash "$SCRIPT" "$@" >"$WORK/out" 2>&1 || rc=$?
    echo "$rc"
}

ok=' [OK] Rector is done!'
check "exit code 0 is good" 0 "$(run 0 "$ok")"
check "exit code 2, proposed changes, is good" 0 "$(run 2 ' [OK] 1 file would have been changed (dry-run) by Rector')"
check "exit code 1 is bad" 1 "$(run 1 "$ok")"
check "the exit code is named" yes "$(has 'BAD: exit code 1' "$WORK/out")"
check "exit code 255 is bad" 1 "$(run 255 "$ok")"

constant='Undefined constant Rector\Set\ValueObject\SetList::STRICT_BOOLEANS'
check "a removed set, as Rector reports it, is bad" 1 "$(run 1 " [ERROR] $constant")"
for code in 0 2; do
    check "[ERROR] with exit code $code is bad" 1 "$(run "$code" ' [ERROR] Could not process a file')"
    check "Undefined constant with exit code $code is bad" 1 "$(run "$code" "PHP Fatal error:  Uncaught Error: $constant")"
done

level=' [WARNING] The "LevelSetList::UP_TO_PHP_*" sets are deprecated and no longer contain any rules. Remove them from your config and use "withPhpSets()" or "withPhpLevel()" instead.'
check "deprecated level sets with exit code 0 are bad" 1 "$(run 0 "$level")"
check "deprecated level sets with exit code 2 are bad" 1 "$(run 2 "$level")"
check "a deprecated set for one PHP version is bad" 1 \
    "$(run 0 ' [WARNING] The per-version PHP set "/app/vendor/rector/rector/config/set/php82.php" is deprecated and no longer contains any rules. Remove it from your config')"
check "the deprecated naming set is bad" 1 \
    "$(run 0 ' [WARNING] The "naming" prepared set is deprecated, as it often causes conflicting variable and param names and removes context.')"
check "a deprecated argument for a set is bad" 1 \
    "$(run 0 ' [WARNING] The "->withPreparedSets(earlyReturn: true)" argument is deprecated and no longer applied.')"
check "a deprecated rule in withSkip() is good" 0 \
    "$(run 0 ' [WARNING] Skipped rule "Rector\CodingStyle\Rector\Catch_\CatchExceptionNameMatchingTypeRector" is deprecated')"

run 0 "$ok" >/dev/null
check "the output of Rector is printed" yes "$(has "$ok" "$WORK/out")"
check "the installed versions are printed" yes "$(has 'rector/rector 9.8.7' "$WORK/out")"
check "the default packages are installed without a version" yes \
    "$(grep -qE '^composer require --dev .*-- rector/rector ssch/typo3-rector$' "$WORK/calls" && echo yes || echo no)"
check "Rector makes a dry run with the default place" \
    "rector process --config rector.php --dry-run --no-progress-bar" "$(grep '^rector ' "$WORK/calls")"
check "Rector reads the template" "$(cat "$WORK/template.php")" "$(cat "$WORK/config")"
check "the project has every path that a template names" \
    "./Classes/Example.php ./Configuration/Icons.php ./Tests/ExampleTest.php ./composer.json ./ext_emconf.php ./ext_localconf.php ./phpstan.neon ./rector.php ./src/Example.php" \
    "$(LC_ALL=C sort "$WORK/files" | paste -sd' ')"
check "nothing is left in the temporary directory" "" "$(ls -A "$WORK/tmp")"

run 0 "$ok" "$WORK/template.php" Build/rector/rector.php rector/rector >/dev/null
check "the given place is used" \
    "rector process --config Build/rector/rector.php --dry-run --no-progress-bar" "$(grep '^rector ' "$WORK/calls")"
check "Rector reads the template at the given place" "$(cat "$WORK/template.php")" "$(cat "$WORK/config")"
check "only the given package is installed" yes \
    "$(grep -qE '^composer require --dev .*-- rector/rector$' "$WORK/calls" && echo yes || echo no)"

check "a missing template is a wrong call" 2 "$(run 0 "$ok" "$WORK/missing.php")"
check "a missing template is named" yes "$(has "template not found: $WORK/missing.php" "$WORK/out")"
check "a missing template starts neither Composer nor Rector" "" "$(cat "$WORK/calls")"
FAKE_COMPOSER=broken
check "a failed installation is bad" 1 "$(run 0 "$ok")"
check "a failed installation ends before the run of Rector" "yes no" \
    "$(has 'BAD: Composer could not install' "$WORK/out") $(has '=== rector process' "$WORK/out")"

# The step of the workflow, started as GitHub does it, with a stand-in for each
# copy of the script.
STEP="$(python3 - "$WORKFLOW" <<'PY'
import re, sys, textwrap

text = open(sys.argv[1]).read()
match = re.search(r"- name: Run the template with the newest Rector\n.*?run: \|\n((?: {10}.*\n)+)", text, re.DOTALL)
print(textwrap.dedent(match.group(1)) if match else "exit 9")
PY
)"
check "no expression stands in the shell text" 0 "$(grep -c '[$]{{' <<<"$STEP")"
mkdir -p "$WORK/repo/scripts" "$WORK/repo/.skill-repo-tools/scripts"
printf 'printf "own copy|%%s|%%s|%%s" "$@"\n' >"$WORK/repo/scripts/check-rector-template.sh"
printf 'printf "copy from main|%%s|%%s|%%s" "$@"\n' >"$WORK/repo/.skill-repo-tools/scripts/check-rector-template.sh"
step() { # step REPOSITORY TEMPLATE — what the step prints
    (cd "$WORK/repo" && env GITHUB_REPOSITORY="$1" TEMPLATE="$2" TARGET=rector.php PACKAGES='a/b c/d' \
        bash --noprofile --norc -eo pipefail -c "$STEP")
}
check "this repository runs its own copy" "own copy|t.php|rector.php|a/b c/d" "$(step lufox-digital/skill-repo-skill t.php)"
check "another repository runs the copy from main" "copy from main|t.php|rector.php|a/b c/d" "$(step lufox-digital/typo3-testing-skill t.php)"
# shellcheck disable=SC2016  # the text must reach the script unexpanded
check "an input is not run as shell text" 'copy from main|$(echo x); y|rector.php|a/b c/d' "$(step someone/fork '$(echo x); y')"

if [[ "$fail" -ne 0 ]]; then
    echo "Some rector-template tests FAILED"
    exit 1
fi
echo "All rector-template tests passed"
