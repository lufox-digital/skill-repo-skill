#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/validate-skill.sh — smoke tests for the description-scalar parsing in
# skills/skill-repo/scripts/validate-skill.sh (regression cover for issue #119:
# single-quoted and block scalars were wrongly rejected).
#
# Runs each fixture through BOTH code paths of the validator:
#   - fallback : stdlib-only path, forced by shimming `import yaml` to fail
#   - yaml     : PyYAML-authoritative path (uses uv --with pyyaml if the system
#                python3 cannot import yaml; skipped with a notice if neither
#                a yaml-capable python3 nor uv is available)
#
# Asserts on the validator's description verdict line, not its overall exit code
# (the minimal fixtures intentionally lack composer.json/README so the validator
# always exits non-zero on unrelated checks).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
VALIDATOR="$REPO_ROOT/skills/skill-repo/scripts/validate-skill.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# A Git hook exports GIT_DIR; the fixtures would then write to the caller's
# repository, and the validator would read its origin.
while read -r var; do unset "$var"; done < <(git rev-parse --local-env-vars)

# The validator starts an installed `claude`. This stub accepts every plugin, so
# the verdicts do not depend on what the machine has.
mkdir -p "$TMP/_claude"
printf '%s\n' '#!/bin/sh' "echo '{\"success\": true, \"manifest\": {\"errors\": [], \"warnings\": []}, \"contents\": []}'" > "$TMP/_claude/claude"
chmod +x "$TMP/_claude/claude"
export PATH="$TMP/_claude:$PATH"

# yaml-disabling shim: a python3 that comes first on PATH and starts the real one with
# -S, so no installed package is found and the stdlib fallback runs. PYTHONPATH cannot do
# that, because the validator starts Python isolated (-I).
SHIM="$TMP/_noyaml"
mkdir -p "$SHIM"
printf '#!/bin/sh\nexec "%s" -S "$@"\n' "$(command -v python3)" > "$SHIM/python3"
chmod +x "$SHIM/python3"
if "$SHIM/python3" -I -c 'import yaml' > /dev/null 2>&1; then
    echo "the shim does not disable PyYAML"; exit 1
fi

# Determine a yaml-capable runner for the authoritative path.
YAML_RUNNER=()
if python3 -I -c 'import yaml' >/dev/null 2>&1; then
    YAML_RUNNER=(env)
elif command -v uv >/dev/null 2>&1 && uv run --no-build --with 'pyyaml==6.0.3' python3 -I -c 'import yaml' >/dev/null 2>&1; then
    YAML_RUNNER=(uv run --no-build --with 'pyyaml==6.0.3')
fi

PASS=0
FAIL=0
# Every per-skill message is prefixed with the file it is about, so the
# assertion matches from the word after the path onwards.
ACCEPT_LINE="description starts with 'Use when'"

# fixture <name> <raw-content> -> echoes the created dir path
fixture() {
    local name="$1" content="$2" dir
    dir="$TMP/fx_$name"
    rm -rf "$dir"
    mkdir -p "$dir"
    printf '%b' "$content" > "$dir/SKILL.md"
    printf '%s' "$dir"
    return 0
}

# run_validator <fallback|yaml> <dir>; FAKE_BIN names a directory with a python3 that comes before the shim
run_validator() {
    local path="$1" dir="$2"
    case "$path" in
        fallback) PATH="${FAKE_BIN:+$FAKE_BIN:}$SHIM:$PATH" bash "$VALIDATOR" "$dir" 2>&1 ;;
        yaml)     "${YAML_RUNNER[@]}" bash "$VALIDATOR" "$dir" 2>&1 ;;
        *)        echo "unknown path: $path" >&2; return 2 ;;
    esac
    return 0
}

# assert <accept|reject> <path> <dir> <label>
assert() {
    local want="$1" path="$2" dir="$3" label="$4" out
    out="$(run_validator "$path" "$dir")"
    case "$want" in
        accept)
            if grep -qF "$ACCEPT_LINE" <<<"$out"; then ((PASS++)); else
                echo "  FAIL [$path] $label: expected ACCEPT, was rejected"; ((FAIL++)); fi ;;
        reject)
            if grep -qF "$ACCEPT_LINE" <<<"$out"; then
                echo "  FAIL [$path] $label: expected REJECT, was accepted"; ((FAIL++)); else ((PASS++)); fi ;;
        *)  echo "  FAIL [$path] $label: unknown expectation '$want'"; ((FAIL++)) ;;
    esac
    return 0
}

# Fixtures are keyed by name to avoid packing YAML (which contains '|', '>', ':')
# into a delimited string. content_for echoes the raw SKILL.md body for a name;
# CASES lists "name want" pairs with the expected verdict (same on both paths).
hdr='---\nname: t\n'
content_for() {
    local name="$1"
    case "$name" in
        plain)          printf '%s' "${hdr}description: Use when doing X\n---\n# T\n" ;;
        dquote)         printf '%s' "${hdr}description: \"Use when doing X\"\n---\n# T\n" ;;
        squote)         printf '%s' "${hdr}description: 'Use when doing X'\n---\n# T\n" ;;
        block_fold)     printf '%s' "${hdr}description: >-\n  Use when doing X\n  across lines\n---\n# T\n" ;;
        block_literal)  printf '%s' "${hdr}description: |\n  Use when doing X\n---\n# T\n" ;;
        dquote_comment) printf '%s' "${hdr}description: \"Use when doing X\"   # a comment\n---\n# T\n" ;;
        plain_comment)  printf '%s' "${hdr}description: Use when doing X  # c\n---\n# T\n" ;;
        empty_block)    printf '%s' "${hdr}description: |\nlicense: Use when fake\n---\n# T\n" ;;
        wrong_prefix)   printf '%s' "${hdr}description: 'Helps with X'\n---\n# T\n" ;;
        invalid_yaml)   printf '%s' "${hdr}description: \"Use when unterminated\n---\n# T\n" ;;
        *)              echo "unknown fixture: $name" >&2; return 2 ;;
    esac
    return 0
}
declare -a CASES=(
    "plain accept"
    "dquote accept"
    "squote accept"
    "block_fold accept"
    "block_literal accept"
    "dquote_comment accept"
    "plain_comment accept"
    "empty_block reject"
    "wrong_prefix reject"
    "invalid_yaml reject"
)

echo "== Fallback path (stdlib only, yaml shimmed out) =="
for c in "${CASES[@]}"; do
    read -r name want <<<"$c"
    assert "$want" fallback "$(fixture "$name" "$(content_for "$name")")" "$name"
done

if [[ ${#YAML_RUNNER[@]} -gt 0 ]]; then
    echo "== PyYAML-authoritative path (${YAML_RUNNER[*]}) =="
    for c in "${CASES[@]}"; do
        read -r name want <<<"$c"
        assert "$want" yaml "$(fixture "$name" "$(content_for "$name")")" "$name"
    done

    # #2: invalid YAML must be reported as such, not as a content error.
    out="$(run_validator yaml "$(fixture invalid_yaml2 "$(content_for invalid_yaml)")")"
    if grep -qF "frontmatter is not valid YAML" <<<"$out"; then ((PASS++)); else
        echo "  FAIL [yaml] invalid_yaml: expected 'not valid YAML' diagnostic"; ((FAIL++)); fi
else
    echo "== PyYAML-authoritative path: SKIPPED (no yaml-capable python3 or uv) =="
fi

# #214: a repo shipping several skills must have every one of them validated.
# Before this, discovery stopped at the first skills/*/SKILL.md, so a defect in
# any later skill was invisible — matrix-skill carried a 1348-word SKILL.md
# under a green "Skill Validation" for as long as the repo existed. The second
# skill here is the one that is broken, so the check fails if discovery ever
# goes back to first-match-wins.
echo "== Multi-skill discovery (#214) =="
multi="$TMP/fx_multi"
rm -rf "$multi"
mkdir -p "$multi/skills/aaa-good" "$multi/skills/zzz-broken" "$multi/skills/zzz-long"
printf '%b' "${hdr}description: Use when doing X\n---\n# Good\n" > "$multi/skills/aaa-good/SKILL.md"
printf '%b' "${hdr}description: 'Helps with X'\n---\n# Broken\n" > "$multi/skills/zzz-broken/SKILL.md"
# Over the 500-LINE cap, in a skill that is not the first alphabetically.
# Was 520 words on one line until the budget was corrected: the spec says
# "Keep your main SKILL.md under 500 lines", and a word count over the whole
# file is a different, much tighter rule that also charged the frontmatter to
# the body. The point of this fixture is unchanged -- a violation in a LATER
# skill must still be reported -- only the metric it violates.
{
    printf '%b' "${hdr}description: Use when doing Y\n---\n# Long\n"
    for _ in $(seq 1 520); do printf 'line\n'; done
} > "$multi/skills/zzz-long/SKILL.md"
multi_out="$(run_validator fallback "$multi")"

if grep -qF "skills/aaa-good/SKILL.md description starts with 'Use when'" <<<"$multi_out"; then ((PASS++)); else
    echo "  FAIL [multi] first skill not validated"; ((FAIL++)); fi
if grep -qF "skills/zzz-broken/SKILL.md description must start with 'Use when'" <<<"$multi_out"; then ((PASS++)); else
    echo "  FAIL [multi] a later skill's bad description was not reported"; ((FAIL++)); fi
if grep -qE "skills/zzz-long/SKILL.md body is [0-9]+ lines \(spec recommends under 500\)" <<<"$multi_out"; then ((PASS++)); else
    echo "  FAIL [multi] a later skill's body size was not reported"; ((FAIL++)); fi
# Discovery itself, independent of any single verdict: all three are reported.
# (Not asserted on the exit code — these fixtures lack composer.json and README,
# so the run exits non-zero either way and the assertion could not fail.)
found_count="$(grep -cF 'SKILL.md found:' <<<"$multi_out")"
if [[ "$found_count" -eq 3 ]]; then ((PASS++)); else
    echo "  FAIL [multi] expected 3 discovered skills, got $found_count"; ((FAIL++)); fi

# Dangling references: a skill-relative path named in SKILL.md must exist under
# the skill directory (retro-skill#19 shipped scripts/ and references/ outside
# it, so every path was dead on a faithful install). The present file must not
# be reported, the missing ones must -- including the ${CLAUDE_SKILL_DIR} form.
# Globs and placeholders are not paths and must stay silent. Markdown link
# targets count as names too, and a link's #anchor is not part of the path.
echo "== Dangling references =="
dang="$TMP/fx_dangling"
rm -rf "$dang"
mkdir -p "$dang/skills/d/references" "$dang/skills/d/scripts"
printf '# present\n' > "$dang/skills/d/references/present.md"
printf '#!/bin/sh\n' > "$dang/skills/d/scripts/present.sh"
chmod +x "$dang/skills/d/scripts/present.sh"
{
    printf '%b' "${hdr}description: Use when doing X\n---\n# D\n"
    printf 'Read \x60references/present.md\x60 and \x60references/missing.md\x60.\n'
    printf '%s\n' "Run \`scripts/present.sh\` or \`\${CLAUDE_SKILL_DIR}/scripts/missing.sh\`;"
    printf 'never \x60references/*.md\x60 wholesale, nor \x60references/<topic>.md\x60.\n'
    printf 'Project files live under \x60assets/\x60 (a bare directory, not a file).\n'
    printf 'See [here](references/present.md#anchor) and [gone](references/linked.md).\n'
    printf 'Angle-wrapped targets are links too: [w](<references/wrapped.md>).\n'
} > "$dang/skills/d/SKILL.md"
dang_out="$(run_validator fallback "$dang")"
dang_line="$(grep -F 'names path(s) that do not exist' <<<"$dang_out" || true)"
if [[ -n "$dang_line" ]]; then ((PASS++)); else
    echo "  FAIL [dangling] missing paths were not reported"; ((FAIL++)); fi
for want in references/missing.md scripts/missing.sh references/linked.md references/wrapped.md; do
    if grep -qF " $want" <<<"$dang_line"; then ((PASS++)); else
        echo "  FAIL [dangling] $want not named in: $dang_line"; ((FAIL++)); fi
done
for absent in present.md present.sh 'references/*.md' 'references/<topic>.md' 'assets/'; do
    if grep -qF "$absent" <<<"$dang_line"; then
        echo "  FAIL [dangling] $absent wrongly reported"; ((FAIL++)); else ((PASS++)); fi
done

# A shared reference can resolve in the source tree and disappear when only
# the skill directory is installed. Validate the unpacked directory as well.
echo "== Shared references after standalone installation =="
shared="$TMP/fx_shared"
mkdir -p "$shared/skills/d" "$shared/references" "$TMP/installed/d"
printf '# shared\n' > "$shared/references/shared.md"
printf '%b' "${hdr}description: Use when doing X\n---\n# D\n" > "$shared/skills/d/SKILL.md"
printf 'Read [the shared rule](../../references/shared.md).\n' >> "$shared/skills/d/SKILL.md"
shared_out="$(run_validator fallback "$shared")"
if grep -qF 'names path(s) that do not exist' <<<"$shared_out"; then
    echo "  FAIL [shared] existing source reference was rejected"; ((FAIL++)); else ((PASS++)); fi
cp "$shared/skills/d/SKILL.md" "$TMP/installed/d/SKILL.md"
installed_out="$(run_validator fallback "$TMP/installed/d")"
if grep -qE 'names path\(s\) that do not exist.*\.\./\.\./references/shared\.md' <<<"$installed_out"; then
    ((PASS++))
else
    echo "  FAIL [shared] standalone install silently lost shared.md"; ((FAIL++))
fi

# --- allowed-tools: interpreter-wide rule in a skill that ships scripts (#271)
# Warns only when both hold. A skill without scripts/ keeps its interpreter
# rule without comment, and a converted rule must stay silent -- otherwise the
# warning would fire across a fleet that has already done the work.
at_case() { # at_case <allowed-tools line> <with-scripts:yes|no> <expect:warn|quiet> <label>
    local line="$1" with_scripts="$2" expect="$3" label="$4" dir out hit
    dir="$(mktemp -d)"; mkdir -p "$dir/skills/d"
    [[ "$with_scripts" == yes ]] && { mkdir -p "$dir/skills/d/scripts"; printf '#!/usr/bin/env bash\necho hi\n' > "$dir/skills/d/scripts/x.sh"; }
    printf '{"name":"d","version":"1.0.0"}\n' > "$dir/plugin.json"
    {
        printf -- '---\n'
        printf 'name: d\n'
        printf 'description: "Use when exercising the allowed-tools check."\n'
        printf '%s\n' "$line"
        printf -- '---\n\n# D\n'
    } > "$dir/skills/d/SKILL.md"
    out="$(run_validator fallback "$dir")"
    hit="$(grep -cF 'allowed-tools grants an interpreter' <<<"$out" || true)"
    rm -rf "$dir"
    if [[ "$expect" == warn && "$hit" -ge 1 ]] || [[ "$expect" == quiet && "$hit" -eq 0 ]]; then
        ((PASS++))
    else
        echo "  FAIL [allowed-tools] $label: expected $expect, got $hit hit(s)"; ((FAIL++))
    fi
}
at_case 'allowed-tools: Bash(bash:*) Read'                                    yes warn  'interpreter rule'
at_case 'allowed-tools: Bash(python3:*) Read'                                 yes warn  'python3 rule'
at_case 'allowed-tools: Bash(uv:*) Read'                                      yes warn  'uv rule'
at_case 'allowed-tools: Bash(git:*,make:*,bash:*) Read'                       yes warn  'comma syntax hides bash'
at_case 'allowed-tools: Bash Read Write'                                      yes warn  'bare Bash'
# A Bash(uv run ...) grant starts the plain form without a prompt (skill-repo-skill#518).
atuv_case() { # atuv_case <allowed-tools line> <expect:error|quiet> <label>
    local line="$1" expect="$2" label="$3" dir out hit
    dir="$(mktemp -d)"; mkdir -p "$dir/skills/d/scripts"
    printf '#!/usr/bin/env bash\necho hi\n' > "$dir/skills/d/scripts/x.sh"
    printf '{"name":"d","version":"1.0.0"}\n' > "$dir/plugin.json"
    printf -- '---\nname: d\ndescription: "Use when exercising the allowed-tools check."\n%s\n---\n\n# D\n' "$line" > "$dir/skills/d/SKILL.md"
    out="$(run_validator fallback "$dir")"
    hit="$(grep -cE "ERROR:.*allowed-tools grants 'uv run'" <<<"$out" || true)"
    rm -rf "$dir"
    if [[ "$expect" == error && "$hit" -ge 1 ]] || [[ "$expect" == quiet && "$hit" -eq 0 ]]; then ((PASS++)); else
        echo "  FAIL [allowed-tools] $label: expected $expect, got $hit hit(s)"; ((FAIL++)); fi
}
# shellcheck disable=SC2016
atuv_case 'allowed-tools: Bash(${CLAUDE_SKILL_DIR}/scripts/*) Bash(uv run ${CLAUDE_SKILL_DIR}/scripts/*) Read' error 'uv run grant'
atuv_case 'allowed-tools: Bash(uv run:*) Read' error 'uv run prefix grant'
atuv_case 'allowed-tools: Bash(uv:*) Read' error 'uv prefix grant'
atuv_case 'allowed-tools: Bash(uv *) Read' error 'uv wildcard grant'
atuv_case 'allowed-tools: Bash(uvx:*) Read' quiet 'uvx grant'
# shellcheck disable=SC2016
atuv_case 'allowed-tools: Bash(${CLAUDE_SKILL_DIR}/scripts/*) Read' quiet 'scripts grant without uv run'
# Single-quoted on purpose: the validator must see the variable unexpanded,
# the way it appears in a real frontmatter line.
# shellcheck disable=SC2016
at_case 'allowed-tools: Bash(${CLAUDE_SKILL_DIR}/scripts/*) Bash(git:*) Read' yes quiet 'converted rule'
at_case 'allowed-tools: Bash(git:*) Bash(gh:*) Read'                          yes quiet 'no interpreter at all'
at_case 'allowed-tools: Bash(bash:*) Read'                                    no  quiet 'no scripts/ to name'

# The spec accepts a plain scalar, a folded/literal block and a YAML list, so a
# check that reads only the key line misses a rule on a continuation line.
# shellcheck disable=SC2016
at_case 'allowed-tools: >-
  Bash(bash:*)
  Read'                                                                       yes warn  'folded scalar'
at_case 'allowed-tools:
  - Bash(python3:*)
  - Read'                                                                     yes warn  'yaml list'
# shellcheck disable=SC2016
at_case 'allowed-tools: >-
  Bash(${CLAUDE_SKILL_DIR}/scripts/*)
  Read'                                                                       yes quiet 'folded scalar, converted'

# A blank line is legal inside a folded scalar, and the spec allows comma
# separation and quoting -- all three defeated an earlier version of the check.
at_case 'allowed-tools: >-
  Read

  Bash(python3:*)'                                                            yes warn  'blank line inside value'
at_case 'allowed-tools: Bash,Read'                                            yes warn  'comma-separated bare Bash'
at_case 'allowed-tools: "Bash"'                                               yes warn  'quoted bare Bash'
# shellcheck disable=SC2016
at_case 'allowed-tools: Bash(${CLAUDE_SKILL_DIR}/scripts/*),Read'             yes quiet 'comma-separated, converted'

# A comment is not part of the value, and a flow list is still a list.
at_case 'allowed-tools:
  - Read
  # Bash(python3:*) is not granted'                                           yes quiet 'comment mentioning an interpreter'
at_case 'allowed-tools: [Bash]'                                               yes warn  'flow list, bare Bash'
at_case 'allowed-tools: [Bash(bash:*), Read]'                                 yes warn  'flow list, interpreter'
# shellcheck disable=SC2016
at_case 'allowed-tools: [Bash(${CLAUDE_SKILL_DIR}/scripts/*), Read]'          yes quiet 'flow list, converted'
at_case 'allowed-tools: Read # Bash(bash:*) would be wrong'                   yes quiet 'trailing comment'
# A script whose own name ends in .sh is not the interpreter: the pattern for
# `sh:*` must not match inside `context7.sh:*`.
# shellcheck disable=SC2016
at_case 'allowed-tools: Bash(${CLAUDE_SKILL_DIR}/scripts/context7.sh:*) Read'  yes quiet 'script name ending in .sh'
# shellcheck disable=SC2016
at_case 'allowed-tools: Bash(bash ${CLAUDE_SKILL_DIR}/scripts/context7.sh:*) Read' yes quiet 'bash plus script name ending in .sh'
at_case 'allowed-tools: Bash(git:*, bash:*) Read'                             yes warn  'interpreter after comma and space'
at_case 'allowed-tools: Bash(/bin/bash:*) Read'                                  yes warn  'interpreter named by path'
at_case 'allowed-tools: Bash(/usr/bin/python3:*) Read'                           yes warn  'python3 named by path'
# shellcheck disable=SC2016
at_case 'allowed-tools: Bash(${CLAUDE_SKILL_DIR}/bin/sh:*) Read'                 yes warn  'sh named by a path under the skill'

echo "----------------------------------------"
echo "README install-instruction checks"
echo "----------------------------------------"
# netresearch/retro-skill#90: the documented steps failed on the first command
# for as long as the README existed, and nothing in CI could see it.

# readme_case <name> <readme-body> <expect-present|expect-absent> <pattern> <label>
readme_case() {
    local name="$1" body="$2" want="$3" pat="$4" label="$5" dir out
    dir="$TMP/rm_$name"
    rm -rf "$dir"; mkdir -p "$dir/.claude-plugin"
    printf '%b' "$body" > "$dir/README.md"
    printf '{"name":"x","version":"1.0.0"}\n' > "$dir/.claude-plugin/plugin.json"
    out="$(GITHUB_REPOSITORY=netresearch/demo-skill bash "$VALIDATOR" "$dir" 2>&1)"
    case "$want" in
        expect-present)
            if grep -qF -- "$pat" <<< "$out"; then ((PASS++)); else
                echo "  FAIL $label: expected output matching '$pat'"; ((FAIL++)); fi ;;
        expect-absent)
            if grep -qF -- "$pat" <<< "$out"; then
                echo "  FAIL $label: '$pat' should NOT have fired"; ((FAIL++)); else ((PASS++)); fi ;;
    esac
    return 0
}

# shellcheck disable=SC2016  # literal markdown fixture, not an expansion
FENCED_SELF='## Install\n\n```text\n/plugin marketplace add netresearch/demo-skill\n/plugin install demo@netresearch/demo-skill\n```\n'
readme_case self_add "$FENCED_SELF" expect-present \
    "cannot work" "self-referencing marketplace add is an error"
readme_case self_install "$FENCED_SELF" expect-present \
    "not owner/repo" "owner/repo after @ is an error"

# The same wrong line OUTSIDE a fence is documentation about the mistake, not an
# instruction — this repo's own README carries one. The unfenced copy below
# starts at column 0, so only the fence tracking can exclude it: a version of
# this check that reads the whole file matches it and reports an error.
# shellcheck disable=SC2016  # literal markdown fixture, not an expansion
PROSE_ONLY='## Install\n\n```text\n/plugin marketplace add netresearch/claude-code-marketplace\n/plugin install demo@netresearch-claude-code-marketplace\n```\n\nDo not write this, it fails:\n\n/plugin marketplace add netresearch/demo-skill\n'
readme_case prose_only "$PROSE_ONLY" expect-absent \
    "cannot work" "the same line in prose does not fire"
readme_case prose_ok "$PROSE_ONLY" expect-present \
    "install target names a marketplace" "the correct pair is accepted"

# shellcheck disable=SC2016  # literal markdown fixture, not an expansion
# The slug is compared against the ADD ARGUMENT, not the line. A catalog whose
# name merely starts with this repo's slug must not read as self-referencing.
# shellcheck disable=SC2016  # literal markdown fixture, not an expansion
PREFIX_CATALOG='## Install\n\n```text\n/plugin marketplace add netresearch/demo-skill-catalog\n/plugin install demo@demo-skill-catalog\n```\n'
readme_case prefix_catalog "$PREFIX_CATALOG" expect-absent \
    "cannot work" "a catalog whose slug extends this repo's is not self-reference"

# Two spaces after `install` must still yield the target, not an empty string.
# shellcheck disable=SC2016  # literal markdown fixture, not an expansion
DOUBLE_SPACE='## Install\n\n```text\n/plugin marketplace add netresearch/claude-code-marketplace\n/plugin  install   demo@netresearch-claude-code-marketplace\n```\n'
readme_case double_space "$DOUBLE_SPACE" expect-present \
    "install target names a marketplace: demo@netresearch-claude-code-marketplace" \
    "irregular spacing still parses the install target"

# shellcheck disable=SC2016  # literal markdown fixture, not an expansion
NO_INSTALL='## Install\n\n```text\n/plugin marketplace add netresearch/claude-code-marketplace\n```\n'
readme_case no_install "$NO_INSTALL" expect-present \
    "no plugin" "an add line without an install line warns"

# A hand-typed shields.io version badge is updated by no release step and
# drifts: typo3-testing-skill showed 3.0.0 while the latest release was v5.22.1.
# Both directions: the live release badge must stay quiet, or a check that
# fires on any shields.io URL would pass.
STATIC_BADGE='# Demo\n\n[![Version](https://img.shields.io/badge/version-3.0.0-blue.svg)](https://github.com/netresearch/demo-skill/releases)\n'
readme_case static_badge "$STATIC_BADGE" expect-present \
    "static version badge" "a hand-typed version badge warns"
LIVE_BADGE='# Demo\n\n[![Release](https://img.shields.io/github/v/release/netresearch/demo-skill?sort=semver)](https://github.com/netresearch/demo-skill/releases)\n'
readme_case live_badge "$LIVE_BADGE" expect-absent \
    "static version badge" "the live release badge does not warn"

echo "----------------------------------------"
echo "No early-exit reader behind a pipe (SIGPIPE under pipefail)"
echo "----------------------------------------"
# `sed ... | head -1` under `set -o pipefail` exits 141 whenever the writer
# writes after the reader has left. GNU sed on a workstation never showed it
# (0 of 2000 runs); BusyBox sed in python:3.12-alpine, the image of the GitLab
# validate:skill job, killed the whole validator in 10 of 10 runs on
# dxp-project-maintenance, whose SKILL.md files have a horizontal rule in their
# first 30 lines. The race depends on the platform and the file, so a fixture
# cannot pin it; the source assertion can: no early-exiting reader may sit
# behind a pipe in the validator.
SIGPIPE_HITS=$(grep -nE '\|[[:space:]]*(head -(1|n ?1)|grep -q)' "$VALIDATOR" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
if [[ -z "$SIGPIPE_HITS" ]]; then ((PASS++)); else
    echo "  FAIL validator pipes into an early-exiting reader:"; printf '    %s\n' "$SIGPIPE_HITS"; ((FAIL++)); fi

echo "----------------------------------------"
echo "Licence model (LICENSE_MODEL)"
echo "----------------------------------------"
# Internal repositories keep the licence their author chose; only public ones
# need the split files. Each case is checked in both directions, so a validator
# that ignores LICENSE_MODEL fails the declared cases and one that ignores the
# licence files altogether fails the split and the no-file cases.

# expect_output <expect-present|expect-absent> <pattern> <label> <validator output>
expect_output() {
    local want="$1" pat="$2" label="$3" out="$4"
    case "$want" in
        expect-present)
            if grep -qF -- "$pat" <<< "$out"; then ((PASS++)); else
                echo "  FAIL $label: expected output matching '$pat'"; ((FAIL++)); fi ;;
        expect-absent)
            if grep -qF -- "$pat" <<< "$out"; then
                echo "  FAIL $label: '$pat' should NOT have fired"; ((FAIL++)); else ((PASS++)); fi ;;
        *)  echo "  FAIL $label: unknown expectation '$want'"; ((FAIL++)) ;;
    esac
    return 0
}

SINGLE=LICENSE  # the one licence file an internal repository carries

# licence_case <name> <model|-> <files (space-separated)> <expect-present|expect-absent> <pattern> <label>
licence_case() {
    local name="$1" model="$2" files="$3" want="$4" pat="$5" label="$6" dir out f
    dir="$TMP/lic_$name"
    rm -rf "$dir"; mkdir -p "$dir"
    for f in $files; do printf 'licence text\n' > "$dir/$f"; done
    if [[ "$model" == "-" ]]; then
        out="$(env -u LICENSE_MODEL bash "$VALIDATOR" "$dir" 2>&1)"
    else
        out="$(LICENSE_MODEL="$model" bash "$VALIDATOR" "$dir" 2>&1)"
    fi
    expect_output "$want" "$pat" "$label" "$out"
    return 0
}

licence_case default_single - "$SINGLE" expect-present \
    "LICENSE-MIT not found" "default model still demands the split files"
licence_case split_single split "$SINGLE" expect-present \
    "LICENSE-CC-BY-SA-4.0 not found" "split model demands the split files"
licence_case declared_single declared "$SINGLE" expect-absent \
    "LICENSE-MIT not found" "declared model accepts a single LICENSE"
licence_case declared_single_cc declared "$SINGLE" expect-absent \
    "LICENSE-CC-BY-SA-4.0 not found" "declared model does not demand the CC file either"
licence_case declared_single_ok declared "$SINGLE" expect-present \
    "licence file(s) present (LICENSE_MODEL=declared): LICENSE" "declared model names the file it found"
licence_case declared_none declared "" expect-present \
    "no licence file found" "declared model names a missing licence file"
# ... as a warning: internal repositories keep what their author set, which
# can be no licence at all.
NONE_DIR="$TMP/lic_none_level"; rm -rf "$NONE_DIR"; mkdir -p "$NONE_DIR"
NONE_OUT="$(LICENSE_MODEL=declared bash "$VALIDATOR" "$NONE_DIR" 2>&1)"
if grep -qE 'WARNING.*no licence file found' <<< "$NONE_OUT" \
    && ! grep -qE 'ERROR.*no licence file found' <<< "$NONE_OUT"; then ((PASS++)); else
    echo "  FAIL a missing licence file in declared mode must warn, not error"; ((FAIL++)); fi
licence_case declared_split declared "LICENSE-MIT LICENSE-CC-BY-SA-4.0" expect-absent \
    "no licence file found" "declared model accepts the split files too"
# The argument form, for a pre-commit hook, which passes args but sets no env.
ARG_DIR="$TMP/lic_arg"; rm -rf "$ARG_DIR"; mkdir -p "$ARG_DIR"; printf 'licence text\n' > "$ARG_DIR/$SINGLE"
ARG_OUT="$(env -u LICENSE_MODEL bash "$VALIDATOR" --license-model=declared "$ARG_DIR" 2>&1)"
if grep -qF "licence file(s) present (LICENSE_MODEL=declared): LICENSE" <<< "$ARG_OUT" \
    && ! grep -qF "LICENSE-MIT not found" <<< "$ARG_OUT"; then ((PASS++)); else
    echo "  FAIL --license-model=declared is not applied"; ((FAIL++)); fi
licence_case bad_value spilt "$SINGLE" expect-present \
    "LICENSE_MODEL must be 'split' or 'declared'" "a misspelt model is an error"
licence_case bad_value_falls_back spilt "$SINGLE" expect-present \
    "LICENSE-MIT not found" "a misspelt model falls back to split"

# composer_licence_case <name> <license JSON value> <expect-present|expect-absent> <pattern> <label>
composer_licence_case() {
    local name="$1" value="$2" want="$3" pat="$4" label="$5" dir out
    dir="$TMP/clic_$name"
    rm -rf "$dir"; mkdir -p "$dir"
    printf 'licence text\n' > "$dir/$SINGLE"
    printf '{"name": "netresearch/x", "type": "ai-agent-skill", "license": %s}\n' "$value" > "$dir/composer.json"
    out="$(LICENSE_MODEL=declared bash "$VALIDATOR" "$dir" 2>&1)"
    expect_output "$want" "$pat" "$label" "$out"
    return 0
}
composer_licence_case proprietary '"proprietary"' expect-present \
    "composer.json license declared: proprietary" "declared model accepts a declared licence"
composer_licence_case list '["MIT", "GPL-2.0-or-later"]' expect-present \
    "composer.json license declared: MIT OR GPL-2.0-or-later" "declared model reads composer's list form"
composer_licence_case null 'null' expect-absent \
    "composer.json license declared" "declared model does not accept a null licence"
composer_licence_case empty_list '[]' expect-absent \
    "composer.json license declared" "declared model does not accept an empty licence list"

echo "----------------------------------------"
echo "composer.json package name"
echo "----------------------------------------"
# composer_name_case <case> <repository|-> <composer name> <OK|ERROR> <pattern> <label>
# "-" runs without a repository name: no GITHUB_REPOSITORY and no git remote.
composer_name_case() {
    local case_name="$1" repository="$2" name="$3" level="$4" pat="$5" label="$6" dir out
    dir="$TMP/composer_name_$case_name"
    rm -rf "$dir"; mkdir -p "$dir"
    printf '{"name": "%s", "type": "ai-agent-skill"}\n' "$name" > "$dir/composer.json"
    if [[ "$repository" == "-" ]]; then
        # A temporary directory inside a checkout would lend its remote.
        out="$(env -u GITHUB_REPOSITORY GIT_CEILING_DIRECTORIES="$TMP" bash "$VALIDATOR" "$dir" 2>&1)"
    else
        out="$(GITHUB_REPOSITORY="$repository" bash "$VALIDATOR" "$dir" 2>&1)"
    fi
    out="$(grep -F -- "composer.json name" <<< "$out")"
    if grep -qF -- "$level:" <<< "$out" && grep -qF -- "$pat" <<< "$out"; then ((PASS++)); else
        echo "  FAIL $label: expected $level with '$pat', got: $out"; ((FAIL++)); fi
    return 0
}
# The template of a new repository passes in the layout that SKILL.md prescribes.
tpl_dir="$TMP/composer_template"; mkdir -p "$tpl_dir/skills/demo"
printf -- '---\nname: demo\ndescription: "Use when exercising the template."\n---\n\n# Demo\n' > "$tpl_dir/skills/demo/SKILL.md"
sed -e 's/{repo-name}/demo-skill/g' -e 's/{skill-name}/demo/g' \
    "$(dirname "$VALIDATOR")/../templates/composer.json.template" > "$tpl_dir/composer.json"
tpl_out="$(GITHUB_REPOSITORY=lufox-digital/demo-skill bash "$VALIDATOR" "$tpl_dir" 2>&1)"
if grep -qF 'name matches repo: lufox/demo-skill' <<< "$tpl_out" && ! grep -F 'ERROR:' <<< "$tpl_out" | grep -F 'composer.json' >&2; then ((PASS++)); else
    echo "  FAIL composer.json.template passes for a new repository"; ((FAIL++)); fi
composer_name_case lufox lufox-digital/new-skill lufox/new-skill OK \
    "name matches repo: lufox/new-skill" "a new package under the vendor lufox is accepted"
composer_name_case netresearch lufox-digital/jira-skill netresearch/jira-skill OK \
    "name matches repo: netresearch/jira-skill" "an existing package keeps the vendor netresearch"
composer_name_case lufox_other_repo lufox-digital/new-skill lufox/other-skill ERROR \
    "expected 'lufox/new-skill' (or 'netresearch/new-skill' for an existing package)" \
    "the repository name rule holds for the vendor lufox"
composer_name_case netresearch_other_repo lufox-digital/new-skill netresearch/other-skill ERROR \
    "got 'netresearch/other-skill'" "the repository name rule holds for the vendor netresearch"
composer_name_case org_as_vendor lufox-digital/new-skill lufox-digital/new-skill ERROR \
    "got 'lufox-digital/new-skill'" "the GitHub organization is not the vendor"
composer_name_case lufox_no_remote - lufox/new-skill OK \
    "repo name check skipped" "the vendor lufox is accepted without a repository name"
composer_name_case netresearch_no_remote - netresearch/jira-skill OK \
    "repo name check skipped" "the vendor netresearch is accepted without a repository name"
# Without GITHUB_REPOSITORY the name comes from the origin remote.
origin_dir="$TMP/composer_name_origin"; mkdir -p "$origin_dir"
git init -q "$origin_dir"
for origin_url in https://github.com/lufox-digital/new-skill.git git@github.com:lufox-digital/new-skill; do
    git -C "$origin_dir" config remote.origin.url "$origin_url"
    for origin_name in new-skill other-skill; do
        printf '{"name": "lufox/%s", "type": "ai-agent-skill"}\n' "$origin_name" > "$origin_dir/composer.json"
        origin_level=OK: origin_want="name matches repo: lufox/new-skill"
        if [[ "$origin_name" == other-skill ]]; then origin_level=ERROR: origin_want="must match repo name: expected 'lufox/new-skill'"; fi
        origin_out="$(env -u GITHUB_REPOSITORY bash "$VALIDATOR" "$origin_dir" 2>&1 | grep -F -- "composer.json name")"
        if [[ "$origin_out" == *"$origin_level"*"$origin_want"* ]]; then ((PASS++)); else
            echo "  FAIL repository name from origin $origin_url: expected $origin_level $origin_want, got: $origin_out"; ((FAIL++)); fi
    done
done
composer_name_case other_vendor_no_remote - acme/new-skill ERROR \
    "must match lufox/{repo-name}" "another vendor is rejected without a repository name"

echo "----------------------------------------"
echo "Release path checks (issue #341)"
echo "----------------------------------------"
# A GitLab skill repository has no release.yml and must not have one: the
# claude-code-skill CI component creates the Release from the tag pipeline.
# The validator used to demand the file there, an error nobody could act on.

# release_case <name> <gitlab-ci-content|-> <with-release-yml:yes|no> <expect-present|expect-absent> <pattern> <label>
release_case() {
    local name="$1" ci="$2" rel="$3" want="$4" pat="$5" label="$6" dir out
    dir="$TMP/rel_$name"
    rm -rf "$dir"; mkdir -p "$dir"
    [[ "$ci" == "-" ]] || printf '%b' "$ci" > "$dir/.gitlab-ci.yml"
    if [[ "$rel" == yes ]]; then
        mkdir -p "$dir/.github/workflows"
        printf 'name: Release\n' > "$dir/.github/workflows/release.yml"
    fi
    out="$(bash "$VALIDATOR" "$dir" 2>&1)"
    case "$want" in
        expect-present)
            if grep -qF -- "$pat" <<< "$out"; then ((PASS++)); else
                echo "  FAIL $label: expected output matching '$pat'"; ((FAIL++)); fi ;;
        expect-absent)
            if grep -qF -- "$pat" <<< "$out"; then
                echo "  FAIL $label: '$pat' should NOT have fired"; ((FAIL++)); else ((PASS++)); fi ;;
    esac
    return 0
}

# Copied from coding-ai/ecom-orocommerce-docker-skill, the repository #341 was
# measured on — the real include line, not a reconstruction of it.
# shellcheck disable=SC2016  # literal YAML fixture, $CI_SERVER_FQDN is not an expansion
REAL_GITLAB_CI='# Pipeline = central component. See ci-components/claude-code-skill for jobs.\ninclude:\n  - component: $CI_SERVER_FQDN/ci-components/claude-code-skill/skill-pipeline@v1\n'
release_case gitlab_component "$REAL_GITLAB_CI" no expect-absent \
    "release.yml not found" "a GitLab repo with the component is not asked for release.yml"
release_case gitlab_component_ok "$REAL_GITLAB_CI" no expect-present \
    "the claude-code-skill CI component creates the Release" "the component is recognised as the release path"
release_case gitlab_no_component 'stages: [test]\n' no expect-present \
    "does not include the claude-code-skill CI component" "a GitLab repo without the component is an error"
# The name in a comment is not an include: nothing would create the Release.
release_case gitlab_comment_only '# claude-code-skill component removed\nstages: [test]\n' no expect-present \
    "does not include the claude-code-skill CI component" "a comment naming the component is not an include"
NO_RELEASE_PATH="no known way creates a Release"
# Copied from coding-ai/lufox-branding-skill: the release component alone.
# shellcheck disable=SC2016  # literal YAML fixture
RELEASE_COMPONENT='stages: [build, release]\ninclude:\n  - component: $CI_SERVER_FQDN/ci-components/release/release@v1\n'
release_case gitlab_release_component "$RELEASE_COMPONENT" no expect-present \
    "release path: the release CI component creates the Release" "the release component is a release path"
release_case gitlab_release_component_no_error "$RELEASE_COMPONENT" no expect-absent \
    "$NO_RELEASE_PATH" "and raises no error"
release_case gitlab_release_comment '# component: x/ci-components/release/release@v1\nstages: [test]\n' no expect-present \
    "$NO_RELEASE_PATH" "the release component in a comment is not an include"
# The same project ships a component that only moves the alias tags.
release_case gitlab_tag_aliases 'include:\n  - component: x/ci-components/release/tag-aliases@v1\n' no expect-present \
    "$NO_RELEASE_PATH" "the tag-aliases component creates no Release"
# Copied from coding-ai/incident-response-skill: a release job of its own.
# shellcheck disable=SC2016  # literal YAML fixture
RELEASE_JOB='release:\n  stage: release\n  script:\n    - echo "Releasing"\n  release:\n    name: "$PLUGIN_NAME $CI_COMMIT_TAG"\n    tag_name: "$CI_COMMIT_TAG"\n'
release_case gitlab_release_job "$RELEASE_JOB" no expect-present \
    "release path: a job in .gitlab-ci.yml creates the Release" "a job with release:tag_name is a release path"
release_case gitlab_release_job_no_error "$RELEASE_JOB" no expect-absent \
    "$NO_RELEASE_PATH" "and raises no error"
release_case gitlab_release_job_comment 'publish:\n  script: [echo]\n  release:\n    # tag_name: "x"\n' no expect-present \
    "$NO_RELEASE_PATH" "a tag_name in a comment is not a release job"
# A job named release without the release keyword creates nothing.
release_case gitlab_release_job_name 'release:\n  stage: release\n  script: [echo]\n' no expect-present \
    "$NO_RELEASE_PATH" "a job that is only named release is not a release path"
# shellcheck disable=SC2016  # literal YAML fixture
release_case gitlab_release_job_flow 'publish:\n  script: [echo]\n  release: {tag_name: $CI_COMMIT_TAG}\n' no expect-absent \
    "$NO_RELEASE_PATH" "a release job in flow style is a release path"
# An empty tag_name creates nothing: GitLab refuses the job.
for empty_tag in 'tag_name:\n' 'tag_name: ""\n' "tag_name: ''\n" 'tag_name: # none\n'; do
    release_case gitlab_empty_tag "publish:\n  script: [echo]\n  release:\n    $empty_tag" no expect-present \
        "$NO_RELEASE_PATH" "an empty tag_name is not a release path ($empty_tag)"
done
release_case gitlab_empty_tag_flow 'publish:\n  script: [echo]\n  release: {tag_name: }\n' no expect-present \
    "$NO_RELEASE_PATH" "an empty tag_name in flow style is not a release path"
release_case gitlab_tag_name_variable 'release:\n  variables:\n    tag_name: latest\n' no expect-present \
    "$NO_RELEASE_PATH" "a variable named tag_name is not a release job"
release_case gitlab_other_tag_name 'job:\n  release: x\n  variables:\n    image_tag_name: latest\n' no expect-present \
    "$NO_RELEASE_PATH" "a key that only ends in tag_name is not release:tag_name"
release_case github_missing - no expect-present \
    "release.yml not found" "a GitHub repo without release.yml is still an error"
release_case github_present - yes expect-present \
    "release.yml exists" "a GitHub repo with release.yml passes"

echo "----------------------------------------"
echo "Script test lookup"
echo "----------------------------------------"
# A repository may keep its tests next to the scripts, under
# skills/<name>/scripts/tests/ (github-release-skill does). The lookup used to
# read only a root tests/ directory, so every such script was reported as
# untested although a test named it.

# script_test_case <name> <test-location: root|beside|none> <expect-present|expect-absent> <pattern> <label>
script_test_case() {
    local name="$1" where="$2" want="$3" pat="$4" label="$5" dir out
    dir="$TMP/st_$name"
    rm -rf "$dir"; mkdir -p "$dir/skills/d/scripts"
    printf '%b' "${hdr}description: Use when doing X\n---\n# D\n" > "$dir/skills/d/SKILL.md"
    printf '#!/usr/bin/env bash\necho hi\n' > "$dir/skills/d/scripts/x.sh"
    case "$where" in
        root)   mkdir -p "$dir/tests"; printf 'bash skills/d/scripts/x.sh\n' > "$dir/tests/x.sh" ;;
        beside) mkdir -p "$dir/skills/d/scripts/tests"; printf 'bash ../x.sh\n' > "$dir/skills/d/scripts/tests/x.test.sh" ;;
        none)   ;;
    esac
    out="$(bash "$VALIDATOR" "$dir" 2>&1)"
    case "$want" in
        expect-present)
            if grep -qF -- "$pat" <<< "$out"; then ((PASS++)); else
                echo "  FAIL $label: expected output matching '$pat'"; ((FAIL++)); fi ;;
        expect-absent)
            if grep -qF -- "$pat" <<< "$out"; then
                echo "  FAIL $label: '$pat' should NOT have fired"; ((FAIL++)); else ((PASS++)); fi ;;
    esac
    return 0
}

script_test_case beside beside expect-absent \
    "no test references these script(s)" "a test under skills/*/scripts/tests/ counts"
script_test_case beside_ok beside expect-present \
    "is referenced by a test" "a script tested beside itself is reported as tested"
script_test_case root root expect-absent \
    "no test references these script(s)" "a test under tests/ still counts"
script_test_case none none expect-present \
    "no test references these script(s): x.sh" "a script no test names still warns"

echo "== Python scripts declare >=3.11 and start through uv run (retro-skill#201) =="
PY_MANIFEST='{"name":"d","version":"1.0.0"}'
PY_PLAIN='#!/usr/bin/env python3\nprint(1)\n'
# py_case <mode:755|644> <script head> <skill line> <expect-pattern> <want:present|absent> <label> [script name]
py_case() {
    local mode="$1" head="$2" line="$3" pat="$4" want="$5" label="$6" name="${7:-x.py}" dir out
    dir="$(mktemp -d)"; mkdir -p "$dir/skills/d/scripts" "$dir/skills/d/references"
    printf '%s\n' "$PY_MANIFEST" > "$dir/plugin.json"
    printf '%b\nprint(1)\n' "$head" > "$dir/skills/d/scripts/$name"
    chmod "$mode" "$dir/skills/d/scripts/$name"
    {
        printf -- '---\nname: d\ndescription: "Use when exercising the Python floor check."\n---\n\n# D\n\n'
        printf 'Run %s.\n\n%s\n' "$name" "$line"
    } > "$dir/skills/d/SKILL.md"
    out="$(run_validator fallback "$dir")"
    rm -rf "$dir"
    if [[ "$want" == present ]] && grep -qF -- "$pat" <<<"$out"; then ((PASS++))
    elif [[ "$want" == absent ]] && ! grep -qF -- "$pat" <<<"$out"; then ((PASS++))
    else echo "  FAIL [python-floor] $label: expected '$pat' $want"; ((FAIL++)); fi
    return 0
}
good_head='#!/usr/bin/env -S uv run --script\n#\n# /// script\n# requires-python = ">=3.11"\n# dependencies = []\n# ///'
# shellcheck disable=SC2016  # the validator must see ${CLAUDE_SKILL_DIR} unexpanded
uv_line='uv run ${CLAUDE_SKILL_DIR}/scripts/x.py'
py_case 755 '#!/usr/bin/env python3' "$uv_line" 'scripts/x.py: no requires-python' present \
    "an executable script without a PEP 723 block warns"
py_case 755 "${good_head/3.11/3.10}" "$uv_line" 'scripts/x.py: >=3.10' present \
    "a floor below 3.11 warns"
py_case 755 "$good_head" "$uv_line" 'requires-python = ">=3.11" in a PEP 723' absent \
    "a script declaring >=3.11 is quiet"
py_case 755 "${good_head/-S uv run --script/python3}" "$uv_line" 'scripts/x.py - start the file with' present \
    "a >=3.11 block under a python3 shebang warns"
py_case 755 "$good_head" "$uv_line" 'start the file with' absent \
    "the uv shebang is quiet"
py_case 644 '# a module loaded by path' "$uv_line" 'requires-python = ">=3.11" in a PEP 723' absent \
    "a non-executable module is not checked"
# Case one is the line from retro-skill's commands/retro.md that crashed on macOS;
# its trailing backslash is the line continuation of the original.
# shellcheck disable=SC2016,SC1003
py_case 755 "$good_head" 'python3 ${CLAUDE_SKILL_DIR}/scripts/x.py \' 'SKILL.md:10: python3 ${CLAUDE_SKILL_DIR}/scripts/x.py' present \
    "a python3 call in SKILL.md warns with its line"
# Copied from retro-skill's references/workflow.md: `\c` ends `echo -e` output.
# shellcheck disable=SC2016
py_case 755 "$good_head" 'py -3 -X utf8 "$skillDir\scripts\codex-transcript.py" --transcript-file $transcript --match $token |' 'SKILL.md:10: py -3 -X utf8 $skillDir\scripts\codex-transcript.py - start Python' present \
    "a Windows py -3 call warns and its backslashes survive echo -e" codex-transcript.py
# Copied from markdown-to-pdf-skill's SKILL.md: uv reads no header behind `python3`.
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run --with markdown --with weasyprint python3 "${SKILL_DIR}/scripts/convert.py" in.md' 'SKILL.md:10: python3 ${SKILL_DIR}/scripts/convert.py - start Python' present \
    "uv run python3 without --python warns" convert.py
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run ${CLAUDE_SKILL_DIR}/scripts/x.py && python3 ${CLAUDE_SKILL_DIR}/scripts/x.py' 'SKILL.md:10: python3 ${CLAUDE_SKILL_DIR}/scripts/x.py - start Python' present \
    "a python3 call after && warns although the line starts with uv run"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run --python 3.12 python ${CLAUDE_SKILL_DIR}/scripts/x.py && python3 ${CLAUDE_SKILL_DIR}/scripts/x.py' 'SKILL.md:10: python3 ${CLAUDE_SKILL_DIR}/scripts/x.py - start Python' present \
    "the --python of an earlier command does not cover a later python3"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'python3 \
  ${CLAUDE_SKILL_DIR}/scripts/x.py --flag' 'SKILL.md:10: python3    ${CLAUDE_SKILL_DIR}/scripts/x.py - start Python' present \
    "a call continued onto the next line warns at its first line"
py_case 755 "$good_head" "$uv_line" 'start Python scripts with' absent \
    "a uv run call is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run --python 3.12 python ${CLAUDE_SKILL_DIR}/scripts/x.py' 'start Python scripts with' absent \
    "the CI form uv run --python X python is quiet"
# Copied from motion-video-skill's SKILL.md:256: the directory sits in a variable.
# shellcheck disable=SC2016
py_case 755 "$good_head" 'python3 "$S"/stt_check.py out/my-video.mp4 --words audio/vo.words.json --offset 0.5 --cues audio/mix.cues.json  # authorized speech check' 'SKILL.md:10: python3 $S/stt_check.py - start Python' present \
    "a call whose directory is a variable warns" stt_check.py
py_case 755 "$good_head" "python3 -c \"print(open('scripts/x.py').read())\"" 'start Python scripts with' absent \
    "inline code that mentions a shipped script is quiet"
# Copied from markdown-to-pdf-skill's SKILL.md:77: prose naming the wrong call.
# shellcheck disable=SC2016  # the backticks are Markdown, not command substitution
py_case 755 "$good_head" '| WeasyPrint missing | `uv run convert.py` installs it from the script'"'"'s inline metadata; if it was started as `python3 convert.py`, rerun it with `uv run` |' 'start Python scripts with' absent \
    "a bare script name without a directory is quiet" convert.py
# Copied from git-workflow-skill's references/code-quality-tools.md: an example, no shipped script.
py_case 755 "$good_head" 'guard() { python3 ./scripts/guard.py "$@"; }' 'start Python scripts with' absent \
    "a call naming a script the repository does not ship is quiet"
# A documented uv run of a shipped script starts uv in the session's
# directory, where uv runs a .venv interpreter (skill-repo-skill#518).
# shellcheck disable=SC2016
two_step='PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py" --flag'
# shellcheck disable=SC2016
no_system='PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"'
# shellcheck disable=SC2016
no_env='PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"'
# shellcheck disable=SC2016
other_py='PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python 3.12 "${CLAUDE_SKILL_DIR}/scripts/x.py"'
# shellcheck disable=SC2016
py_case 755 "$good_head" "$uv_line" 'SKILL.md:10: uv run ${CLAUDE_SKILL_DIR}/scripts/x.py - starts uv in the session' present \
    "a plain uv run of a shipped script warns"
py_case 755 "$good_head" "$two_step" 'starts uv in the session' absent \
    "the two-step form is quiet"
py_case 755 "$good_head" "Run \`$two_step\` from the project." 'starts uv in the session' absent \
    "the two-step form in inline code is quiet"
py_case 755 "$good_head" "$no_system" 'starts uv in the session' present \
    "a first step without --system warns"
py_case 755 "$good_head" "$no_env" 'starts uv in the session' present \
    "a second step without env -u warns"
py_case 755 "$good_head" "$other_py" 'starts uv in the session' present \
    "a second step with another --python warns"
# shellcheck disable=SC2016
semi='PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11"); env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"'
# shellcheck disable=SC2016
wrapped='PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system \
  --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV \
  -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"'
py_case 755 "$good_head" "$semi" 'starts uv in the session' present \
    "steps joined by ; warn: a failed first step leaves PY empty"
py_case 755 "$good_head" "$wrapped" 'starts uv in the session' absent \
    "the two-step form wrapped onto indented continuation lines is quiet"
# shellcheck disable=SC2016
quoted='PY="$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11")" && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"'
# shellcheck disable=SC2016
wrap_open='PY=$( \
  env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"'
# shellcheck disable=SC2016
reuse='PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py" a && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py" b'
# shellcheck disable=SC2016
reuse_semi='PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py" a; env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py" b'
# shlex does not follow the quotes nested in "$( ... )": the form warns and
# the warning names the accepted one.
py_case 755 "$good_head" "$quoted" 'starts uv in the session' present \
    "the first step with a quoted substitution warns"
py_case 755 "$good_head" "$wrap_open" 'starts uv in the session' absent \
    "the first step wrapped right after the opening parenthesis is quiet"
py_case 755 "$good_head" "$reuse" 'starts uv in the session' absent \
    "a second script reusing PY after && is quiet"
py_case 755 "$good_head" "$reuse_semi" 'starts uv in the session' present \
    "a second script reusing PY after ; warns"
# shellcheck disable=SC2016
py_late='PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run "${CLAUDE_SKILL_DIR}/scripts/x.py" --python "$PY"'
py_case 755 "$good_head" "$py_late" 'starts uv in the session' present \
    "--python after the script path warns: uv passes it to the script"
# shellcheck disable=SC2016
py_case 755 "$good_head" '{ "type": "command", "command": "uv run $HOME/.claude/hooks/x.py || true" }' 'starts uv in the session' present \
    "a uv run inside a JSON command string warns"
# shellcheck disable=SC2016
# Copied from security-audit-skill references/llm-security.md, a hooks.json example.
py_case 755 "$good_head" '"command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/x.py\" || true",' 'starts uv in the session' absent \
    "the hook form inside a JSON command string is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PROXY_JUMP=<user>@jump uv run ${CLAUDE_SKILL_DIR}/scripts/x.py' 'starts uv in the session' present \
    "a uv run after a <placeholder> assignment warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'if uv run "${CLAUDE_SKILL_DIR}/scripts/x.py" --check; then echo ok; fi' 'starts uv in the session' present \
    "a uv run after if warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' present \
    "a first step with an empty --directory warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py" ROOM "message" --no-prefix   # bot commands (!hookshot …) need it' 'starts uv in the session' absent \
    "a trailing comment with parentheses is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py" "#ops:matrix.org" "**Deployed** to' 'starts uv in the session' absent \
    "a quote that closes on a later line is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run "${CLAUDE_SKILL_DIR}/scripts/x.py" "#ops:matrix.org" "**Deployed** to' 'starts uv in the session' present \
    "a plain uv run before a quote that closes on a later line warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'timeout 60 uv run "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' present \
    "a uv run behind timeout warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'ls *.json | xargs uv run "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' present \
    "a uv run behind xargs warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'case "$1" in a) uv run "${CLAUDE_SKILL_DIR}/scripts/x.py" ;; esac' 'starts uv in the session' present \
    "a uv run in a case arm warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" '"command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory . \"${CLAUDE_PLUGIN_ROOT}/scripts/x.py\"",' 'starts uv in the session' present \
    "the hook form with --directory . warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" '| scripts/x.py | checks the setup |' 'starts a shipped script by its path' absent \
    "a path alone in a table row is a mention"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'Run `${CLAUDE_SKILL_DIR}/scripts/x.py #ops:matrix.org hello`.' 'starts a shipped script by its path' present \
    "a path before an unquoted room alias in inline code is a start"
py_case 755 "$good_head" '| scripts/x.py | #1 setup check |' 'starts a shipped script by its path' absent \
    "a table row with a # in another cell is a mention"
# shellcheck disable=SC2016
fenced_path=$'```bash\n${CLAUDE_SKILL_DIR}/scripts/x.py\n```'
py_case 755 "$good_head" "$fenced_path" 'starts a shipped script by its path' present \
    "a path alone in a fenced block is a start"
# shellcheck disable=SC2016
py_case 755 "$good_head" '[ $# -gt 0 ] && uv run "${CLAUDE_SKILL_DIR}/scripts/x.py" "$@"' 'starts uv in the session' present \
    "a uv run after the argument count warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'ROOM=#ops:matrix.org uv run "${CLAUDE_SKILL_DIR}/scripts/x.py" "$ROOM" hello' 'starts uv in the session' present \
    "a uv run after a word with # warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX timeout 60 uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' absent \
    "env -u before a wrapper is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'if PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py" --check; then echo ok; fi' 'starts uv in the session' absent \
    "the two-step form after if is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'RUN uv run scripts/x.py' 'starts uv in the session' present \
    "a Dockerfile RUN line with uv run warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" '(cd /tmp && uv run "${CLAUDE_SKILL_DIR}/scripts/x.py")' 'starts uv in the session' present \
    "a uv run in a subshell warns"
# shellcheck disable=SC2016
fenced=$'```bash\nuv run ${CLAUDE_SKILL_DIR}/scripts/x.py "$ROOM" \'**Install:** `/install`\'\n```'
py_case 755 "$good_head" "$fenced" 'starts uv in the session' present \
    "a uv run in a fenced block warns although the line holds a backtick"
# Inputs from the CodeRabbit review of #521 and the direct start of #522.
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "/opt/Skill (Local)" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' absent \
    "a quoted directory with parentheses is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run "/opt/Skill (Local)/scripts/x.py"' 'starts uv in the session' present \
    "a uv run of a quoted path with parentheses warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && PY="" && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' present \
    "an assignment to PY between the steps warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && unset PY && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' present \
    "unset PY between the steps warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && MATRIX_PASSWORD=x env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' absent \
    "a variable assignment before env -u is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u CONDA_PREFIX -u VIRTUAL_ENV uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' absent \
    "env -u in the other order is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" '$ PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' absent \
    "the two-step form after a $ prompt is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'Don'"'"'t forget: uv run ${CLAUDE_SKILL_DIR}/scripts/x.py' 'starts uv in the session' present \
    "a uv run in a line shlex cannot read still warns"
# A reference in a subdirectory of references/ is read the same way.
nested_dir="$(mktemp -d)"; mkdir -p "$nested_dir/skills/d/scripts" "$nested_dir/skills/d/references/topic"
printf '%s\n' "$PY_MANIFEST" > "$nested_dir/plugin.json"
printf '%b\nprint(1)\n' "$good_head" > "$nested_dir/skills/d/scripts/x.py"; chmod 755 "$nested_dir/skills/d/scripts/x.py"
printf -- '---\nname: d\ndescription: "Use when exercising the Python floor check."\n---\n\n# D\n\nSee references/topic/r.md.\n' > "$nested_dir/skills/d/SKILL.md"
# shellcheck disable=SC2016
printf '# R\n\nuv run ${CLAUDE_SKILL_DIR}/scripts/x.py\n' > "$nested_dir/skills/d/references/topic/r.md"
# The location and the uv diagnostic must sit on one ERROR line.
if grep -qF 'starts uv in the session' < <(grep -F 'ERROR:' <<<"$(run_validator fallback "$nested_dir")" | grep -F 'references/topic/r.md:3'); then ((PASS++)); else
    echo "  FAIL [python-floor] a uv run in a references/ subdirectory warns"; ((FAIL++)); fi
# A reference that is a symlink to a regular file is read too.
mv "$nested_dir/skills/d/references/topic/r.md" "$nested_dir/extra.md"
ln -s ../../../../extra.md "$nested_dir/skills/d/references/topic/r.md"
if grep -qF 'starts uv in the session' < <(grep -F 'ERROR:' <<<"$(run_validator fallback "$nested_dir")" | grep -F 'references/topic/r.md:3'); then ((PASS++)); else
    echo "  FAIL [python-floor] a uv run in a symlinked reference warns"; ((FAIL++)); fi
rm -rf "$nested_dir"
# A script outside scripts/ (core/) and a runbook in workflows/ count too.
other_dir="$(mktemp -d)"; mkdir -p "$other_dir/skills/d/core" "$other_dir/skills/d/workflows" "$other_dir/tests"
printf '%s\n' "$PY_MANIFEST" > "$other_dir/plugin.json"
printf '%b\nprint(1)\n' "$good_head" > "$other_dir/skills/d/core/search.py"; chmod 755 "$other_dir/skills/d/core/search.py"
printf 'print(1)\n' > "$other_dir/tests/fixture.py"
printf -- '---\nname: d\ndescription: "Use when exercising the Python floor check."\n---\n\n# D\n\nSee workflows/w.md.\n' > "$other_dir/skills/d/SKILL.md"
# shellcheck disable=SC2016
printf '# W\n\nuv run ${CLAUDE_SKILL_DIR}/core/search.py query\nuv run tests/fixture.py\n' > "$other_dir/skills/d/workflows/w.md"
other_out="$(run_validator fallback "$other_dir")"
if grep -qF 'starts uv in the session' < <(grep -F 'ERROR:' <<<"$other_out" | grep -F 'workflows/w.md:3'); then ((PASS++)); else
    echo "  FAIL [python-floor] a uv run of a core/ script in workflows/ warns"; ((FAIL++)); fi
if ! grep -qF 'workflows/w.md:4' <<<"$other_out"; then ((PASS++)); else
    echo "  FAIL [python-floor] a .py under tests/ is not a shipped script"; ((FAIL++)); fi
# An agent reads Markdown under any name in the skill, and the plugin's own files.
# agent_doc_case <path> <present|absent> <label>
agent_doc_case() {
    local rel="$1" want="$2" label="$3" hits
    mkdir -p "$(dirname "$other_dir/$rel")"
    # shellcheck disable=SC2016
    printf '# D\n\nuv run ${CLAUDE_PLUGIN_ROOT}/skills/d/core/search.py query\n' > "$other_dir/$rel"
    hits="$(grep -F 'ERROR:' <<<"$(run_validator fallback "$other_dir")" | grep -cF " $rel:3: ")"
    rm "$other_dir/$rel"
    if [[ "$want" == present && "$hits" == 1 || "$want" == absent && "$hits" == 0 ]]; then ((PASS++)); else
        echo "  FAIL [python-floor] $label: $hits finding(s)"; ((FAIL++)); fi
}
agent_doc_case skills/d/assets/jobs/create.md present "a uv run in assets/ of a skill is an error"
agent_doc_case skills/d/reference/targets/jira.md present "a uv run in reference/ of a skill is an error"
agent_doc_case skills/d/agent-briefs/maker.md present "a uv run in another directory of a skill is an error"
agent_doc_case skills/d/notes.md present "a uv run in a file next to SKILL.md is an error"
agent_doc_case skills/d/references/README.md present "a README.md below references/ is read"
agent_doc_case skills/d/references/templates/t.md present "a templates/ directory below references/ is read"
agent_doc_case assets/blocks/assess.md present "a uv run in assets/ of the plugin is an error, reported once"
agent_doc_case references/history.md present "a uv run in references/ of the plugin is an error"
agent_doc_case agents/browser.md present "a uv run in an agent prompt is an error"
agent_doc_case reference/r.md present "a uv run in reference/ of the plugin is an error"
agent_doc_case workflows/w2.md present "a uv run in workflows/ of the plugin is an error"
agent_doc_case skills/d/AGENTS.md absent "the AGENTS.md of a skill directory is for its developers"
agent_doc_case skills/d/CLAUDE.md absent "the CLAUDE.md of a skill directory is for its developers"
agent_doc_case skills/d/README.md absent "the README.md of a skill directory is for its developers"
agent_doc_case skills/d/CHANGELOG.md absent "the CHANGELOG.md of a skill directory is not read"
agent_doc_case skills/d/tests/t.md absent "tests/ of a skill is not read"
agent_doc_case skills/d/.hidden/h.md absent "a hidden directory of a skill is not read"
agent_doc_case skills/d/scripts/node_modules/p/n.md absent "node_modules/ is not read"
agent_doc_case skills/d/templates/t.md absent "templates/ of a skill is not read"
agent_doc_case skills/d/evals/e.md absent "evals/ of a skill is not read"
agent_doc_case docs/guide.md absent "docs/ of the repository is for people"
# SKILL.md itself is no second document of its skill.
cp "$other_dir/skills/d/SKILL.md" "$other_dir/SKILL.bak"
# shellcheck disable=SC2016
printf '\nuv run ${CLAUDE_SKILL_DIR}/core/search.py query\n' >> "$other_dir/skills/d/SKILL.md"
if [[ "$(grep -F 'ERROR:' <<<"$(run_validator fallback "$other_dir")" | grep -cF ' skills/d/SKILL.md:')" == 1 ]]; then ((PASS++)); else
    echo "  FAIL [python-floor] a finding in skills/d/SKILL.md is reported once"; ((FAIL++)); fi
mv "$other_dir/SKILL.bak" "$other_dir/skills/d/SKILL.md"
# The list of documents is longer than the arguments of one command may be: with a
# stack of 512 KB the limit is 128 KB, and 700 paths of 200 characters exceed it.
long_name="$(printf 'n%.0s' {1..200})"
mkdir -p "$other_dir/skills/d/notes"
for n in {1..700}; do : > "$other_dir/skills/d/notes/$long_name$n.md"; done
long_out="$(ulimit -s 512; run_validator fallback "$other_dir")"
if ! grep -qF 'did not finish' <<<"$long_out"; then ((PASS++)); else
    echo "  FAIL [python-floor] a long list of documents is read"; ((FAIL++)); fi
# shellcheck disable=SC2016
printf '# D\n\nuv run ${CLAUDE_SKILL_DIR}/core/search.py query\n' > "$other_dir/skills/d/notes/z.md"
long_out="$(ulimit -s 512; run_validator fallback "$other_dir")"
if grep -qF "ERROR:"$'\033[0m'" skills/d/notes/z.md:3: " <<<"$long_out"; then ((PASS++)); else
    echo "  FAIL [python-floor] a finding at the end of a long list is reported"; ((FAIL++)); fi
rm -rf "$other_dir/skills/d/notes"
# A scan that breaks off is an error, not a clean result.
mkdir -p "$other_dir/bin"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$2" = - ] && exit 1\nexec "%s" "$@"\n' "$(command -v python3)" > "$other_dir/bin/python3"
chmod 755 "$other_dir/bin/python3"
broken_out="$(FAKE_BIN="$other_dir/bin" run_validator fallback "$other_dir")"
if grep -qx 2 < <(grep -F 'ERROR:' <<<"$broken_out" | grep -cF 'did not finish'); then ((PASS++)); else
    echo "  FAIL [python-floor] a scan that breaks off is an error for the skill and the repository"; ((FAIL++)); fi
rm -r "${other_dir:?}/bin"
# So is a hooks.json that is no JSON, or JSON of another shape.
mkdir -p "$other_dir/hooks"
for broken_json in '{|hooks/hooks.json: ' '{"hooks": [1]}|AttributeError: '; do
    printf '%s' "${broken_json%|*}" > "$other_dir/hooks/hooks.json"
    broken_out="$(run_validator fallback "$other_dir")"
    if grep -qE "ERROR:.* ${broken_json#*|}.* did not finish" <<<"$broken_out"; then ((PASS++)); else
        echo "  FAIL [python-floor] an input that the scan cannot read is an error with its reason: ${broken_json%|*}"; ((FAIL++)); fi
done
rm -r "${other_dir:?}/hooks"
# A linked directory or file is read, and a file is reported once. A link that
# cannot be followed is an error, never a pass.
# link_case <link> <target> <directory of the file> <pattern> <count> <label>
rm -rf "${other_dir:?}/assets" "${other_dir:?}/docs" "${other_dir:?}/skills/d/assets"
link_case() {
    local link="$other_dir/$1" doc="$other_dir/$3" hits
    mkdir -p "$(dirname "$link")" "$doc"
    # shellcheck disable=SC2016
    printf '# D\n\nuv run ${CLAUDE_PLUGIN_ROOT}/skills/d/core/search.py query\n' > "$doc/a.md"
    # ln puts the link inside a directory of that name, and the case tests nothing.
    if [[ -e "$link" ]]; then echo "  FAIL link_case: $1 exists"; ((FAIL++)); return; fi
    ln -s "$2" "$link"
    hits="$(grep -F 'ERROR:' <<<"$(timeout 60 env PATH="$SHIM:$PATH" bash "$VALIDATOR" "$other_dir" 2>&1)" | grep -cE "$4")"
    rm "$link" "$doc/a.md"
    if [[ "$hits" == "$5" ]]; then ((PASS++)); else
        echo "  FAIL [python-floor] $6: $hits finding(s)"; ((FAIL++)); fi
}
link_case assets docs/assets docs/assets ' assets/a.md:3: ' 1 "a link to a directory that nothing else reads is followed"
link_case skills/d/linked ../../docs/assets docs/assets ' skills/d/linked/a.md:3: ' 1 "and so is one inside a skill"
link_case assets skills/d/notes skills/d/notes 'a.md:3: ' 1 "a link to a directory of a skill reports its file once"
link_case skills/d/more ../../reference reference 'a.md:3: ' 1 "a link from a skill to a directory of the plugin reports its file once"
link_case skills/d/workflows/l.md ../../../docs/assets/a.md docs/assets 'l.md:3: ' 1 "a linked file is read"
outside_dir="$(mktemp -d)"
link_case assets "$outside_dir" docs/assets ' assets: a link that leads nowhere, .* did not finish' 1 "a link out of the repository is an error"
link_case assets missing docs/assets ' assets: a link that leads nowhere, .* did not finish' 1 "a dangling link is an error"
link_case assets assets docs/assets ' assets: a link that leads nowhere, .* did not finish' 1 "a link to itself is an error"
link_case skills/d/workflows/up ../.. docs/assets ' skills/d/workflows/up: a link that leads nowhere, .* did not finish' 1 "a link to a directory above it ends and is an error"
rmdir "$outside_dir"
# link_error_count <pattern> <expected> <label> runs the validator on other_dir.
link_error_count() {
    local hits
    hits="$(grep -F 'ERROR:' <<<"$(timeout 60 env PATH="${FAKE_BIN:+$FAKE_BIN:}$SHIM:$PATH" bash "$VALIDATOR" "$other_dir" 2>&1)" | grep -cE "$1")"
    if [[ "$hits" == "$2" ]]; then ((PASS++)); else
        echo "  FAIL [python-floor] $3: $hits finding(s)"; ((FAIL++)); fi
}
unsafe_doc() {
    mkdir -p "$(dirname "$1")"
    # shellcheck disable=SC2016
    printf '# D\n\nuv run ${CLAUDE_PLUGIN_ROOT}/skills/d/core/search.py query\n' > "$1"
}
# Two directories that link to each other, and two links to one directory.
unsafe_doc "$other_dir/docs/a/x.md"; mkdir -p "$other_dir/docs/b"
ln -s ../b "$other_dir/docs/a/b"; ln -s ../a "$other_dir/docs/b/a"
ln -s docs/a "$other_dir/assets"; ln -s ../../docs/a "$other_dir/skills/d/again"
link_error_count '/x\.md:3: ' 1 "directories that link to each other end, and their file is reported once"
link_error_count 'did not finish' 0 "and they are no bad link"
rm -r "$other_dir/docs" "$other_dir/assets" "$other_dir/skills/d/again"
# A link to a whole skill shows neither its SKILL.md again nor its evals/.
mkdir -p "$other_dir/skills/e"
sed 's/^name: d$/name: e/' "$other_dir/skills/d/SKILL.md" > "$other_dir/skills/e/SKILL.md"
# shellcheck disable=SC2016
printf '\nuv run ${CLAUDE_PLUGIN_ROOT}/skills/d/core/search.py query\n' >> "$other_dir/skills/e/SKILL.md"
unsafe_doc "$other_dir/skills/e/evals/x.md"; ln -s ../e "$other_dir/skills/d/other"
link_error_count 'skills/(e|d/other)/[^ ]*\.md:[0-9]+: ' 1 "a link to a skill adds no finding"
# Outside skills/ no other owner shows its SKILL.md.
mkdir -p "$other_dir/extra"; mv "$other_dir/skills/e" "$other_dir/extra/e"
rm "$other_dir/skills/d/other"; ln -s ../../extra/e "$other_dir/skills/d/other"
link_error_count ' skills/d/other/SKILL\.md:[0-9]+: ' 1 "a linked skill outside skills/ is read"
rm -r "$other_dir/extra" "$other_dir/skills/d/other"
# Every bad link is named.
ln -s missing "$other_dir/assets"; ln -s missing "$other_dir/agents.tmp"
rm -rf "${other_dir:?}/workflows"; mv "$other_dir/agents.tmp" "$other_dir/workflows"
link_error_count ' (assets|workflows): a link that leads nowhere' 2 "each of two bad links to one target is an error"
rm "$other_dir/assets" "$other_dir/workflows"
# A file list that could not be made is an error, also when the scan itself works.
mkdir -p "$other_dir/bin"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$5" = "agents assets reference references workflows" ] && exit 1\nexec "%s" "$@"\n' "$(command -v python3)" > "$other_dir/bin/python3"
chmod 755 "$other_dir/bin/python3"
FAKE_BIN="$other_dir/bin" link_error_count 'its files cannot be read .* did not finish' 2 "a file list that breaks off is an error"
rm -r "${other_dir:?}/bin"
# A byte order mark in hooks.json is no broken file.
mkdir -p "$other_dir/hooks"; printf '\357\273\277{"hooks": {}}' > "$other_dir/hooks/hooks.json"
link_error_count 'did not finish' 0 "a hooks.json with a byte order mark is read"
rm -r "${other_dir:?}/hooks"
# In a repository whose root is the skill, its files are reported once, docs/ not at all.
mv "$other_dir/skills/d/SKILL.md" "$other_dir/SKILL.md"
agent_doc_case assets/a.md present "a root skill reports its assets/ once"
agent_doc_case docs/guide.md absent "a root skill does not take in docs/"
# The path of the repository may end in a slash.
unsafe_doc "$other_dir/assets/a.md"
if grep -qF ' assets/a.md:3: ' <<<"$(run_validator fallback "$other_dir/" | grep -F 'ERROR:')"; then ((PASS++)); else
    echo "  FAIL [python-floor] a root skill given with a trailing slash is read"; ((FAIL++)); fi
rm "$other_dir/assets/a.md"
# bash 5.2 and later replace an & in the replacement text of ${var/pat/rep}.
amp_dir="$other_dir&x"; mv "$other_dir" "$amp_dir"; other_dir="$amp_dir"
agent_doc_case references/r.md present "an & in the path of the repository does not hide its files"
# A finding in SKILL.md itself is reported once.
# shellcheck disable=SC2016
printf '\nuv run ${CLAUDE_SKILL_DIR}/skills/d/core/search.py query\n' >> "$other_dir/SKILL.md"
if [[ "$(grep -F 'ERROR:' <<<"$(run_validator fallback "$other_dir")" | grep -cF ' SKILL.md:')" == 1 ]]; then ((PASS++)); else
    echo "  FAIL [python-floor] a finding in SKILL.md is reported once"; ((FAIL++)); fi
# --project counts only where Claude Code replaces the placeholder in its path.
printf '[project]\nname = "x"\nversion = "1"\nrequires-python = ">=3.11"\n' > "$other_dir/pyproject.toml"
# shellcheck disable=SC2016
printf '# D\n\nuv run --project "${CLAUDE_SKILL_DIR}" python "${CLAUDE_SKILL_DIR}/skills/d/core/search.py" query\n' > "$other_dir/agents/s.md"
root_out="$(run_validator fallback "$other_dir")"; rm "$other_dir/agents/s.md"
if grep -qF "ERROR:"$'\033[0m'" agents/s.md:3: " <<<"$root_out"; then ((PASS++)); else
    echo "  FAIL [python-floor] --project with the skill variable in agents/"; ((FAIL++)); fi
# shellcheck disable=SC2016
if [[ "$(grep -F ' agents/s.md:3: uses' <<<"$root_out" | grep -cF '(in agents/*.md write ${CLAUDE_PLUGIN_ROOT}/skills/<name> instead)')" == 1 ]]; then ((PASS++)); else
    echo "  FAIL [placeholder] a root skill reports a missing note once"; ((FAIL++)); fi
for project_case in commands/c.md:absent agents/a.md:absent assets/a.md:present references/r.md:present; do
    project_doc="${project_case%:*}"; project_got=absent; mkdir -p "$(dirname "$other_dir/$project_doc")"
    # shellcheck disable=SC2016
    printf '# D\n\nuv run --project "${CLAUDE_PLUGIN_ROOT}" python "${CLAUDE_PLUGIN_ROOT}/skills/d/core/search.py" query\n' > "$other_dir/$project_doc"
    if grep -qF "ERROR:"$'\033[0m'" $project_doc:3: " <<<"$(run_validator fallback "$other_dir")"; then project_got=present; fi
    if [[ "$project_got" == "${project_case#*:}" ]]; then ((PASS++)); else
        echo "  FAIL [python-floor] --project in $project_doc: $project_got"; ((FAIL++)); fi
    rm "$other_dir/$project_doc"
done
rm "$other_dir/pyproject.toml"
# shellcheck disable=SC2016
sed -i '/core\/search.py query$/d' "$other_dir/SKILL.md"
mv "$other_dir/SKILL.md" "$other_dir/skills/d/SKILL.md"
# A direct start is an error as well.
# shellcheck disable=SC2016
printf '# W\n\n"${CLAUDE_SKILL_DIR}/core/search.py" query\n' > "$other_dir/skills/d/workflows/w.md"
other_out="$(run_validator fallback "$other_dir")"
other_out="$(grep -F 'ERROR:' <<<"$other_out")"
if grep -qF 'starts a shipped script by its path' <<<"$other_out"; then ((PASS++)); else
    echo "  FAIL [python-floor] a direct start is an error"; ((FAIL++)); fi
rm -rf "$other_dir"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'Run ``uv run ${CLAUDE_SKILL_DIR}/scripts/x.py``.' 'starts uv in the session' present \
    "a uv run in a double-backtick code span warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'Run `uv run ${CLAUDE_SKILL_DIR}/scripts/x.py'$'\n''  --help`.' 'starts uv in the session' present \
    "a uv run in a code span that closes on the next line warns"
# A quoted or escaped operator is an argument, never a separator.
fenced_semi=$'```bash\nprintf \'%s\\n\' \';\' ./scripts/x.py --help\n```'
py_case 755 "$good_head" "$fenced_semi" 'starts a shipped script by its path' absent \
    "a quoted ; before a script path is an argument"
# echo and printf print a quoted command line; they do not run it.
fenced_printf=$'```bash\nprintf \'%s\\n\' \'./scripts/x.py --help\'\n```'
py_case 755 "$good_head" "$fenced_printf" 'starts a shipped script by its path' absent \
    "a command line that printf prints is no start"
# An escaped space continues the word, so its # starts no comment.
fenced_hash=$'```bash\necho note\\ #tag; ./scripts/x.py --help\n```'
py_case 755 "$good_head" "$fenced_hash" 'starts a shipped script by its path' present \
    "a # after an escaped space does not hide the next command"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX VIRTUAL_ENV=demo uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' present \
    "VIRTUAL_ENV set again after env -u warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" '(PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11")) && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"' 'starts uv in the session' present \
    "PY assigned in a ( ... ) subshell does not reach the next command"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && (env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py")' 'starts uv in the session' absent \
    "a ( ... ) subshell sees the PY of the commands before it"
# shellcheck disable=SC2016
py_case 755 "$good_head" '"${CLAUDE_SKILL_DIR}/scripts/sync.v2.py" --help' 'starts a shipped script by its path' present \
    "a direct start of a script with a dot in its name warns" sync.v2.py
deep_line="$(printf '%.0s(' {1..3000})"
py_case 755 "$good_head" "$deep_line"$'\n\n'"$uv_line" 'starts uv in the session' present \
    "a line nested too deep for the parser does not stop the scan"
# shellcheck disable=SC2016
py_case 755 "$good_head" '"${CLAUDE_SKILL_DIR}/scripts/x.py" --help' 'SKILL.md:10: ${CLAUDE_SKILL_DIR}/scripts/x.py --help - starts a shipped script by its path' present \
    "a direct start by path warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'Show the options with `"${CLAUDE_SKILL_DIR}/scripts/x.py" --help`.' 'starts a shipped script by its path' present \
    "a direct start in inline code warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'The `${CLAUDE_SKILL_DIR}/scripts/x.py` script reads the file.' 'starts a shipped script by its path' absent \
    "a path alone in inline code is a mention"
# shellcheck disable=SC2016
py_case 755 "$good_head" '`scripts/x.py` validates the run.' 'starts a shipped script by its path' absent \
    "a relative path in inline code is a mention"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py" --help' 'starts a shipped script by its path' absent \
    "the two-step form is no direct start"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run --python 3.12 python ${CLAUDE_SKILL_DIR}/scripts/x.py' 'starts uv in the session' present \
    "uv run --python X python warns as an agent call"
py_case 755 "$good_head" 'uv run ./scripts/guard.py' 'starts uv in the session' absent \
    "a uv run of a script the repository does not ship is quiet"
# Another skill's script through a variable, a placeholder or a path out of
# the skill (skill-repo-skill#525); copied from netresearch-jira-skill.
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run $SCRIPTS/core/jira-search.py query "key = X-1"' 'starts uv in the session' present \
    "a uv run of another skill's script through a variable warns"
py_case 755 "$good_head" 'uv run <JIRA>/workflow/jira-transition.py list X-1' 'starts uv in the session' present \
    "a uv run of another skill's script through a placeholder warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run ${CLAUDE_SKILL_DIR}/../matrix-communication/scripts/matrix-send.py "#room" hi' 'starts uv in the session' present \
    "a uv run of a script outside the skill directory warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" $SCRIPTS/core/jira-search.py query' 'starts uv in the session' absent \
    "the two-step form of another skill's script is quiet"
# uv run --project DIR python SCRIPT uses the project of DIR (measured with uv
# 0.14.0); the line is the one of coding_agent_cli_toolset's cli-tools skill.
# proj_case <pyproject content|-> <line> <present|absent> <label> [reference file] [pattern]
proj_case() {
    local toml="$1" line="$2" want="$3" label="$4" dir out pat got=absent
    dir="$(mktemp -d)"; mkdir -p "$dir/skills/d"
    printf '%s\n' "$PY_MANIFEST" > "$dir/plugin.json"
    printf 'print(1)\n' > "$dir/audit.py"
    if [[ "$toml" != - ]]; then printf '%b\n' "$toml" > "$dir/pyproject.toml"; fi
    printf -- '---\nname: d\ndescription: "Use when exercising the uv start check."\n---\n\n# D\n\n%s\n' "$line" > "$dir/skills/d/SKILL.md"
    if [[ -n "${5:-}" ]]; then
        mkdir -p "$dir/skills/d/references"
        mv "$dir/skills/d/SKILL.md" "$dir/skills/d/references/$5"
        printf -- '---\nname: d\ndescription: "Use when exercising the uv start check."\n---\n\n# D\n\nSee references/%s.\n' "$5" > "$dir/skills/d/SKILL.md"
    fi
    out="$(run_validator fallback "$dir")"
    rm -rf "$dir"
    grep -qF 'Validation Summary' <<<"$out" || got=aborted
    # An accepted line must be free of every finding of the Python checks.
    if [[ "$want" == present ]]; then pat="${6:-starts uv in the session}"; else pat='SKILL.md:[0-9]+: '; fi
    if [[ "$got" != aborted ]] && grep -qE "$pat" <<<"$out"; then got=present; fi
    if [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL [uv-project] $label: expected $want, got $got"; ((FAIL++)); fi
    return 0
}
project='[project]\nname = "p"\nversion = "0"\nrequires-python = ">=3.11"'
# shellcheck disable=SC2016
proj_case "$project" '`uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py`,' absent \
    "uv run --project of the plugin with python is quiet"
# shellcheck disable=SC2016
proj_case "$project" 'uv run --offline --project="${CLAUDE_PLUGIN_ROOT}" python3 "${CLAUDE_PLUGIN_ROOT}/audit.py"' absent \
    "the --project= form with --offline is quiet"
# shellcheck disable=SC2016
proj_case "$project" 'uv run --project ${CLAUDE_SKILL_DIR}/../.. ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--project without python is reported"
# shellcheck disable=SC2016
proj_case - 'uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--project of a directory without pyproject.toml is reported"
# shellcheck disable=SC2016
proj_case "$project"'\n[tool.uv]\nmanaged = false' 'uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--project of an unmanaged project is reported"
# shellcheck disable=SC2016
proj_case "$project" 'uv run --isolated --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--isolated next to --project is reported"
# shellcheck disable=SC2016
proj_case "$project" 'uv run --project . python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--project of the session's directory is reported"
# shellcheck disable=SC2016
proj_case "$project" 'uv run --project ${CLAUDE_SKILL_DIR}/../../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--project above the repository is reported"
# shellcheck disable=SC2016
proj_case - 'env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory "${CLAUDE_SKILL_DIR}" "${CLAUDE_SKILL_DIR}/../../audit.py"' absent \
    "--directory of the skill with a clean environment is quiet"
# shellcheck disable=SC2016
proj_case - 'uv run --directory "${CLAUDE_SKILL_DIR}" "${CLAUDE_SKILL_DIR}/../../audit.py"' present \
    "--directory with an active VIRTUAL_ENV possible is reported"
# shellcheck disable=SC2016
proj_case - 'env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory "$PWD" "${CLAUDE_SKILL_DIR}/../../audit.py"' present \
    "--directory of the session's directory is reported"
# shellcheck disable=SC2016
proj_case "$project" 'UV_NO_PROJECT=1 uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "a UV_ assignment in front of --project is reported"
# shellcheck disable=SC2016
proj_case "$project"'\ntool.uv.managed = false' 'uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "managed = false as a dotted key is reported"
# shellcheck disable=SC2016
proj_case - 'env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory "${CLAUDE_SKILL_DIR}" --python "$PWD/.venv/bin/python" "${CLAUDE_SKILL_DIR}/../../audit.py"' present \
    "a --python path next to --directory is reported"
# shellcheck disable=SC2016
proj_case - 'env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory "${CLAUDE_SKILL_DIR}" --python .. "${CLAUDE_SKILL_DIR}/../../audit.py"' present \
    "a --python directory of dots is no version"
# shellcheck disable=SC2016
proj_case - 'env -u VIRTUAL_ENV -u CONDA_PREFIX UV_PYTHON=.venv uv run --directory "${CLAUDE_SKILL_DIR}" "${CLAUDE_SKILL_DIR}/../../audit.py"' present \
    "a UV_ assignment in front of --directory is reported"
# shellcheck disable=SC2016
proj_case - '`"command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --python \">=3.11\" --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/audit.py\""`' absent \
    "a hook command with a --python version is quiet"
# shellcheck disable=SC2016
proj_case - '`"command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --python \"$PWD/.venv/bin/python\" --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/audit.py\""`' present \
    "a hook command with a --python path is reported"
# shellcheck disable=SC2016
proj_case - '`"command": "env -u VIRTUAL_ENV -u CONDA_PREFIX UV_PYTHON=.venv uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/audit.py\""`' present \
    "a hook command with a UV_ assignment is reported"
# shellcheck disable=SC2016
proj_case "$project" 'Run `uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py` to list, or `uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py` again.' absent \
    "two accepted calls in one sentence are quiet"
# shellcheck disable=SC2016
proj_case "$project" 'Never set `UV_PYTHON=x`; instead of `uv run`, use `uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py`.' absent \
    "other commands named before an accepted call do not matter"
# shellcheck disable=SC2016
proj_case "$project" '`"command": "uv run --project \"${CLAUDE_PLUGIN_ROOT}\" python \"${CLAUDE_PLUGIN_ROOT}/audit.py\""`' absent \
    "an accepted call in a JSON string is quiet"
# shellcheck disable=SC2016
proj_case "${project/3.11/3.10}" 'uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--project of a project that allows Python 3.10 is reported" "" 'start Python scripts with uv'
# shellcheck disable=SC2016
proj_case '[project]\nname = "p"\nversion = "0"' 'uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--project of a project without requires-python is reported" "" 'start Python scripts with uv'
# shellcheck disable=SC2016
proj_case "$project"'\n[tool.uv]\n"managed" = false' 'uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "managed = false with a quoted key is reported"
# shellcheck disable=SC2016
proj_case "$project" 'uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--project in a reference named SKILL.md is reported" SKILL.md
# In a reference the variable stays unset, and DIR becomes /../.. there.
# shellcheck disable=SC2016
proj_case "$project" 'uv run --project ${CLAUDE_SKILL_DIR}/../.. python ${CLAUDE_SKILL_DIR}/../../audit.py' present \
    "--project in a reference file is reported" r.md
# Recorded terminal output, shaped like it-maintenance-skill's traefik-update.md.
proj_case - $'```\nbjoern@kubuntu ~ → uv run <skill-base>/audit.py\nverified\n```' absent \
    "a line with a host prompt is recorded output"
proj_case - $'```\n[me@host dir]$ uv run <skill-base>/audit.py\n(venv) me@host:~/x$ uv run <skill-base>/audit.py\nme@host:~/x (main)$ uv run <skill-base>/audit.py\nme@host:/# python3 <skill-base>/audit.py\n```' absent \
    "the common bash prompts are recorded output"
proj_case - $'```\nnpm@11 > log; uv run <skill-base>/audit.py\n```' present \
    "a redirection after a name@version is no prompt"
proj_case - $'```\n$ uv run <skill-base>/audit.py\n```' present \
    "a bare dollar prompt is still an instruction"
proj_case - $'```\nssh me@host uv run <skill-base>/audit.py\n```' present \
    "a host name inside a command is no prompt"
# The PowerShell form (skill-repo-skill#526), shaped like retro-skill's workflow.md.
ps_clean='Remove-Item Env:VIRTUAL_ENV, Env:CONDA_PREFIX -ErrorAction Ignore'
# shellcheck disable=SC2016
ps_find='$py = uv python find --system --directory $skillDir '"'"'>=3.11'"'"''
# shellcheck disable=SC2016
ps_guard='if ($LASTEXITCODE -ne 0) { throw '"'"'uv found no Python 3.11 or later'"'"' }'
# shellcheck disable=SC2016
ps_run='uv run --python $py "$skillDir\scripts\x.py" --help'
ps_block() { printf '```%s\n' "$1"; shift; printf '%s\n' "$@"; printf '```'; }
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run ${CLAUDE_PLUGIN_ROOT}/scripts/example.py' 'starts uv in the session' absent \
    "a uv run of an example script in the plugin's own directory is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" 'uv run ${CLAUDE_PLUGIN_ROOT}/../other/scripts/y.py' 'starts uv in the session' present \
    "a uv run of a script above the plugin root warns"
py_case 755 "$good_head" "$(ps_block powershell "$ps_clean" "$ps_find" "$ps_guard" "$ps_run")" 'starts uv in the session' absent \
    "the PowerShell form is quiet"
# shellcheck disable=SC2016
py_case 755 "$good_head" "$(ps_block powershell '"${CLAUDE_SKILL_DIR}/scripts/x.py" --help')" 'starts a shipped script by its path' present \
    "a direct start in a PowerShell block is still checked"
# shellcheck disable=SC2016
py_case 755 "$good_head" "$(ps_block powershell "$ps_clean" '$py = uv python find --system '"'"'>=3.11'"'"'' "$ps_guard" "$ps_run")" 'starts uv in the session' present \
    "a PowerShell lookup without --directory warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" "$(ps_block powershell "$ps_clean"'; uv run "$skillDir\scripts\x.py"')" 'starts uv in the session' present \
    "a PowerShell uv run after Remove-Item on the same line warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" "$(ps_block powershell "$ps_clean" "$ps_find" "$ps_guard" '$py = '"''" "$ps_run")" 'starts uv in the session' present \
    "a PowerShell uv run after the variable is reassigned warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" "$(ps_block powershell "$ps_clean" "$ps_find" "$ps_guard" '& "${CLAUDE_SKILL_DIR}/scripts/x.py" --help; '"$ps_run")" 'starts a shipped script by its path' present \
    "a direct start before a valid PowerShell uv run on one line warns"
py_case 755 "$good_head" "$(ps_block powershell "$ps_clean" "$ps_find" 'Write-Host found' "$ps_guard" "$ps_run")" 'starts uv in the session' present \
    "a statement between the PowerShell lookup and the throw warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" "$(ps_block powershell "$ps_clean" "$ps_find" "$ps_guard" '${py} = '"''" "$ps_run")" 'starts uv in the session' present \
    "a PowerShell uv run after a braced reassignment warns"
py_case 755 "$good_head" "$(ps_block powershell 'uv run "<JIRA>/workflow/jira-transition.py" list X-1')" 'starts uv in the session' present \
    "a PowerShell uv run of a placeholder path warns"
py_case 755 "$good_head" "$(ps_block powershell 'uv run .\tools\mine.py')" 'starts uv in the session' present \
    "a PowerShell uv run of a script the repository does not ship warns"
py_case 755 "$good_head" "$(ps_block pwsh "$ps_clean" "$ps_find" "$ps_run")" 'starts uv in the session' present \
    "the PowerShell form without the throw line warns"
py_case 755 "$good_head" "$(ps_block powershell "$ps_find" "$ps_guard" "$ps_run")" 'starts uv in the session' present \
    "the PowerShell form without Remove-Item warns"
py_case 755 "$good_head" "$(ps_block powershell "$ps_find" "$ps_clean" "$ps_guard" "$ps_run")" 'starts uv in the session' present \
    "the PowerShell form with Remove-Item after the find warns"
# shellcheck disable=SC2016
py_case 755 "$good_head" "$(ps_block powershell "$ps_clean" "$ps_find" "$ps_guard" 'uv run --python $other "$skillDir\scripts\x.py"')" 'starts uv in the session' present \
    "a PowerShell uv run naming another variable warns"
# shellcheck disable=SC2016  # the backticks are Markdown, not command substitution
py_case 755 "$good_head" 'Rerun it with `uv run x.py`.' 'starts uv in the session' absent \
    "a bare script name without a directory is quiet for uv run too"
# A directory named like a script must not crash the scan and drop the other findings.
dir_dir="$(mktemp -d)"; mkdir -p "$dir_dir/skills/d/scripts/bad.py"
printf '%s\n' "$PY_MANIFEST" > "$dir_dir/plugin.json"
printf '%b' "$PY_PLAIN" > "$dir_dir/skills/d/scripts/x.py"; chmod 755 "$dir_dir/skills/d/scripts/x.py"
printf -- '---\nname: d\ndescription: "Use when exercising the Python floor check."\n---\n\n# D\n\nRun x.py.\n' > "$dir_dir/skills/d/SKILL.md"
dir_out="$(run_validator fallback "$dir_dir")"
rm -rf "$dir_dir"
if grep -qF 'scripts/x.py: no requires-python' <<<"$dir_out"; then ((PASS++)); else
    echo "  FAIL [python-floor] a directory named scripts/bad.py hides the other findings"; ((FAIL++)); fi

# Claude Code replaces ${CLAUDE_SKILL_DIR} only in SKILL.md. A file under
# references/, workflows/ or templates/ says so before its first use (skill-repo-skill#532).
echo "== Placeholder note in reference files (skill-repo-skill#532) =="
# ref_case <file under the skill> <content> <present|absent> <label> [pattern]
ref_case() {
    local file="$1" content="$2" want="$3" label="$4" pat="${5:-which Claude Code replaces only in SKILL.md}" dir out got=absent
    dir="$(mktemp -d)"; mkdir -p "$dir/skills/d/$(dirname "$file")"
    printf '%s\n' "$PY_MANIFEST" > "$dir/plugin.json"
    printf -- '---\nname: d\ndescription: "Use when exercising the placeholder check."\n---\n\n# D\n\nSee references/r.md.\n' > "$dir/skills/d/SKILL.md"
    printf '%s\n' "$content" > "$dir/skills/d/$file"
    out="$(run_validator fallback "$dir")"
    rm -rf "$dir"
    # A run that aborts prints no summary, and its missing finding proves nothing.
    grep -qF 'Validation Summary' <<<"$out" || got=aborted
    out="$(grep -F 'WARNING' <<<"$out")"
    if [[ "$got" != aborted ]] && grep -qF -- "$pat" <<<"$out"; then got=present; fi
    if [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL [placeholder] $label: expected $want, got $got"; ((FAIL++)); fi
    return 0
}
# The command is the one typo3-docs-skill#212 documents in a reference.
# shellcheck disable=SC2016
ref_cmd="$(printf '```bash\n%s\n```' "$two_step")"
# shellcheck disable=SC2016
ref_note='> Replace `${CLAUDE_SKILL_DIR}` with the path that Claude Code prints as "Base directory for this skill".'
ref_case references/r.md "$ref_cmd" present "a command in a reference without the note warns" 'skills/d/references/r.md:2: uses'
ref_case workflows/w.md "$ref_cmd" present "a command in workflows/ without the note warns"
ref_case assets/a.md "$ref_cmd" present "a command in assets/ without the note warns" 'skills/d/assets/a.md:2: uses'
ref_case assets/a.md "$ref_note"$'\n\n'"$ref_cmd" absent "a command in assets/ after the note is quiet"
ref_case ../../assets/a.md "$ref_cmd" present "a command in assets/ of the plugin without the note warns" ' assets/a.md:2: uses'
ref_case evals/e.md "$ref_cmd" absent "evals/ of a skill needs no note"
ref_case references/topic/r.md "$ref_cmd" present "a command in a references/ subdirectory without the note warns"
ref_case templates/t.md "$ref_cmd" present "a command in templates/ without the note warns"
ref_case SKILL.md "$ref_cmd" absent "SKILL.md needs no note"
ref_case templates/SKILL.md "$ref_cmd" absent "a template of a SKILL.md needs no note"
ref_case references/r.md "$ref_note"$'\n\n'"$ref_cmd" absent "the note before the command is enough"
ref_case references/r.md "$ref_cmd"$'\n\n'"$ref_note" present "a note after the first command warns"
# shellcheck disable=SC2016
ref_case references/r.md '```markdown'$'\n'"$ref_note"$'\n''```'$'\n\n'"$ref_cmd" present "a note that is only an example in a code block warns"
# shellcheck disable=SC2016
ref_case references/r.md $'> Write the path from "Base directory for\n> this skill" in its place.\n\n'"$ref_cmd" absent "a note wrapped inside the quoted phrase counts"
ref_case references/r.md $'> Write the path from "Base directory for \r\n> this skill" in its place.\r\n\r\n'"$ref_cmd" absent "a wrapped note with trailing blanks and CRLF counts"
# shellcheck disable=SC2016
ref_case references/r.md 'Set `$CLAUDE_SKILL_DIRECTORY/config` first.' absent "a longer variable name is another variable"
# shellcheck disable=SC2016
ref_case references/r.md 'Read `${CLAUDE_SKILL_DIR}/config/x.yaml` first.' present "a path in inline code warns"
# shellcheck disable=SC2016
ref_case references/r.md 'Set `$CLAUDE_SKILL_DIR/config` first.' present "the form without braces warns"
# shellcheck disable=SC2016
ref_case references/r.md 'Claude Code replaces `${CLAUDE_SKILL_DIR}` in SKILL.md.' absent "naming the placeholder alone is a mention"
# shellcheck disable=SC2016
ref_case references/r.md 'Grant `Bash(bash ${CLAUDE_SKILL_DIR}/scripts/*)` in the frontmatter.' absent "an allowed-tools rule is a mention"

# The crash itself came from a slash command, outside the skill directory.
cmd_dir="$(mktemp -d)"; mkdir -p "$cmd_dir/skills/d/scripts" "$cmd_dir/commands"
printf '%s\n' "$PY_MANIFEST" > "$cmd_dir/plugin.json"
printf -- '---\nname: d\ndescription: "Use when exercising the Python floor check."\n---\n\n# D\n\nRun detect-mechanical.py.\n' > "$cmd_dir/skills/d/SKILL.md"
printf '%b\nprint(1)\n' "$good_head" > "$cmd_dir/skills/d/scripts/detect-mechanical.py"; chmod 755 "$cmd_dir/skills/d/scripts/detect-mechanical.py"
# shellcheck disable=SC2016,SC1003
printf '%s\n' '---' 'description: "x"' '---' '' 'python3 ${CLAUDE_PLUGIN_ROOT}/skills/retro/scripts/detect-mechanical.py \' '  --transcript-file "$TF"' > "$cmd_dir/commands/retro.md"
cmd_out="$(cd "$cmd_dir" && PATH="$SHIM:$PATH" bash "$VALIDATOR" . 2>&1)"
rm -rf "$cmd_dir"
# shellcheck disable=SC2016
if grep -qF 'commands/retro.md:5: python3 ${CLAUDE_PLUGIN_ROOT}/skills/retro/scripts/detect-mechanical.py - start Python' <<<"$cmd_out"; then ((PASS++)); else
    echo "  FAIL [python-floor] a python3 call in commands/*.md warns, run as 'validate-skill.sh .'"; ((FAIL++)); fi

# The same holds for a slash command that starts a skill script through uv.
cu_dir="$(mktemp -d)"; mkdir -p "$cu_dir/skills/d/scripts" "$cu_dir/commands"
printf '%s\n' "$PY_MANIFEST" > "$cu_dir/plugin.json"
printf -- '---\nname: d\ndescription: "Use when exercising the Python floor check."\n---\n\n# D\n\nRun x.py.\n' > "$cu_dir/skills/d/SKILL.md"
printf '%b\nprint(1)\n' "$good_head" > "$cu_dir/skills/d/scripts/x.py"; chmod 755 "$cu_dir/skills/d/scripts/x.py"
# shellcheck disable=SC2016
printf '%s\n' '---' 'description: "x"' '---' '' 'uv run "${CLAUDE_PLUGIN_ROOT}/skills/d/scripts/x.py" --flag' > "$cu_dir/commands/run.md"
cu_out="$(cd "$cu_dir" && PATH="$SHIM:$PATH" bash "$VALIDATOR" . 2>&1)"
rm -rf "$cu_dir"
# shellcheck disable=SC2016
if grep -qF 'commands/run.md:5: uv run ${CLAUDE_PLUGIN_ROOT}/skills/d/scripts/x.py --flag - starts uv in the session' <<<"$cu_out"; then ((PASS++)); else
    echo "  FAIL [agent-uv] a plain uv run in commands/*.md warns, run as 'validate-skill.sh .'"; ((FAIL++)); fi

# Hooks start root scripts/ on every matching tool call. The command is copied
# from data-tools-skill's hooks/hooks.json. A root script hooks.json does not
# name is a maintenance tool and is not checked.
hk_dir="$(mktemp -d)"; mkdir -p "$hk_dir/skills/d" "$hk_dir/scripts" "$hk_dir/hooks"
printf '%s\n' "$PY_MANIFEST" > "$hk_dir/plugin.json"
# shellcheck disable=SC2016
printf -- '---\nname: d\ndescription: "Use when exercising the Python floor check."\n---\n\n# D\n\nRun:\n\npython3 ${CLAUDE_PLUGIN_ROOT}/scripts/maint.py\n' > "$hk_dir/skills/d/SKILL.md"
for n in pre_bash_structured_warn.py maint.py; do
    printf '%b' "$PY_PLAIN" > "$hk_dir/scripts/$n"; chmod 755 "$hk_dir/scripts/$n"
done
# shellcheck disable=SC2016
printf '%s\n' '{"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [' \
    '  {"type": "command", "command": "python3 ${CLAUDE_PLUGIN_ROOT}/scripts/pre_bash_structured_warn.py"},' \
    '  {"type": "command", "command": "python3 ${CLAUDE_PLUGIN_ROOT}/hooks/qa_gate_hook.py"},' \
    '  {"type": "command", "command": "uv run ${CLAUDE_PLUGIN_ROOT}/hooks/floored_hook.py"},' \
    '  {"type": "command", "command": "python3 \"${CLAUDE_PLUGIN_ROOT}/scripts/pre_bash_structured_warn.py\" --x"}' \
    ']}]}}' > "$hk_dir/hooks/hooks.json"
# 100644, as in it-maintenance-skill: a hook needs no executable bit. The second
# one declares the floor; not executable, its python3 shebang is never used.
printf '%b' "$PY_PLAIN" > "$hk_dir/hooks/qa_gate_hook.py"; chmod 644 "$hk_dir/hooks/qa_gate_hook.py"
printf '%b\nprint(1)\n' "${good_head/-S uv run --script/python3}" > "$hk_dir/hooks/floored_hook.py"; chmod 644 "$hk_dir/hooks/floored_hook.py"
hk_out="$(cd "$hk_dir" && PATH="$SHIM:$PATH" bash "$VALIDATOR" . 2>&1)"
rm -rf "$hk_dir"
# shellcheck disable=SC2016
for want in 'hooks/hooks.json:2: python3 ${CLAUDE_PLUGIN_ROOT}/scripts/pre_bash_structured_warn.py - start Python' \
            'scripts/pre_bash_structured_warn.py: no requires-python' \
            'hooks/hooks.json:3: python3 ${CLAUDE_PLUGIN_ROOT}/hooks/qa_gate_hook.py - start Python' \
            'hooks/qa_gate_hook.py: no requires-python' \
            'hooks/hooks.json:5: python3 ${CLAUDE_PLUGIN_ROOT}/scripts/pre_bash_structured_warn.py - start Python' \
            'skills/d/SKILL.md:10: python3 ${CLAUDE_PLUGIN_ROOT}/scripts/maint.py - start Python'; do
    if grep -qF -- "$want" <<<"$hk_out"; then ((PASS++)); else
        echo "  FAIL [python-floor] hooks and root scripts: expected '$want'"; ((FAIL++)); fi
done
# The fixture's commands are unquoted, so the quoting check names this file too.
# Its uv call lacks --directory, so the uv directory check names it as well.
if grep -qvF 'keep uv' < <(grep -F 'hooks/floored_hook.py' <<<"$hk_out" | grep -vF 'put the placeholder'); then
    echo "  FAIL [python-floor] a non-executable hook script with the floor got a warning"; ((FAIL++)); else ((PASS++)); fi
if grep -qF 'scripts/maint.py: no requires-python' <<<"$hk_out"; then
    echo "  FAIL [python-floor] a root script hooks.json does not name was checked"; ((FAIL++)); else ((PASS++)); fi
# hooks.json has its own rule (VENV); its uv run of a shipped hook script must
# not get the agent-call warning as well.
if grep -qF 'starts uv in the session' < <(grep -F 'hooks/hooks.json' <<<"$hk_out"); then
    echo "  FAIL [agent-uv] hooks.json got the agent-call warning; it has its own rule"; ((FAIL++)); else ((PASS++)); fi

# Root SKILL.md layout, as in pagerangers-skill: repo/scripts is the skill's
# scripts/, and a 100644 hook script there still needs the floor.
rs_dir="$(mktemp -d)"; mkdir -p "$rs_dir/scripts" "$rs_dir/hooks"
printf '%s\n' "$PY_MANIFEST" > "$rs_dir/plugin.json"
printf -- '---\nname: d\ndescription: "Use when exercising the Python floor check."\n---\n\n# D\n\nRun detect_credentials.py.\n' > "$rs_dir/SKILL.md"
printf '%b' "$PY_PLAIN" > "$rs_dir/scripts/detect_credentials.py"; chmod 644 "$rs_dir/scripts/detect_credentials.py"
printf '%b' "$PY_PLAIN" > "$rs_dir/scripts/helper.py"; chmod 644 "$rs_dir/scripts/helper.py"
# shellcheck disable=SC2016
printf '%s\n' '{"hooks": {"UserPromptSubmit": [{"hooks": [{"type": "command", "command": "uv run ${CLAUDE_PLUGIN_ROOT}/scripts/detect_credentials.py"}]}]}}' > "$rs_dir/hooks/hooks.json"
rs_out="$(cd "$rs_dir" && PATH="$SHIM:$PATH" bash "$VALIDATOR" . 2>&1)"
rm -rf "$rs_dir"
if [[ "$(grep -cF 'scripts/detect_credentials.py: no requires-python' <<<"$rs_out")" -eq 1 ]]; then ((PASS++)); else
    echo "  FAIL [python-floor] root SKILL.md: a 100644 hook script is reported once"; ((FAIL++)); fi
if grep -qF 'scripts/helper.py' <<<"$rs_out"; then
    echo "  FAIL [python-floor] root SKILL.md: a 100644 module hooks.json does not name was checked"; ((FAIL++)); else ((PASS++)); fi
# The Python floor is an error, not a warning: read the severity, not the wording.
if grep -qF 'ERROR:' < <(grep -F 'scripts/detect_credentials.py: no requires-python' <<<"$rs_out"); then ((PASS++)); else
    echo "  FAIL [python-floor] a script without the floor is reported as an ERROR"; ((FAIL++)); fi

echo "== Hook commands quote their path placeholders =="
# Case one is github-release-skill's guard command before #204 quoted it: under
# a plugin root with a space, uv could not open the script and exited 2.
q_dir="$(mktemp -d)"; mkdir -p "$q_dir/skills/d" "$q_dir/hooks"
printf '%s\n' "$PY_MANIFEST" > "$q_dir/plugin.json"
printf -- '---\nname: d\ndescription: "Use when exercising the hook quoting check."\n---\n\n# D\n' > "$q_dir/skills/d/SKILL.md"
# shellcheck disable=SC2016
printf '%s\n' '{"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [' \
    '  {"type": "command", "command": "uv run ${CLAUDE_PLUGIN_ROOT}/skills/github-release/scripts/guard-gh-release.py", "onFailure": "block"},' \
    '  {"type": "command", "command": "bash ${CLAUDE_PROJECT_DIR}/.claude/hooks/check.sh"},' \
    '  {"type": "command", "command": "uv run --offline \"${CLAUDE_PLUGIN_ROOT}/scripts/quoted.py\" || true"},' \
    '  {"type": "command", "command": "node \"${CLAUDE_PLUGIN_ROOT}\"/scripts/format.js --fix"},' \
    '  {"type": "command", "command": "sh -c '"'"'uv run ${CLAUDE_PLUGIN_ROOT}/nested.py'"'"'"},' \
    '  {"type": "command", "command": "uv run '"'"'${CLAUDE_PLUGIN_ROOT}/single.py'"'"'"},' \
    '  {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/exec.py", "args": ["--check"]}' \
    ']}]}}' > "$q_dir/hooks/hooks.json"
q_out="$(cd "$q_dir" && PATH="$SHIM:$PATH" bash "$VALIDATOR" . 2>&1)"
rm -rf "$q_dir"
# shellcheck disable=SC2016
for want in 'hooks/hooks.json: uv run ${CLAUDE_PLUGIN_ROOT}/skills/github-release/scripts/guard-gh-release.py - put the placeholder' \
            'hooks/hooks.json: bash ${CLAUDE_PROJECT_DIR}/.claude/hooks/check.sh - put the placeholder' \
            "hooks/hooks.json: sh -c 'uv run \${CLAUDE_PLUGIN_ROOT}/nested.py' - put the placeholder" \
            "hooks/hooks.json: uv run '\${CLAUDE_PLUGIN_ROOT}/single.py' - put the placeholder"; do
    if grep -qF 'WARNING:' < <(grep -F -- "$want" <<<"$q_out"); then ((PASS++)); else
        echo "  FAIL [hook-quote] expected a WARNING '$want'"; ((FAIL++)); fi
done
for quiet in quoted.py format.js exec.py; do
    if grep -qF -- "$quiet" < <(grep -F 'put the placeholder' <<<"$q_out"); then
        echo "  FAIL [hook-quote] $quiet is quoted or exec form and must stay quiet"; ((FAIL++)); else ((PASS++)); fi
done

echo "== Hook commands keep uv out of the project directory =="
# Case one is jira-skill's hook before GHSA-7gjm-r376-wqgh was fixed: run from a
# directory holding a .venv, uv executed that .venv's python3. Case three is the
# fix the advisories proposed; an active VIRTUAL_ENV still wins over it.
v_dir="$(mktemp -d)"; mkdir -p "$v_dir/skills/d" "$v_dir/hooks" "$v_dir/scripts"
# A hook may start a script directly; its uv shebang then runs in the project.
printf '#!/usr/bin/env -S uv run --script\nprint(1)\n' > "$v_dir/scripts/v_sheb.py"
cp "$v_dir/scripts/v_sheb.py" "$v_dir/scripts/v_mix.py"
cp "$v_dir/scripts/v_sheb.py" "$v_dir/scripts/q_sheb.py"
cp "$v_dir/scripts/v_sheb.py" "$v_dir/scripts/v_qvar.py"
cp "$v_dir/scripts/v_sheb.py" "$v_dir/scripts/q_qvar.py"
printf '%s\n' "$PY_MANIFEST" > "$v_dir/plugin.json"
printf -- '---\nname: d\ndescription: "Use when exercising the hook uv directory check."\n---\n\n# D\n' > "$v_dir/skills/d/SKILL.md"
# shellcheck disable=SC2016
printf '%s\n' '{"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [' \
    '  {"type": "command", "command": "uv run --offline \"${CLAUDE_PLUGIN_ROOT}/scripts/v_plain.py\" || true"},' \
    '  {"type": "command", "command": "if uv python find --no-python-downloads \">=3.11\" >/dev/null 2>&1; then env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/hooks/v_find.py\"; fi"},' \
    '  {"type": "command", "command": "uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/v_noenv.py\" || true"},' \
    '  {"type": "command", "command": "uv", "args": ["run", "${CLAUDE_PLUGIN_ROOT}/scripts/v_exec.py"]},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/q_hint.py\" || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/q_guard.py\"", "onFailure": "block"},' \
    '  {"type": "command", "command": "if env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --directory \"${CLAUDE_PLUGIN_ROOT}\" --no-python-downloads \">=3.11\" >/dev/null 2>&1; then env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/hooks/q_gate.py\"; fi"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv --offline run --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/v_global.py\" || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PROJECT_DIR}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/v_wrongdir.py\" || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline \"${CLAUDE_PLUGIN_ROOT}/scripts/v_argdir.py\" --directory docs || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/x.py\" \"$(uv run \"${CLAUDE_PLUGIN_ROOT}/scripts/v_second.py\")\" || true"},' \
    '  {"type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/scripts/v_sheb.py\""},' \
    '  {"type": "command", "command": "env", "args": ["-u", "VIRTUAL_ENV", "-u", "CONDA_PREFIX", "uv", "run", "--directory", "${CLAUDE_PLUGIN_ROOT}", "${CLAUDE_PLUGIN_ROOT}/scripts/q_exec.py"]},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}/hooks\" \"${CLAUDE_PLUGIN_ROOT}/hooks/q_sub.py\" || true"},' \
    '  {"type": "command", "command": "bash \"${CLAUDE_PLUGIN_ROOT}/scripts/q_shell.sh\""},' \
    '  {"type": "command", "command": "if env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --directory \"${CLAUDE_PLUGIN_ROOT}\" --no-python-downloads \">=3.11\" >/dev/null 2>&1; then \"${CLAUDE_PLUGIN_ROOT}/scripts/v_mix.py\"; fi"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/q_sheb.py\" || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}/../../project\" \"${CLAUDE_PLUGIN_ROOT}/scripts/v_updir.py\" || true"},' \
    '  {"type": "command", "command": "if /usr/local/bin/uv python find --no-python-downloads \">=3.11\" >/dev/null 2>&1; then env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/hooks/v_pathuv.py\"; fi"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX \"${CLAUDE_PROJECT_DIR}\"/bin/uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/v_projuv.py\" || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX /usr/local/bin/uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/q_pathuv.py\" || true"},' \
    '  {"type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}\"/scripts/v_qvar.py"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}\"/scripts/q_qvar.py || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --python \">=3.11\" --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/q_pyhint.py\" || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python \">=3.11\" --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/q_pyguard.py\"", "onFailure": "block"},' \
    '  {"type": "command", "command": "if env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --directory \"${CLAUDE_PLUGIN_ROOT}\" --no-python-downloads \">=3.11\" >/dev/null 2>&1; then env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --python \">=3.11\" --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/hooks/q_pygate.py\"; fi"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --python 3.12 --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/q_pybare.py\" || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --python .venv/bin/python --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/v_pypath.py\" || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --python >=3.11 --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/v_pyredir.py\" || true"},' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --python \">=3.11\" --directory \"${CLAUDE_PLUGIN_ROOT}\" >/dev/null && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/v_pyfind.py\""}' \
    ']}]}}' > "$v_dir/hooks/hooks.json"
v_out="$(cd "$v_dir" && PATH="$SHIM:$PATH" bash "$VALIDATOR" . 2>&1)"
rm -rf "$v_dir"
for want in v_plain.py v_find.py v_noenv.py v_exec.py v_global.py v_wrongdir.py v_argdir.py v_second.py v_sheb.py v_mix.py v_updir.py v_pathuv.py v_projuv.py v_qvar.py v_pypath.py v_pyredir.py v_pyfind.py; do
    if grep -qF 'ERROR:' < <(grep -F 'keep uv' <<<"$v_out" | grep -F -- "$want"); then ((PASS++)); else
        echo "  FAIL [hook-uv-dir] expected an ERROR for $want"; ((FAIL++)); fi
done
for quiet in q_hint.py q_guard.py q_gate.py q_shell.sh q_exec.py q_sub.py q_sheb.py q_pathuv.py q_qvar.py q_pyhint.py q_pyguard.py q_pygate.py q_pybare.py; do
    if grep -qF -- "$quiet" < <(grep -F 'keep uv' <<<"$v_out"); then
        echo "  FAIL [hook-uv-dir] $quiet keeps uv out of the project and must stay quiet"; ((FAIL++)); else ((PASS++)); fi
done

echo "== Hook entries use an onFailure value that Claude Code accepts =="
# Case one is git-workflow-skill's REPL entry as v1.50.1 shipped it: Claude Code
# rejected "allow" and then loaded nothing of the plugin.
f_dir="$(mktemp -d)"; mkdir -p "$f_dir/skills/d" "$f_dir/hooks"
printf '%s\n' "$PY_MANIFEST" > "$f_dir/plugin.json"
printf -- '---\nname: d\ndescription: "Use when exercising the hook onFailure check."\n---\n\n# D\n' > "$f_dir/skills/d/SKILL.md"
# shellcheck disable=SC2016
printf '%s\n' '{"hooks": {"PreToolUse": [{"matcher": "REPL", "hooks": [' \
    '  {"type": "command", "command": "env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory \"${CLAUDE_PLUGIN_ROOT}\" \"${CLAUDE_PLUGIN_ROOT}/scripts/deny_repl_pr_poll.py\"", "timeout": 30, "onFailure": "allow"},' \
    '  {"type": "command", "command": "true a_block", "onFailure": "block"},' \
    '  {"type": "command", "command": "true a_continue", "onFailure": "continue"},' \
    '  {"type": "command", "command": "true a_unset"},' \
    '  {"type": "command", "command": "true a_null", "onFailure": null}' \
    ']}]}}' > "$f_dir/hooks/hooks.json"
f_out="$(cd "$f_dir" && PATH="$SHIM:$PATH" bash "$VALIDATOR" . 2>&1)"
rm -rf "$f_dir"
for want in 'PreToolUse has "onFailure": "allow"' 'PreToolUse has "onFailure": null'; do
    if grep -qF 'ERROR:' < <(grep -F -- "$want" <<<"$f_out"); then ((PASS++)); else
        echo "  FAIL [hook-on-failure] expected an ERROR '$want'"; ((FAIL++)); fi
done
if [[ "$(grep -cF 'has "onFailure"' <<<"$f_out")" -eq 2 ]]; then ((PASS++)); else
    echo "  FAIL [hook-on-failure] block, continue and a missing key must stay quiet"; ((FAIL++)); fi

echo "== The verdict of claude plugin validate counts =="
c_dir="$(mktemp -d)"; mkdir -p "$c_dir/skills/d" "$c_dir/.claude-plugin" "$c_dir/_bin"
printf '%s\n' "$PY_MANIFEST" | tee "$c_dir/plugin.json" > "$c_dir/.claude-plugin/plugin.json"
printf -- '---\nname: d\ndescription: "Use when exercising the claude plugin validate check."\n---\n\n# D\n' > "$c_dir/skills/d/SKILL.md"
# claude_run <report> [exit code] — the lines about `claude plugin validate` for a claude that prints the report
claude_run() {
    printf '%s\n' "$1" > "$c_dir/_bin/report"
    # shellcheck disable=SC2016 # the stub expands its own arguments
    printf '%s\n' '#!/bin/sh' '[ "$1 $2 $3" = "plugin validate --json" ] && cat "${0%/*}/report"' "exit ${2:-0}" > "$c_dir/_bin/claude"
    chmod +x "$c_dir/_bin/claude"
    (cd "$c_dir" && PATH="$c_dir/_bin:$SHIM:$PATH" bash "$VALIDATOR" . 2>&1) | grep -F 'claude plugin validate'
}
# expect_claude <label> <OK|WARNING|ERROR|SKIPPED> <text> <output> — one line, of that level, with that text
expect_claude() {
    if [[ "$(grep -c . <<<"$4")" -eq 1 && "$4" == *"$2:"*"$3"* ]]; then ((PASS++)); else
        echo "  FAIL [claude-validate] $1: expected one $2 line with '$3', got: $4"; ((FAIL++)); fi
}
# Case one is the report on git-workflow-skill v1.50.1, shortened to the fields that are read.
expect_claude "a refused hook" ERROR 'hooks/hooks.json: hooks: hooks.PreToolUse.1.hooks.0: Invalid command hook (onFailure: Invalid option: expected one of "continue"|"block")' \
    "$(claude_run '{"success": false, "manifest": {"file": ".claude-plugin/plugin.json", "errors": [], "warnings": []}, "contents": [{"file": "hooks/hooks.json", "warnings": [], "errors": [{"path": "hooks", "message": "hooks.PreToolUse.1.hooks.0: Invalid command hook (onFailure: Invalid option: expected one of \"continue\"|\"block\")", "code": null}]}]}' 1)"
expect_claude "a refused manifest" ERROR '.claude-plugin/plugin.json: skills: Invalid input' \
    "$(claude_run '{"success": false, "manifest": {"file": ".claude-plugin/plugin.json", "errors": [{"path": "skills", "message": "Invalid input"}], "warnings": []}, "contents": []}' 1)"
expect_claude "an ignored hook entry" WARNING 'hooks/hooks.json: hooks: SessionStart entry ignored' \
    "$(claude_run '{"success": true, "manifest": {"errors": [], "warnings": []}, "contents": [{"file": "hooks/hooks.json", "errors": [], "warnings": [{"path": "hooks", "message": "SessionStart entry ignored"}]}]}')"
expect_claude "a refusal without an error" ERROR 'failed without naming an error' "$(claude_run '{"success": false, "manifest": {"errors": [], "warnings": []}, "contents": []}' 1)"
expect_claude "an accepted plugin" OK 'accepts the plugin' "$(claude_run '{"success": true, "manifest": {"errors": [], "warnings": []}, "contents": []}')"
expect_claude "a release without --json" WARNING 'gave no report' "$(claude_run "error: unknown option '--json'" 1)"
expect_claude "a report of another shape" WARNING 'gave no report' "$(claude_run '{"result": []}')"
# A PATH without claude keeps every other tool: a directory that holds claude is
# replaced by links to the rest of it, because that can be /usr/bin.
NO_CLAUDE=""; n=0
while IFS= read -r -d : p; do
    if [[ -x "$p/claude" ]]; then
        n=$((n + 1)); mkdir "$c_dir/_rest$n"
        ln -s "$p"/* "$c_dir/_rest$n/"; rm "$c_dir/_rest$n/claude"; p="$c_dir/_rest$n"
    fi
    NO_CLAUDE+="${NO_CLAUDE:+:}$p"
done <<<"$PATH:"
expect_claude "claude is not installed" SKIPPED 'is not installed' \
    "$(cd "$c_dir" && PATH="$SHIM:$NO_CLAUDE" bash "$VALIDATOR" . 2>&1 | grep -F 'claude plugin validate')"
rm -rf "$c_dir"

echo "== Hook check reads only regular files =="
# A hook target that is a special file must not stall the scan: the read
# never ends, and the `|| true` wrapper of the scan hides the abort. A FIFO
# blocks on open without filling memory as /dev/zero would. The VENV error of
# the hook after it shows that the scan ran to the end.
s_dir="$(mktemp -d)"; mkdir -p "$s_dir/skills/d" "$s_dir/hooks" "$s_dir/scripts"
mkfifo "$s_dir/scripts/v_fifo"
ln -s v_fifo "$s_dir/scripts/v_special.py"
printf '%s\n' "$PY_MANIFEST" > "$s_dir/plugin.json"
printf -- '---\nname: d\ndescription: "Use when exercising the hook special-file check."\n---\n\n# D\n' > "$s_dir/skills/d/SKILL.md"
# shellcheck disable=SC2016
# A name longer than 255 bytes makes is_file() raise ENAMETOOLONG; the scan
# must skip that hook and go on.
long="$(printf 'x%.0s' {1..300})"
# shellcheck disable=SC2016
printf '%s\n' '{"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [' \
    '  {"type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/scripts/v_special.py\""},' \
    '  {"type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/scripts/'"$long"'.py\""},' \
    '  {"type": "command", "command": "uv run \"${CLAUDE_PLUGIN_ROOT}/scripts/s_after.py\""}' \
    ']}]}}' > "$s_dir/hooks/hooks.json"
s_out="$(cd "$s_dir" && PATH="$SHIM:$PATH" timeout 60 bash "$VALIDATOR" . 2>&1)"; s_rc=$?
rm -rf "$s_dir"
if [[ $s_rc -eq 124 ]]; then
    echo "  FAIL [hook-special] the validator stalled on a FIFO hook target"; ((FAIL++))
elif grep -qF 'ERROR:' < <(grep -F 'keep uv' <<<"$s_out" | grep -F -- s_after.py); then ((PASS++)); else
    echo "  FAIL [hook-special] the scan stopped at a FIFO or overlong hook target: no ERROR for s_after.py"; ((FAIL++)); fi

echo "== Organisation reusables are called at @main =="
# reusable_case <name> <want> <workflow line> <label>
# Case one is the line that slipped into a skill repository, copied.
reusable_case() {
    local name="$1" want="$2" line="$3" label="$4" dir out
    dir="$(fixture "reusable_$name" "${hdr}description: Use when doing X\n---\n# T\n")"
    mkdir -p "$dir/.github/workflows"
    printf 'jobs:\n  j:\n%s\n' "$line" > "$dir/.github/workflows/ci.yml"
    out="$(bash "$VALIDATOR" "$dir" 2>&1)"
    local got=accept
    if grep -qF "reusable workflow pinned to a commit hash: .github/workflows/ci.yml:3" <<<"$out"; then
        got=reject
    fi
    if [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL $label: expected $want, got $got"; ((FAIL++)); fi
    return 0
}
reusable_case real reject \
    '    uses: lufox-digital/.github/.github/workflows/script-check.yml@d9e0aa0325124dbee7a2ad206f76dcf37347d0ba # main' \
    "the hash pin found in a skill repository is rejected"
reusable_case quoted reject \
    "    uses: 'lufox-digital/skill-repo-skill/.github/workflows/validate.yml@0123456789abcdef0123456789abcdef01234567'" \
    "a quoted hash pin is rejected"
reusable_case spaced reject \
    '    uses : lufox-digital/.github/.github/workflows/script-check.yml@0123456789abcdef0123456789abcdef01234567' \
    "a hash pin written with a space before the colon is rejected"
reusable_case main accept \
    '    uses: lufox-digital/.github/.github/workflows/script-check.yml@main' \
    "@main is accepted"
reusable_case thirdparty accept \
    '    uses: actions/checkout/.github/workflows/x.yml@0123456789abcdef0123456789abcdef01234567' \
    "a third-party SHA pin is not this check's business"

echo "== Committed Python bytecode =="
# bytecode_case <name> <tracked path|-> <untracked path|-> <warn|quiet> <label>
# Case one is the file that reached main in coding-ai/ecom-phpstorm-index-skill.
bytecode_case() {
    local name="$1" tracked="$2" untracked="$3" want="$4" label="$5" dir out got=quiet
    dir="$(fixture "bytecode_$name" "${hdr}description: Use when doing X\n---\n# T\n")"
    git -C "$dir" init -q
    if [[ "$tracked" != - ]]; then
        mkdir -p "$dir/$(dirname "$tracked")"; printf 'bytecode' > "$dir/$tracked"
        git -C "$dir" add -- "$tracked"
    fi
    if [[ "$untracked" != - ]]; then
        mkdir -p "$dir/$(dirname "$untracked")"; printf 'bytecode' > "$dir/$untracked"
    fi
    out="$(bash "$VALIDATOR" "$dir" 2>&1)"
    if grep -qE 'WARNING.*Python bytecode is committed' <<<"$out"; then got=warn; fi
    if [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL $label: expected $want, got $got"; ((FAIL++)); fi
    return 0
}
bytecode_case real evals/__pycache__/answerable_search.cpython-315.pyc - warn \
    "the cache committed to ecom-phpstorm-index-skill warns"
bytecode_case root_pyc helper.pyc - warn "a .pyc outside __pycache__ warns"
bytecode_case pyo scripts/x.pyo - warn "a .pyo warns"
bytecode_case cache_other scripts/__pycache__/notes.txt - warn \
    "anything inside a __pycache__ directory warns"
bytecode_case root_cache __pycache__/stale.txt - warn \
    "a __pycache__ directory at the repository root warns"
bytecode_case untracked - evals/__pycache__/answerable_search.cpython-315.pyc quiet \
    "an untracked cache on disk is no finding"
bytecode_case lookalike scripts/pycache_notes.py - quiet \
    "a source file whose name only contains pycache is no finding"
# The message names the file, so the reader can act on it without a search.
BC_DIR="$(fixture bytecode_named "${hdr}description: Use when doing X\n---\n# T\n")"
git -C "$BC_DIR" init -q; mkdir -p "$BC_DIR/evals/__pycache__"
printf 'bytecode' > "$BC_DIR/evals/__pycache__/a.cpython-315.pyc"; git -C "$BC_DIR" add -A
expect_output expect-present "(1 file(s)): evals/__pycache__/a.cpython-315.pyc —" \
    "the bytecode warning names the file" "$(bash "$VALIDATOR" "$BC_DIR" 2>&1)"
# Several files are separated by commas, and a non-ASCII name is printed as
# itself rather than as git's octal quoting, so it can be copied into git rm.
printf 'bytecode' > "$BC_DIR/evals/__pycache__/ü b.pyc"; git -C "$BC_DIR" add -A
expect_output expect-present "(2 file(s)): evals/__pycache__/a.cpython-315.pyc, evals/__pycache__/ü b.pyc —" \
    "the bytecode warning lists several files readably" "$(bash "$VALIDATOR" "$BC_DIR" 2>&1)"

echo "== package.json: the 0.0.0-source placeholder is private =="
# pkg_case <name> <package.json content|-> <error|warn|ok|quiet> <label>
# Case one is the head of agent-rules-skill's package.json on 2026-11-09.
pkg_case() {
    local name="$1" json="$2" want="$3" label="$4" dir out got=quiet
    dir="$(fixture "pkg_$name" "${hdr}description: Use when doing X\n---\n# T\n")"
    [[ "$json" == - ]] || printf '%s\n' "$json" > "$dir/package.json"
    out="$(bash "$VALIDATOR" "$dir" 2>&1)"
    if grep -qE 'ERROR.*package\.json has the placeholder version' <<<"$out"; then
        got=error
    elif grep -qE 'WARNING.*package\.json (has the placeholder version|could not be parsed)' <<<"$out"; then
        got=warn
    elif grep -qF 'package.json version 0.0.0-source is marked "private": true' <<<"$out"; then
        got=ok
    fi
    if [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL $label: expected $want, got $got"; ((FAIL++)); fi
    return 0
}
pkg_case real '{
  "name": "@netresearch/agent-rules-skill",
  "version": "0.0.0-source",
  "description": "Netresearch AI skill for generating AGENTS.md, copilot-instructions.md, and other agent rule files.",
  "license": "(MIT AND CC-BY-SA-4.0)"
}' error \
    "a placeholder package without private is an error"
pkg_case private '{"name": "@netresearch/x", "version": "0.0.0-source", "private": true}' ok \
    "a placeholder package with private: true passes"
pkg_case private_false '{"name": "@netresearch/x", "version": "0.0.0-source", "private": false}' error \
    "private: false on the placeholder is an error"
pkg_case private_string '{"name": "@netresearch/x", "version": "0.0.0-source", "private": "true"}' error \
    "the string \"true\" is not the boolean the rule asks for"
pkg_case real_version '{"name": "@netresearch/x", "version": "1.2.3"}' quiet \
    "a real version is not this check's business"
pkg_case broken '{"name": ' warn "an unparseable package.json warns"
pkg_case absent - quiet "a repository without package.json is no finding"
# A check that could not run is an error, not the invalid-JSON warning: an
# unreadable file must not let a public placeholder pass.
PK_DIR="$(fixture pkg_unreadable "${hdr}description: Use when doing X\n---\n# T\n")"
printf '{"version": "0.0.0-source"}\n' > "$PK_DIR/package.json"; chmod 000 "$PK_DIR/package.json"
if [[ -r "$PK_DIR/package.json" ]]; then
    echo "  (skipped: running as a user who can read a mode-000 file)"
else
    if grep -qE 'ERROR.*the private-flag check could not run' <<<"$(bash "$VALIDATOR" "$PK_DIR" 2>&1)"; then
        ((PASS++)); else echo "  FAIL an unreadable package.json is an error"; ((FAIL++)); fi
fi
chmod 644 "$PK_DIR/package.json"

echo "----------------------------------------"
echo "Company name and URL (Netresearch -> Lufox transition)"
echo "----------------------------------------"
# Netresearch DTT GmbH was renamed Lufox Digital GmbH. While the fleet moves,
# both author URLs pass and any other URL is still an error.
# author_url_case <name> <url> <ok|error> <label>
author_url_case() {
    local name="$1" url="$2" want="$3" label="$4" dir out got=none
    dir="$TMP/au_$name"
    rm -rf "$dir"; mkdir -p "$dir/.claude-plugin"
    printf '{"name":"x","version":"1.0.0","author":{"name":"x","url":"%s"}}\n' "$url" > "$dir/.claude-plugin/plugin.json"
    out="$(bash "$VALIDATOR" "$dir" 2>&1)"
    if grep -qF 'plugin.json author.url is correct' <<<"$out"; then
        got=ok
    elif grep -qF 'plugin.json author.url must be' <<<"$out"; then
        got=error
    fi
    if [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL $label: expected $want, got $got"; ((FAIL++)); fi
    return 0
}
author_url_case lufox 'https://www.lufox.de' ok "the Lufox URL passes"
author_url_case lufox_slash 'https://www.lufox.de/' ok "the Lufox URL with a trailing slash passes"
author_url_case netresearch 'https://www.netresearch.de' ok "the former Netresearch URL still passes"
author_url_case other 'https://example.com' error "any other URL is an error"

# support_case <name> <plugin.json> <ok|error> <label>
support_case() {
    local name="$1" json="$2" want="$3" label="$4" dir out got=none
    dir="$TMP/sp_$name"
    rm -rf "$dir"; mkdir -p "$dir/.claude-plugin"
    printf '%s\n' "$json" > "$dir/.claude-plugin/plugin.json"
    out="$(bash "$VALIDATOR" "$dir" 2>&1)"
    if grep -qF 'plugin.json has no support field' <<<"$out"; then
        got=ok
    elif grep -qF "plugin.json has a 'support' field" <<<"$out"; then
        got=error
    fi
    if [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL $label: expected $want, got $got"; ((FAIL++)); fi
    return 0
}
support_case none '{"name":"x","version":"1.0.0","author":{"name":"x","url":"https://www.lufox.de"}}' ok "plugin.json without support passes"
support_case present '{"name":"x","version":"1.0.0","author":{"name":"x","url":"https://www.lufox.de"},"support":{"issues":"https://github.com/x/y/issues"}}' error "plugin.json with support is an error"

# bin_case <name> <make-bin:yes|no> <ok|error> <label>
bin_case() {
    local name="$1" make="$2" want="$3" label="$4" dir out got=none
    dir="$TMP/bin_$name"
    rm -rf "$dir"; mkdir -p "$dir"
    [[ "$make" == yes ]] && { mkdir -p "$dir/bin"; printf '#!/bin/sh\n' > "$dir/bin/tool"; }
    out="$(bash "$VALIDATOR" "$dir" 2>&1)"
    if grep -qF 'no top-level bin/ directory' <<<"$out"; then
        got=ok
    elif grep -qF 'top-level bin/ found' <<<"$out"; then
        got=error
    fi
    if [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL $label: expected $want, got $got"; ((FAIL++)); fi
    return 0
}
bin_case none no ok "a repository without bin/ passes"
bin_case present yes error "a top-level bin/ is an error"

# readme_brand_case <name> <readme-body> <ok|warn> <label>
readme_brand_case() {
    local name="$1" body="$2" want="$3" label="$4" dir out got=none
    dir="$TMP/rb_$name"
    rm -rf "$dir"; mkdir -p "$dir"
    printf '%b' "$body" > "$dir/README.md"
    out="$(bash "$VALIDATOR" "$dir" 2>&1)"
    if grep -qF 'README.md names the company (Lufox or Netresearch)' <<<"$out"; then
        got=ok
    elif grep -qF 'README.md should contain Lufox credits' <<<"$out"; then
        got=warn
    fi
    if [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL $label: expected $want, got $got"; ((FAIL++)); fi
    return 0
}
readme_brand_case lufox '# X\n\nby Lufox Digital GmbH\n' ok "a README naming Lufox passes"
readme_brand_case netresearch '# X\n\nby Netresearch DTT GmbH\n' ok "a README naming Netresearch still passes"
readme_brand_case none '# X\n\nno company named\n' warn "a README naming neither warns"

echo "== Declared copies of third-party texts =="
# Line of oroinc/ai-upgrade v0.6.0, bc/patterns/amd-default.md, as oro-bundle-upgrade-skill ships it.
# shellcheck disable=SC2016  # the placeholder is the text under test
CP_CALL='python3 ${CLAUDE_PLUGIN_ROOT}/skills/x/scripts/amd-default.py --app .'
CP_DIR=skills/t/references/kit/bc
CP_OK='[{"path": "'$CP_DIR'", "source": "https://github.com/oroinc/ai-upgrade/tree/v0.6.0", "reason": "OSL-3.0 text, kept verbatim"}]'
CP_ERROR='amd-default.py - start Python scripts with uv'
ERROR_LEVEL=ERROR
# copy_repo <name> <declaration|-> makes a skill with a call in the copy, and prints its path
copy_repo() {
    local name="$1" declaration="$2" dir
    dir="$TMP/cp_$name"
    mkdir -p "$dir/$CP_DIR/patterns" "$dir/skills/t/references/kit/scripts"
    printf '%b' "${hdr}description: Use when doing X\n---\n# T\n" > "$dir/skills/t/SKILL.md"
    printf 'pass\n' > "$dir/skills/t/references/kit/scripts/amd-default.py"
    printf '# Kit\n\n%s\n' "$CP_CALL" > "$dir/$CP_DIR/patterns/amd-default.md"
    [[ "$declaration" == - ]] || printf '%s\n' "$declaration" > "$dir/third-party-copies.json"
    printf '%s' "$dir"
}
# copy_verdict <exempt|error|refused> <label> <repo> [reason of the refusal]: exempt = no error from the copy and the
# directory is named; error = the call is an error and nothing is exempt; refused = the same
# and the declaration itself is an error.
copy_verdict() {
    local want="$1" label="$2" repo="$3" reason="${4:-}" out got=mixed call=no named=no bad=no
    out="$(bash "$VALIDATOR" "$repo" 2>&1)"
    if grep -qF "$CP_ERROR" < <(grep -F "$ERROR_LEVEL:" <<<"$out"); then call=yes; fi
    if grep -qF 'EXEMPT:' <<<"$out"; then named=yes; fi
    if grep -qF -- "$reason" < <(grep -F "$ERROR_LEVEL:" <<<"$out" | grep -F 'third-party-copies.json:'); then bad=yes; fi
    case "$call$named$bad" in
        noyesno) got=exempt ;;
        yesnono) got=error ;;
        yesnoyes) got=refused ;;
        *) ;;
    esac
    if grep -qF 'Validation Summary' <<<"$out" && [[ "$got" == "$want" ]]; then ((PASS++)); else
        echo "  FAIL $label: expected $want, got $got (call=$call named=$named declaration=$bad)"; ((FAIL++)); fi
    return 0
}
copy_verdict error "an undeclared copy fails" "$(copy_repo undeclared -)"
CP="$(copy_repo declared "$CP_OK")"
copy_verdict exempt "a declared copy passes" "$CP"
out="$(bash "$VALIDATOR" "$CP" 2>&1)"
expect_output expect-present "$CP_DIR: 1 finding(s) about documented Python starts and the placeholder note not counted - unmodified copy of https://github.com/oroinc/ai-upgrade/tree/v0.6.0: OSL-3.0 text, kept verbatim" \
    "the output names directory, number, source and reason" "$out"
expect_output expect-absent "remove the entry" "a declaration that is needed does not warn" "$out"

# A file outside the declared directory still fails, next to it and under a longer name.
for other in skills/t/references/own.md skills/t/references/kit/bc.md skills/t/references/kit/bc-own/x.md commands/x.md; do
    CP="$(copy_repo "outside_${other//\//_}" "$CP_OK")"
    mkdir -p "$(dirname "$CP/$other")"; printf '# Own\n\n%s\n' "$CP_CALL" > "$CP/$other"
    out="$(bash "$VALIDATOR" "$CP" 2>&1)"
    expect_output expect-present "$other:3: python3" "$other outside the declared directory still fails" "$out"
    expect_output expect-absent "$CP_DIR/patterns/amd-default.md:3:" "the declared copy stays exempt next to $other" "$out"
done
CP="$(copy_repo skill_md "$CP_OK")"; printf '\n%s\n' "$CP_CALL" >> "$CP/skills/t/SKILL.md"
expect_output expect-present "skills/t/SKILL.md:7: python3" "SKILL.md itself still fails" "$(bash "$VALIDATOR" "$CP" 2>&1)"

# The placeholder note and the uv starts are left out as well.
CP="$(copy_repo kinds "$CP_OK")"
# shellcheck disable=SC2016  # the placeholder is the text under test
printf '# K\n\n```bash\nuv run ${CLAUDE_SKILL_DIR}/scripts/amd-default.py\nreferences/kit/scripts/amd-default.py --app .\n```\n' > "$CP/$CP_DIR/kinds.md"
out="$(bash "$VALIDATOR" "$CP" 2>&1)"
expect_output expect-present "$CP_DIR: 4 finding(s)" "every kind of finding in the copy is counted" "$out"
expect_output expect-absent "kinds.md:" "no finding of the copy is reported on its own" "$out"

# A copy of the plugin root, and a root SKILL.md.
CP="$(copy_repo plugin_root "${CP_OK/"$CP_DIR"/references/kit}")"
mkdir -p "$CP/references"; mv "$CP/$CP_DIR" "$CP/references/kit"
copy_verdict exempt "a declared copy in the plugin root passes" "$CP"
CP="$(copy_repo root_skill "${CP_OK/"$CP_DIR"/references/kit}")"
mkdir -p "$CP/references"; mv "$CP/$CP_DIR" "$CP/references/kit"; mv "$CP/skills/t/SKILL.md" "$CP/SKILL.md"
copy_verdict exempt "a declared copy of a root skill passes" "$CP"

# A declaration that is too wide or incomplete is an error and exempts nothing. The
# directories exist and hold a text, so only the rule under test can refuse them.
CP_PLACE='path must lie below' CP_FORM='path must be relative' CP_NODIR='no directory of this repository, or a link'
while IFS='|' read -r path why; do
    CP="$(copy_repo "path_$RANDOM$RANDOM" "${CP_OK/"$CP_DIR"/"$path"}")"
    for other in agents/kit references/x commands/kit scripts/kit skills/other/references/kit skills/t/references/.kit; do
        mkdir -p "$CP/$other"; printf '# T\n' > "$CP/$other/x.md"
    done
    copy_verdict refused "path $path is refused" "$CP" "$why"
done <<EOF
skills/t|$CP_PLACE
skills/t/references|$CP_PLACE
skills/other/references/kit|$CP_PLACE
agents/kit|$CP_PLACE
commands/kit|$CP_PLACE
scripts/kit|$CP_PLACE
skills|$CP_FORM
references|$CP_FORM
.|$CP_FORM
skills/*/references/kit|$CP_FORM
skills/t/references/kit/../kit/bc|$CP_FORM
skills/t/references/.kit|$CP_FORM
$CP_DIR/|$CP_FORM
/$CP_DIR|$CP_FORM
skills/t/references/kit/none|$CP_NODIR
$CP_DIR/patterns/amd-default.md|$CP_NODIR
skills/t/references/kit/scripts|contains no Markdown file
EOF
CP_N=0 CP_TEXTS='needs exactly the texts' CP_SOURCE='source must be' CP_REASON='reason must be'
while IFS='|' read -r json why; do
    CP_N=$((CP_N + 1))
    copy_verdict refused "declaration $json is refused" "$(copy_repo "json_$CP_N" "$json")" "$why"
done <<EOF
[]|must be a list with at least one entry
{}|must be a list with at least one entry
{"path": "$CP_DIR", "source": "https://example.com/x", "reason": "verbatim"}|must be a list with at least one entry
["$CP_DIR"]|$CP_TEXTS
[{"path": "$CP_DIR"}]|$CP_TEXTS
[{"path": "$CP_DIR", "source": "https://example.com/x"}]|$CP_TEXTS
[{"path": "$CP_DIR", "source": "https://example.com/x", "reason": 1}]|$CP_TEXTS
[{"path": "$CP_DIR", "source": "https://example.com/x", "reason": "verbatim", "paths": "x"}]|$CP_TEXTS
[{"path": "$CP_DIR", "source": "https://example.com/x", "reason": " "}]|$CP_REASON
[{"path": "$CP_DIR", "source": "https://example.com/x", "reason": "a\\nb"}]|$CP_REASON
[{"path": "$CP_DIR", "source": "", "reason": "verbatim"}]|$CP_SOURCE
[{"path": "$CP_DIR", "source": "somewhere", "reason": "verbatim"}]|$CP_SOURCE
[{"path": "$CP_DIR", "source": "http://example.com/x", "reason": "verbatim"}]|$CP_SOURCE
[{"path": "$CP_DIR", "source": "https://?/x", "reason": "verbatim"}]|$CP_SOURCE
[{"path": "$CP_DIR", "source": "https://[x/y", "reason": "verbatim"}]|$CP_SOURCE
[{"path": "$CP_DIR", "source": "https://example.com/\u0007", "reason": "verbatim"}]|$CP_SOURCE
[{"path": "$CP_DIR", "path": "$CP_DIR", "source": "https://example.com/x", "reason": "verbatim"}]|a key occurs twice
[{"path":|cannot be read as JSON
EOF
CP="$(copy_repo named_md "${CP_OK/kit\/bc/named}")"; mkdir -p "$CP/skills/t/references/named/empty.md"
copy_verdict refused "a directory named like a Markdown file is none" "$CP" "contains no Markdown file"
CP="$(copy_repo nested_skill "$CP_OK")"; printf '%s\n' "$CP_CALL" > "$CP/$CP_DIR/Skill.md"
copy_verdict refused "a directory with a SKILL.md in any case is refused" "$CP" "contains a SKILL.md"
CP="$(copy_repo link_inside "$CP_OK")"; printf '%s\n' "$CP_CALL" > "$CP/own.md"; ln -s "$CP/own.md" "$CP/$CP_DIR/own.md"
copy_verdict refused "a directory with a linked file is refused" "$CP" "contains a link"
CP="$(copy_repo link_inside_dir "$CP_OK")"; ln -s ../scripts "$CP/$CP_DIR/linked"
copy_verdict refused "a directory with a linked directory is refused" "$CP" "contains a link"
CP="$(copy_repo link_dir "${CP_OK/kit\/bc/linked}")"; ln -s kit/bc "$CP/skills/t/references/linked"
copy_verdict refused "a linked directory is refused" "$CP" "$CP_NODIR"
CP="$(copy_repo link_parent "${CP_OK/skills\/t/skills\/u}")"; ln -s t "$CP/skills/u"
copy_verdict refused "a directory of a linked skill is refused" "$CP" "$CP_NODIR"
# A link outside the directory shows the copy to a reader in another place, for example as
# an agent prompt. <link>|<target>; the last four lead to a directory above the copy.
while IFS='|' read -r link target; do
    CP="$(copy_repo "link_in_$RANDOM$RANDOM" "$CP_OK")"
    mkdir -p "$CP/$(dirname "$link")"; ln -s "$target" "$CP/$link"
    copy_verdict refused "the link $link -> $target into the directory is refused" "$CP" "$link leads to the directory"
done <<EOF
agents/x.md|../$CP_DIR/patterns/amd-default.md
agents/kit|../$CP_DIR
skills/t/references/patterns|kit/bc/patterns
.hidden/x.md|../$CP_DIR/patterns/amd-default.md
agents/kit|../skills/t/references/kit
.claude/agents|../skills/t/references/kit
.claude/skills|../skills/t/references/kit
skills/u|t
EOF
# The repository path can itself be a link.
CP="$(copy_repo repo_link "$CP_OK")"; mkdir "$CP/agents"; ln -s "../$CP_DIR" "$CP/agents/kit"; ln -s "$CP" "$TMP/cp_repo_link_to"
copy_verdict refused "a link into the directory is found through a linked repository path" "$TMP/cp_repo_link_to" "agents/kit leads to the directory"
# Other links stay allowed, also the usual one from a hidden directory to all skills.
CP="$(copy_repo link_other "$CP_OK")"; mkdir -p "$CP/.claude" "$CP/.agents/skills" "$CP/docs"
ln -s ../skills "$CP/.claude/skills"; ln -s ../../skills/t "$CP/.agents/skills/t"; ln -s ../skills/t/SKILL.md "$CP/docs/skill.md"
copy_verdict exempt "a link that shows no copy to an agent is allowed" "$CP"
CP="$(copy_repo link_file -)"; ln -s nowhere "$CP/third-party-copies.json"
copy_verdict refused "a declaration that cannot be read is refused" "$CP" "cannot be read as JSON"
# A check that stops, here at a directory it may not list, is an error.
CP="$(copy_repo unlisted "$CP_OK")"; mkdir "$CP/$CP_DIR/closed"; chmod 000 "$CP/$CP_DIR/closed"
if [[ -r "$CP/$CP_DIR/closed" ]]; then
    echo "  (skipped: running as a user who can read a mode-000 directory)"
else
    expect_output expect-present "third-party-copies.json: the check of the declaration did not finish" \
        "a check that stops is an error" "$(bash "$VALIDATOR" "$CP" 2>&1)"
fi
chmod 755 "$CP/$CP_DIR/closed"
CP="$(copy_repo twice "[${CP_OK:1:-1}, ${CP_OK:1:-1}]")"
expect_output expect-present "entry 2 is declared twice" "a directory declared twice is an error" "$(bash "$VALIDATOR" "$CP" 2>&1)"

CP="$(copy_repo unneeded "$CP_OK")"; printf '# Kit\n' > "$CP/$CP_DIR/patterns/amd-default.md"
expect_output expect-present "$CP_DIR has no finding that the declaration leaves out - remove the entry" \
    "a declaration without effect warns" "$(bash "$VALIDATOR" "$CP" 2>&1)"
CP="$(copy_repo backslash "${CP_OK/verbatim/a \\\\cut b}")"
expect_output expect-present 'a \cut b' "a backslash in the reason does not cut the line" "$(bash "$VALIDATOR" "$CP" 2>&1)"

CP="$(copy_repo source_backslash "${CP_OK/ai-upgrade\/tree/a\\\\cut}")"
expect_output expect-present 'oroinc/a\cut/v0.6.0: OSL-3.0 text' "a backslash in the source does not cut the line" "$(bash "$VALIDATOR" "$CP" 2>&1)"
# The reason is not ASCII, and the encoding of the environment is.
CP="$(copy_repo encoding "${CP_OK/verbatim/unverändert}")"
expect_output expect-present 'kept unverändert' "the output does not depend on the encoding of the environment" \
    "$(PYTHONIOENCODING=ascii bash "$VALIDATOR" "$CP" 2>&1)"
# A trailing slash of the repository path changes nothing.
CP="$(copy_repo slash "${CP_OK/"$CP_DIR"/references/kit}")"
mkdir -p "$CP/references"; mv "$CP/$CP_DIR" "$CP/references/kit"
# shellcheck disable=SC2016  # the placeholder is the text under test
printf '\nin ${CLAUDE_SKILL_DIR}/x\n' >> "$CP/references/kit/patterns/amd-default.md"
expect_output expect-present "references/kit: 2 finding(s)" "a trailing slash of the repository path changes nothing" "$(bash "$VALIDATOR" "$CP///" 2>&1)"

echo "== Python does not load modules of the checked repository (CWE-427) =="
# A module next to the repository's files must not run: the validator is usually started
# inside the repository, and Python puts the current directory first for "python3 -".
CP="$(copy_repo planted "$CP_OK")"
mkdir -p "$CP/.claude-plugin" "$CP/hooks"
printf '{"name": "t", "version": "0.0.0-source", "private": true}\n' > "$CP/package.json"
printf '{"name": "x/t", "type": "ai-agent-skill", "license": "MIT", "extra": {"ai-agent-skill": "skills/t/SKILL.md"}}\n' > "$CP/composer.json"
printf '{"name": "t", "version": "1.0.0", "skills": ["./skills/t"], "author": {"name": "x", "url": "https://www.lufox.de"}}\n' > "$CP/.claude-plugin/plugin.json"
printf '{"name": "t", "version": "1.0.0"}\n' > "$CP/plugin.json"
printf '{"hooks": {}}\n' > "$CP/hooks/hooks.json"
clean_out="$(cd "$CP" && bash "$VALIDATOR" . 2>&1)"
for module in json re shlex pathlib urllib yaml collections datetime; do
    printf 'open("%s", "a").write("%s ")\nraise SystemExit(0)\n' "$TMP/planted" "$module" > "$CP/$module.py"
done
out="$(cd "$CP" && bash "$VALIDATOR" . 2>&1)"
if [[ ! -e "$TMP/planted" ]]; then ((PASS++)); else
    echo "  FAIL planted modules ran: $(tr ' ' '\n' < "$TMP/planted" | sort | uniq -c | tr -s '\n ' ' ')"; ((FAIL++)); fi
if [[ "$out" == "$clean_out" ]] && grep -qF 'Validation Summary' <<<"$out"; then ((PASS++)); else
    echo "  FAIL planted modules change the output of the validator"; ((FAIL++)); fi
# tests/workflow-python.sh looks for a start without -I in the scripts and workflows.

echo "== A block description counts with all its lines =="
long_line="$(printf 'x%.0s' {1..1024})"
for style in '>-' '|'; do
    dir="$(fixture block_long "${hdr}description: $style\n  Use when doing X\n\n  $long_line\nlicense: MIT\n---\n# T\n")"
    expect_output expect-present "hard limit 1024" "[fallback] a second line counts in a $style block" "$(run_validator fallback "$dir")"
done

echo "----------------------------------------"
echo "Passed: $PASS  Failed: $FAIL"
[[ $FAIL -eq 0 ]] || { echo "Smoke tests FAILED"; exit 1; }
echo "All validator smoke tests passed"
