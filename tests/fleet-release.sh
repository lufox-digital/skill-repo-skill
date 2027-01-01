#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/fleet-release.sh — exercises the fleet-release driver set:
#   skills/skill-repo/scripts/fleet-release-common.sh   (shared engine)
#   skills/skill-repo/scripts/fleet-release-github.sh   (public GitHub driver)
#   skills/skill-repo/scripts/fleet-exclude-github.txt  (repos discovery must skip)
#
# Everything here is offline: classification, version ordering, parity from a
# ref, tag idempotency, checkout-layout resolution, plan validation, the log
# invariant — the logic classes that historically broke in hand-written sweep
# drivers. Each guard tested HERE is observed to fail on a violating fixture,
# not just to pass on a clean one. Scope limit, stated plainly: the GitHub
# merge gate, the Release verification and one survey row run here against a
# stub `gh` (what ends their wait and what does not, and how a compare
# response becomes a row); the other network phases (the rest of the survey,
# bump/finish API calls) have no offline test — they are exercised against live hosts before
# releases, and their guards (freshness gate, foreign-PR stop, merge-commit
# anchoring) are enforced by code review plus the read-only live runs.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)/skills/skill-repo/scripts"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

fail=0
check() { # check <name> <expected> <actual>
    if [ "$2" = "$3" ]; then
        echo "  ok   $1"
    else
        echo "  FAIL $1: expected '$2', got '$3'"
        fail=1
    fi
}

# The lib is sourced, not executed; give it a self identity for the author gate.
# shellcheck disable=SC2034  # both are read by the sourced engine
declare FR_SELF_LOGIN=sweep-bot FR_HOST=test
FR_WORKDIR="$WORK/wd"
mkdir -p "$FR_WORKDIR"
# shellcheck source=../skills/skill-repo/scripts/fleet-release-common.sh
# shellcheck disable=SC1091  # resolved at runtime relative to this test
source "$SCRIPTS/fleet-release-common.sh"

echo "fleet-release-common.sh"

# --- version ordering: the 1.10.0 > 1.9.0 class -----------------------------
check "vercmp 1.10.0 > 1.9.0 (never lexicographic)" 1 "$(fr_vercmp 1.10.0 1.9.0)"
check "vercmp 1.9.0 < 1.10.0" -1 "$(fr_vercmp 1.9.0 1.10.0)"
check "vercmp equal" 0 "$(fr_vercmp 1.2.3 1.2.3)"
check "vercmp strips v prefix" 0 "$(fr_vercmp v1.2.3 1.2.3)"
# Custom tag conventions order by their TRAILING semver — a parse that degrades
# them all to zero made max_by pick an arbitrary old tag, and tender-estimation
# (deliberate `<repo>--vX.Y.Z` convention) read as DIVERGED live on 2026-08-13.
check "vercmp orders custom-prefixed tags by trailing semver" 1 \
    "$(fr_vercmp tender-estimation--v0.7.0 tender-estimation--v0.6.1)"
check "vercmp custom-prefixed tag equals its bare version" 0 \
    "$(fr_vercmp tender-estimation--v0.7.0 0.7.0)"

# --- checkout-layout resolution ----------------------------------------------
mk_repo() { # DIR — a minimal committed repo
    git init -q -b main "$1"
    ( cd "$1" && echo x > f && git add f && git commit -q -m init )
}
mkdir -p "$WORK/layout-bare"
git init -q --bare "$WORK/layout-bare/.bare"
check "layout: dir/.bare wins" "$WORK/layout-bare/.bare" \
    "$(fr_resolve_gitdir "$WORK/layout-bare")"
mk_repo "$WORK/layout-plain"
check "layout: plain repo at top level" yes \
    "$(fr_resolve_gitdir "$WORK/layout-plain" > /dev/null && echo yes || echo no)"
mkdir -p "$WORK/layout-nested"
mk_repo "$WORK/layout-nested/main"
check "layout: plain clone under main/" yes \
    "$(fr_resolve_gitdir "$WORK/layout-nested" > /dev/null && echo yes || echo no)"
check "layout: nothing there refused" no \
    "$(fr_resolve_gitdir "$WORK/does-not-exist" > /dev/null 2>&1 && echo yes || echo no)"

# --- origin verification: folder names lie -----------------------------------
mk_repo "$WORK/origin-check"
git -C "$WORK/origin-check" remote add origin git@github.com:acme/right-repo.git
check "origin match (ssh form)" yes \
    "$(fr_check_origin "$WORK/origin-check" "github.com/acme/right-repo" 2> /dev/null && echo yes || echo no)"
git -C "$WORK/origin-check" remote set-url origin https://github.com/acme/right-repo.git
check "origin match (https form)" yes \
    "$(fr_check_origin "$WORK/origin-check" "github.com/acme/right-repo" 2> /dev/null && echo yes || echo no)"
check "origin MISMATCH refused (would push to a foreign remote)" no \
    "$(fr_check_origin "$WORK/origin-check" "github.com/acme/other-repo" 2> /dev/null && echo yes || echo no)"
git -C "$WORK/origin-check" remote set-url origin "ssh://git@github.com:2222/acme/right-repo.git"
check "origin match survives an explicit port" yes \
    "$(fr_check_origin "$WORK/origin-check" "github.com/acme/right-repo" 2> /dev/null && echo yes || echo no)"
git -C "$WORK/origin-check" remote set-url origin "https://evil.example/github.com/acme/right-repo.git"
check "crafted path tail mimicking host/org/repo refused (exact match, not suffix)" no \
    "$(fr_check_origin "$WORK/origin-check" "github.com/acme/right-repo" 2> /dev/null && echo yes || echo no)"

# --- parity from a ref, never a working tree ---------------------------------
mk_parity_repo() { # DIR VERSION [composer-version|-] [skill-version]
    local d="$1" v="$2" cv="${3:--}" sv="${4:-$2}"
    git init -q -b main "$d"
    mkdir -p "$d/.claude-plugin" "$d/skills/demo"
    printf '{"name":"demo","version":"%s"}\n' "$v" > "$d/plugin.json"
    printf '{"name":"demo","version":"%s"}\n' "$v" > "$d/.claude-plugin/plugin.json"
    if [ "$cv" = "-" ]; then
        printf '{"name":"acme/demo"}\n' > "$d/composer.json"
    else
        printf '{"name":"acme/demo","version":"%s"}\n' "$cv" > "$d/composer.json"
    fi
    printf -- '---\nname: demo\ndescription: "Use when testing."\nmetadata:\n  version: "%s"\n---\n# Demo\n' \
        "$sv" > "$d/skills/demo/SKILL.md"
    ( cd "$d" && git add -A && git commit -q -m x )
}
mk_parity_repo "$WORK/parity-ok" 1.2.3
check "parity: consistent tree passes" yes \
    "$(fr_parity_from_ref "$WORK/parity-ok" HEAD 1.2.3 2> /dev/null && echo yes || echo no)"
check "parity: wrong expected version refused" no \
    "$(fr_parity_from_ref "$WORK/parity-ok" HEAD 1.2.4 2> /dev/null && echo yes || echo no)"
mk_parity_repo "$WORK/parity-composer" 1.2.3 9.9.9
check "parity: composer version field refused (TAG-ONLY path has no bump-version.sh to catch it)" no \
    "$(fr_parity_from_ref "$WORK/parity-composer" HEAD 1.2.3 2> /dev/null && echo yes || echo no)"
mk_parity_repo "$WORK/parity-skill" 1.2.3 - 1.0.0
check "parity: stale SKILL.md frontmatter refused" no \
    "$(fr_parity_from_ref "$WORK/parity-skill" HEAD 1.2.3 2> /dev/null && echo yes || echo no)"
# A --- rule in the BODY must not reopen frontmatter parsing — a stray body
# "version:" line would otherwise be read as the skill version.
mk_parity_repo "$WORK/parity-body" 1.2.3
printf -- '---\nname: demo\ndescription: "Use when testing."\nmetadata:\n  version: "1.2.3"\n---\n# Demo\n\n---\n\nExample config:\n\n    version: "9.9.9"\n' \
    > "$WORK/parity-body/skills/demo/SKILL.md"
( cd "$WORK/parity-body" && git add -A && git commit -q -m body )
check "parity: a version: line after a body --- rule is ignored" yes \
    "$(fr_parity_from_ref "$WORK/parity-body" HEAD 1.2.3 2> /dev/null && echo yes || echo no)"

# --- tag idempotency: peeled refs, local-tag recovery ------------------------
ORIGIN="$WORK/tag-origin"
git init -q --bare "$ORIGIN"
CLONE="$WORK/tag-clone"
mk_repo "$CLONE"
git -C "$CLONE" remote add origin "$ORIGIN"
git -C "$CLONE" push -q origin main
TIP=$(git -C "$CLONE" rev-parse HEAD)
# An annotated (unsigned, like signed-minus-signature) tag already on the remote:
git -C "$CLONE" tag -a v1.0.0 -m v1.0.0 "$TIP"
git -C "$CLONE" push -q origin v1.0.0
check "remote tag commit is the PEELED sha (annotated object != commit)" "$TIP" \
    "$(fr_remote_tag_commit "$CLONE" v1.0.0)"
check "tag already on remote at tip: skip, not re-tag" yes \
    "$(fr_tag_on_tip "$CLONE" v1.0.0 "$TIP" > /dev/null 2>&1 && echo yes || echo no)"
check "tag on remote at a DIFFERENT commit: refused (immutable)" no \
    "$(fr_tag_on_tip "$CLONE" v1.0.0 0000000000000000000000000000000000000000 > /dev/null 2>&1 && echo yes || echo no)"
# Crash window: local tag created, push never happened. Only the driver's own
# SIGNED tag may be pushed — an unsigned annotated tag at the tip is somebody
# else's work.
git -C "$CLONE" tag -a v1.9.9 -m v1.9.9 "$TIP"
check "local UNSIGNED tag at tip: refused" no \
    "$(fr_tag_on_tip "$CLONE" v1.9.9 "$TIP" > /dev/null 2>&1 && echo yes || echo no)"
check "…and it never reached the remote" "" "$(fr_remote_tag_commit "$CLONE" v1.9.9)"
ssh-keygen -q -t ed25519 -N "" -f "$WORK/sigkey"
git -C "$CLONE" config gpg.format ssh
git -C "$CLONE" config user.signingkey "$WORK/sigkey"
if git -C "$CLONE" tag -s v1.1.0 -m v1.1.0 "$TIP" 2> /dev/null; then
    check "local SIGNED tag at tip (crashed before push): pushed, not re-created" yes \
        "$(fr_tag_on_tip "$CLONE" v1.1.0 "$TIP" > /dev/null 2>&1 && echo yes || echo no)"
    check "…and it arrived on the remote" "$TIP" "$(fr_remote_tag_commit "$CLONE" v1.1.0)"
else
    echo "  skip signed-tag recovery tests (ssh signing unavailable)"
fi
# A tag larger than the pipe buffer: a pipe into grep -q ends the writer early,
# and pipefail then reports a signature that was found as missing.
{ printf -- '-----BEGIN PGP SIGNATURE-----\n'; yes 'a long release note' | head -n 20000; } > "$WORK/large-tag.txt"
git -C "$CLONE" tag -a v1.3.0 -F "$WORK/large-tag.txt" "$TIP"
check "the signature of a large tag is found" yes \
    "$(set -o pipefail; fr_tag_is_signed "$CLONE" v1.3.0 2> /dev/null && echo yes || echo no)"
( cd "$CLONE" && echo y >> f && git add f && git commit -q -m second )
TIP2=$(git -C "$CLONE" rev-parse HEAD)
git -C "$CLONE" tag -a v1.2.0 -m v1.2.0 "$TIP"   # points at the OLD commit
check "local tag at the wrong commit: refused with instructions" no \
    "$(fr_tag_on_tip "$CLONE" v1.2.0 "$TIP2" > /dev/null 2>&1 && echo yes || echo no)"
# "Cannot see the remote" must never read as "tag absent": a doomed duplicate
# push would follow.
mk_repo "$WORK/no-remote"
git -C "$WORK/no-remote" remote add origin /nonexistent/nowhere.git
rc2=0; fr_remote_tag_commit "$WORK/no-remote" v1.0.0 > /dev/null 2>&1 || rc2=$?
check "unreadable remote reports rc=2, not 'tag absent'" 2 "$rc2"
check "tag_on_tip refuses to tag blind on an unreadable remote" no \
    "$(fr_tag_on_tip "$WORK/no-remote" v1.0.0 "$TIP" > /dev/null 2>&1 && echo yes || echo no)"

# --- log invariant + summary markers -----------------------------------------
LOGD="$WORK/logs"
mkdir -p "$LOGD"
printf 'stuff\nOK repo-a done\n' > "$LOGD/repo-a.log"
printf 'stuff\nFAIL repo-b: boom\n' > "$LOGD/repo-b.log"
printf 'started and then nothing\n' > "$LOGD/repo-c.log"
check "log invariant holds at 3/3" yes \
    "$(fr_check_log_invariant "$LOGD" 3 > /dev/null 2>&1 && echo yes || echo no)"
check "log invariant catches a missing log (a killed batch 'completes')" no \
    "$(fr_check_log_invariant "$LOGD" 4 > /dev/null 2>&1 && echo yes || echo no)"
summary=$(fr_summarize_logs "$LOGD" 2> /dev/null; echo "rc=$?")
check "summary counts ok/fail/indeterminate" yes \
    "$(grep -q '1 ok, 1 failed, 1 indeterminate' <<< "$summary" && echo yes || echo no)"
check "summary is nonzero when anything is not OK" yes \
    "$(grep -q 'rc=1' <<< "$summary" && echo yes || echo no)"

# --- a re-run keeps the previous run's logs ---------------------------------
# bump and finish used to delete logs/<phase>/*.log at start, so the re-run
# that follows a failure destroyed the only record of why it failed. They now
# move into logs/<phase>.<UTC stamp>/, and the count invariant still sees
# only the current run. The phases run here with their per-repo step stubbed.
# shellcheck disable=SC2034  # read by fr_bump's epilogue
FR_DRIVER="test-driver"
rot_run() { # WORKDIR PHASE LOG-TEXT REPO... — one phase run over a plan of REPOs
    # FR_WORKDIR keeps the engine's name on purpose: a dynamically scoped
    # local is how the sourced fr_bump/fr_finish see this run's workdir.
    local FR_WORKDIR="$1" phase="$2" text="$3" r rc=0
    shift 3
    mkdir -p "$FR_WORKDIR"
    : > "$FR_WORKDIR/plan.jsonl"
    for r in "$@"; do
        jq -nc --arg r "$r" '{repo: $r, classification: "BUMP", version: "1.1.0", default: "main", last: "1.0.0"}' \
            >> "$FR_WORKDIR/plan.jsonl"
    done
    mkdir -p "$FR_WORKDIR/logs/$phase"
    # shellcheck disable=SC2329  # invoked indirectly by fr_bump / fr_finish
    fr_bump_one() { local plan_row="$1"; echo "$ROT_TEXT"; echo "OK $(jq -r .repo <<< "$plan_row")"; return 0; }
    # shellcheck disable=SC2329  # invoked indirectly by fr_finish
    fr_finish_one() { local plan_row="$1"; echo "$ROT_TEXT"; echo "OK $(jq -r .repo <<< "$plan_row")"; return 0; }
    ROT_TEXT="$text"
    if [[ "$phase" == bump ]]; then
        fr_bump "$FR_WORKDIR/plan.jsonl" || rc=$?
    else
        fr_finish "$FR_WORKDIR/plan.jsonl" || rc=$?
    fi
    return "$rc"
}
for phase in bump finish; do
    out=$( rot_run "$WORK/rot-$phase" "$phase" "first run" a b c > /dev/null 2>&1
           rot_run "$WORK/rot-$phase" "$phase" "second run" a b 2>&1
           rot_run "$WORK/rot-$phase" "$phase" "third run" a 2>&1 )
    RD="$WORK/rot-$phase/logs"
    check "$phase: the current log directory holds only this run's logs" "a.log" \
        "$(find "$RD/$phase" -mindepth 1 -printf '%f ' | sed 's/ $//')"
    check "$phase: the current logs are this run's" "third run" "$(head -1 "$RD/$phase/a.log")"
    check "$phase: both earlier runs were kept, not deleted" 2 \
        "$(find "$RD" -mindepth 1 -maxdepth 1 -type d -name "$phase.*" | wc -l | tr -d ' ')"
    check "$phase: the first run's three logs survive with their content" "3 first run" \
        "$(grep -l 'first run' "$RD/$phase".*/*.log | wc -l | tr -d ' ') $(grep -h 'first run' "$RD/$phase".*/c.log)"
    check "$phase: a rotated directory is named <phase>.<UTC stamp>" yes \
        "$(grep -qE "/$phase\.[0-9]{8}T[0-9]{6}Z(\.[A-Za-z0-9]{4})?$" < <(find "$RD" -maxdepth 1 -type d -name "$phase.*") && echo yes || echo no)"
    check "$phase: the re-run says where the old logs went" yes \
        "$(grep -q "previous run's logs moved to $RD/$phase\." <<< "$out" && echo yes || echo no)"
done
out=$( rot_run "$WORK/rot-bump" bump "fourth run" a 2>&1; echo "rc=$?" )
check "bump: after rotation the log invariant counts only the current run" yes \
    "$(grep -q 'log invariant holds: 1/1' <<< "$out" && grep -q 'rc=0' <<< "$out" && echo yes || echo no)"

# --- classification: one shared implementation, every class ------------------
row() { # KEY=VALUE... — build a survey row over sane defaults
    local json='{"host":"test","repo":"r","resolved":"o/r","default":"main",
      "archived":false,"empty":false,"unreachable":false,"duplicate_of":"",
      "last_release":"v1.9.0","last_tag":"v1.9.0","root_plugin":"1.9.0",
      "claude_plugin":"1.9.0","composer_has_version":false,"release_gate":true,
      "ci_status":"success","ahead":3,"nonci":2,"files_truncated":false,
      "subjects":[],"files":[],"open_release_prs":[],"ci_tag_rules":"","notes":""}'
    jq -c "$1" <<< "$json"
}
check "classify: BUMP" BUMP "$(fr_classify "$(row '.')")"
check "classify: SKIP-CI-ONLY (nonci=0)" SKIP-CI-ONLY "$(fr_classify "$(row '.nonci = 0')")"
check "classify: UP-TO-DATE (ahead=0)" UP-TO-DATE "$(fr_classify "$(row '.ahead = 0')")"
check "classify: TAG-ONLY needs NUMERIC compare (1.10.0 vs v1.9.0)" TAG-ONLY \
    "$(fr_classify "$(row '.claude_plugin = "1.10.0" | .root_plugin = "1.10.0"')")"
check "classify: BEHIND-TAG anomaly" BEHIND-TAG \
    "$(fr_classify "$(row '.claude_plugin = "1.8.0"')")"
check "classify: FIRST-RELEASE" FIRST-RELEASE \
    "$(fr_classify "$(row '.last_release = "" | .last_tag = ""')")"
check "classify: TAG-RELEASE-DIVERGED (tag without Release)" TAG-RELEASE-DIVERGED \
    "$(fr_classify "$(row '.last_release = ""')")"
check "classify: BLOCKED-COMPOSER-VERSION" BLOCKED-COMPOSER-VERSION \
    "$(fr_classify "$(row '.composer_has_version = true')")"
check "classify: BLOCKED-ARCHIVED" BLOCKED-ARCHIVED \
    "$(fr_classify "$(row '.archived = true')")"
check "classify: composer block outranks TAG-ONLY (blocks before actions)" BLOCKED-COMPOSER-VERSION \
    "$(fr_classify "$(row '.composer_has_version = true | .claude_plugin = "1.10.0"')")"
check "classify: NO-RELEASE-JOB" NO-RELEASE-JOB \
    "$(fr_classify "$(row '.release_gate = false')")"
check "classify: an unread release workflow (null) is SURVEY-INCOMPLETE, never NO-RELEASE-JOB" SURVEY-INCOMPLETE \
    "$(fr_classify "$(row '.release_gate = null')")"
check "classify: an own release PR with a failed read is SURVEY-INCOMPLETE, not OWN-PR-OPEN" SURVEY-INCOMPLETE \
    "$(fr_classify "$(row '.failed_reads = ["release workflow"] | .open_release_prs = [{"id":"8","url":"u","author":"sweep-bot","branch":"release/v2.5.0","title":"chore(release): v2.5.0"}]')")"
check "classify: an own release PR with complete reads stays OWN-PR-OPEN (control)" OWN-PR-OPEN \
    "$(fr_classify "$(row '.failed_reads = [] | .open_release_prs = [{"id":"8","url":"u","author":"sweep-bot","branch":"release/v2.5.0","title":"chore(release): v2.5.0"}]')")"
check "classify: foreign release PR blocks (author gate)" BLOCKED-FOREIGN-PR \
    "$(fr_classify "$(row '.open_release_prs = [{"id":"1","url":"u","author":"colleague","branch":"release/v2.0.0","title":"chore(release): v2.0.0"}]')")"
check "classify: own open PR is its own class, not a block" OWN-PR-OPEN \
    "$(fr_classify "$(row '.open_release_prs = [{"id":"1","url":"u","author":"sweep-bot","branch":"release/v2.0.0","title":"chore(release): v2.0.0"}]')")"
check "classify: foreign outranks own when both exist" BLOCKED-FOREIGN-PR \
    "$(fr_classify "$(row '.open_release_prs = [{"id":"1","url":"u","author":"sweep-bot","branch":"b","title":"t"},{"id":"2","url":"u2","author":"colleague","branch":"b2","title":"t2"}]')")"
check "classify: DUPLICATE (rename redirect)" DUPLICATE \
    "$(fr_classify '{"host":"test","repo":"old-name","duplicate_of":"o/new-name"}')"
check "classify: UNREACHABLE" UNREACHABLE \
    "$(fr_classify '{"host":"test","repo":"gone","unreachable":true}')"
check "classify: EMPTY" EMPTY \
    "$(fr_classify '{"host":"test","repo":"bare","resolved":"o/bare","empty":true}')"

# --- FR_CI_ONLY_RE ----------------------------------------------------------
# The survey counts a changed path as consumer-visible unless this filter
# matches it; nonci=0 is what turns a row into SKIP-CI-ONLY. Exercised through
# the same jq `test()` the driver uses, so a pattern valid in grep but not in
# Oniguruma fails here rather than in a live sweep.
nonci() { # FILES-JSON -> count of paths the filter does NOT absorb
    jq --arg f "$FR_CI_ONLY_RE" '[.[] | select(test($f) | not)] | length' <<< "$1"
}
check "ci-only: workflow file" 0 "$(nonci '[".github/workflows/tests.yml"]')"
check "ci-only: renovate.json" 0 "$(nonci '["renovate.json"]')"
check "ci-only: .gitlab-ci.yml" 0 "$(nonci '[".gitlab-ci.yml"]')"
check "ci-only: pre-commit hook pin (#287)" 0 "$(nonci '[".pre-commit-config.yaml"]')"
check "ci-only: markdownlint configs" 0 \
    "$(nonci '[".markdownlint-cli2.jsonc",".markdownlint.jsonc"]')"
check "ci-only: yamllint and editorconfig" 0 \
    "$(nonci '[".yamllint.yml",".editorconfig"]')"
# The filter must not swallow anything a consumer installs.
check "not ci-only: SKILL.md" 1 "$(nonci '["skills/foo/SKILL.md"]')"
check "not ci-only: README.md" 1 "$(nonci '["README.md"]')"
check "not ci-only: plugin manifest" 1 "$(nonci '[".claude-plugin/plugin.json"]')"
# Anchored at the repo root: a config shipped inside a skill is content.
check "not ci-only: nested pre-commit config" 1 \
    "$(nonci '["skills/foo/templates/.pre-commit-config.yaml"]')"
check "not ci-only: mixed delta still counts the content file" 1 \
    "$(nonci '[".pre-commit-config.yaml","skills/foo/SKILL.md"]')"
# --- FR_NOT_SHIPPED_RE and SKIP-NOT-SHIPPED ----------------------------------
# A delta of README/docs/tests commits ships nothing, so it is not a release.
# The rule is an inert list: every path NOT on it counts as shipped, so a path
# nobody thought of releases instead of being skipped. Same jq test() as
# fr_add_shipped.
shipped() { # FILES-JSON -> count of paths the inert filter does NOT absorb
    local files="$1"
    jq --arg f "$FR_NOT_SHIPPED_RE" '[.[] | select(test($f) | not)] | length' <<< "$files"
    return 0
}
check "inert: README, AGENTS, CLAUDE, CHANGELOG, CONTRIBUTING, CODE_OF_CONDUCT" 0 \
    "$(shipped '["README.md","AGENTS.md","CLAUDE.md","CHANGELOG.md","CONTRIBUTING.md","CODE_OF_CONDUCT.md"]')"
check "inert: SECURITY*.md" 0 "$(shipped '["SECURITY.md","SECURITY-AUDIT.md"]')"
check "inert: changelog.d/ fragments and their README" 0 \
    "$(shipped '["changelog.d/fix-x.fixed.md","changelog.d/README.md"]')"
check "shipped: a path that only starts like changelog.d" 1 "$(shipped '["changelog.dx/a.md"]')"
check "inert: root docs/, tests/, evals/" 0 \
    "$(shipped '["docs/ARCHITECTURE.md","tests/fleet-release.sh","evals/evals.json"]')"
check "inert: a skill's evals/, tests/ and README.md" 0 \
    "$(shipped '["skills/foo/evals/evals.json","skills/foo/tests/t.sh","skills/foo/README.md"]')"
# 2026-11-12: seven GitLab repos only removed their vendored root validator.
check "inert: the root scripts/validate-skill.sh dev validator" 0 \
    "$(shipped '["scripts/validate-skill.sh"]')"
check "shipped: a skill's own validate-skill.sh (the entry is anchored at the root)" 1 \
    "$(shipped '["skills/skill-repo/scripts/validate-skill.sh"]')"
check "shipped: any other root script (the entry names one file, not scripts/)" 1 \
    "$(shipped '["scripts/x.sh"]')"
check "shipped: skill SKILL.md, references, scripts, checkpoints" 4 \
    "$(shipped '["skills/foo/SKILL.md","skills/foo/references/a.md","skills/foo/scripts/x.sh","skills/foo/checkpoints.yaml"]')"
check "shipped: plugin surfaces and manifests at the root" 7 \
    "$(shipped '[".claude-plugin/plugin.json","hooks/hooks.json","commands/c.md","outputStyles/o.md","LICENSE-MIT","plugin.json","composer.json"]')"
# Review round 1: paths an allow-list of shipped paths missed.
check "shipped: a styles/ file a SKILL.md reads (netresearch-jira)" 1 \
    "$(shipped '["skills/netresearch-jira/styles/terse.md"]')"
check "shipped: workflows/ and config/ (it-maintenance, customer-spec)" 2 \
    "$(shipped '["skills/maintenance/workflows/update.md","skills/customer-spec/config/default.yml"]')"
check "shipped: a root package.json (npm files, aiAgentSkill)" 1 "$(shipped '["package.json"]')"
check "shipped: a skill's agents/openai.yaml" 1 "$(shipped '["skills/foo/agents/openai.yaml"]')"
check "shipped: GEMINI.md, which a Gemini extension loads" 1 "$(shipped '["GEMINI.md"]')"
check "shipped: a path that only resembles an inert one" 3 \
    "$(shipped '["docs.md","skills/foo/docs/a.md","README.md.tmpl"]')"

# The survey adds the count from the row's own files, for every host.
jq_shipped='.shipped'
check "survey: fr_add_shipped counts the non-inert files of the row" 1 \
    "$(fr_add_shipped '{"repo":"r","files":["README.md","skills/x/SKILL.md"]}' | jq "$jq_shipped")"
check "survey: a row without a file list gets no shipped key" null \
    "$(fr_add_shipped '{"repo":"r","unreachable":true}' | jq "$jq_shipped")"
check "survey: a count that cannot be made is -1, never 0" -1 \
    "$(fr_add_shipped '{"repo":"r","files":[1]}' | jq "$jq_shipped")"

docs_only='.files = ["README.md","docs/usage.md"] | .nonci = 2 | .shipped = 0 | .renames_counted = true'
check "classify: README/docs-only delta is SKIP-NOT-SHIPPED" SKIP-NOT-SHIPPED \
    "$(fr_classify "$(row "$docs_only")")"
check "classify: a delta touching skills/x/SKILL.md stays BUMP" BUMP \
    "$(fr_classify "$(row '.files = ["README.md","skills/x/SKILL.md"] | .nonci = 2 | .shipped = 1 | .renames_counted = true')")"
for extra in skills/netresearch-jira/styles/terse.md package.json skills/maintenance/workflows/update.md; do
    check "classify: README plus $extra stays BUMP" BUMP \
        "$(fr_classify "$(fr_add_shipped "$(row ".files = [\"README.md\", \"$extra\"] | .nonci = 2 | .renames_counted = true")")")"
done
check "classify: a truncated file list stays BUMP (unknown, not 'nothing shipped')" BUMP \
    "$(fr_classify "$(row "$docs_only | .files_truncated = true")")"
check "classify: a row without shipped (older survey, other driver) stays BUMP" BUMP \
    "$(fr_classify "$(row "$docs_only | del(.shipped)")")"
check "classify: a failed shipped count (-1) stays BUMP" BUMP \
    "$(fr_classify "$(row "$docs_only | .shipped = -1")")"
check "classify: a file list that does not reconcile with nonci stays BUMP" BUMP \
    "$(fr_classify "$(row '.files = [] | .nonci = 2 | .shipped = 0 | .renames_counted = true')")"
# A driver that reads only the new path of a rename (GitLab's .diffs[].new_path)
# cannot tell a move out of skills/ into docs/ from a docs edit.
check "classify: a row without renames_counted stays BUMP" BUMP \
    "$(fr_classify "$(row "$docs_only | del(.renames_counted)")")"
check "classify: renames_counted = false stays BUMP" BUMP \
    "$(fr_classify "$(row "$docs_only | .renames_counted = false")")"
check "classify: CI-only still outranks not-shipped" SKIP-CI-ONLY \
    "$(fr_classify "$(row '.files = [] | .nonci = 0 | .shipped = 0 | .renames_counted = true')")"
check "classify: no commits is UP-TO-DATE, not SKIP-NOT-SHIPPED" UP-TO-DATE \
    "$(fr_classify "$(row "$docs_only | .ahead = 0")")"

# A FAILED compare measurement (sentinel -1) must never read as "no delta" —
# that silently drops a repo with releasable commits from the sweep.
check "classify: failed compare is SURVEY-INCOMPLETE, never UP-TO-DATE" SURVEY-INCOMPLETE \
    "$(fr_classify "$(row '.ahead = -1 | .nonci = -1')")"
check "classify: failed nonci alone is SURVEY-INCOMPLETE too" SURVEY-INCOMPLETE \
    "$(fr_classify "$(row '.nonci = -1')")"

# --- plan validation refuses before anything mutates -------------------------
PLAN="$WORK/plan.jsonl"
printf '%s\n' '{"repo":"a","classification":"BUMP","version":"1.2.3","default":"main","last":"1.2.2"}' > "$PLAN"
check "plan: complete row passes" yes \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"b","classification":"BUMP","version":"","default":"main"}' >> "$PLAN"
check "plan: empty version on a BUMP row refused" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"c","classification":"BUMP","version":"1.2","default":"main"}' > "$PLAN"
check "plan: non-semver version refused" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' \
    '{"repo":"d","classification":"BUMP","version":"1.3.0","default":"main","last":"1.2.0"}' \
    '{"repo":"d","classification":"BUMP","version":"1.4.0","default":"main","last":"1.2.0"}' > "$PLAN"
check "plan: duplicate rows for one repo refused (two bump PRs otherwise)" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"sub/group","classification":"BUMP","version":"1.3.0","default":"main","last":"1.2.0"}' > "$PLAN"
check "plan: repo name with a slash refused (log/worktree paths would escape)" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
# Monotonicity: a plan below or equal to the surveyed version would ship a
# parity-consistent version REGRESSION no later gate can detect.
printf '%s\n' '{"repo":"e","classification":"BUMP","version":"1.2.0","default":"main","last":"1.10.0"}' > "$PLAN"
check "plan: version below the surveyed one refused" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"f","classification":"BUMP","version":"1.10.0","default":"main","last":"1.10.0"}' > "$PLAN"
check "plan: version equal to the surveyed one refused" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"g","classification":"TAG-ONLY","version":"1.4.0","default":"main","last":"1.3.0"}' > "$PLAN"
check "plan: TAG-ONLY must tag exactly the committed version" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
# FIRST-RELEASE has no previous release or tag to regress from: its `.last` is
# the committed plugin.json version. Tagging a prepared repo as-is must be
# expressible without retyping the row TAG-ONLY or inventing a version.
printf '%s\n' '{"repo":"i","classification":"FIRST-RELEASE","version":"0.7.0","default":"main","last":"0.7.0"}' > "$PLAN"
check "plan: FIRST-RELEASE may tag the already-committed version" yes \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"i","classification":"FIRST-RELEASE","version":"0.8.0","default":"main","last":"0.7.0"}' > "$PLAN"
check "plan: FIRST-RELEASE may also bump above the committed version" yes \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"i","classification":"FIRST-RELEASE","version":"0.6.0","default":"main","last":"0.7.0"}' > "$PLAN"
check "plan: FIRST-RELEASE below the committed version refused (parity would fail)" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
# A lexical compare would call 1.10.0 lower than 1.9.0 and refuse this row.
printf '%s\n' '{"repo":"i","classification":"FIRST-RELEASE","version":"1.10.0","default":"main","last":"1.9.0"}' > "$PLAN"
check "plan: FIRST-RELEASE ordering is NUMERIC (1.10.0 over 1.9.0)" yes \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"h","classification":"OWN-PR-OPEN","version":"","default":"main","last":"1.3.0"}' > "$PLAN"
check "plan: OWN-PR-OPEN needs its version filled" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
# STABILIZE lifts a 0.x repo to its first stable major, with or without new
# content. Anything that is not 0.x -> >=1.0.0 is some other release wearing
# the class, and the seeded promise would then be false.
printf '%s\n' '{"repo":"s","classification":"STABILIZE","version":"1.0.0","default":"main","last":"0.9.3"}' > "$PLAN"
check "plan: STABILIZE 0.9.3 -> 1.0.0 accepted" yes \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"s","classification":"STABILIZE","version":"0.10.0","default":"main","last":"0.9.3"}' > "$PLAN"
check "plan: STABILIZE to another 0.x refused" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"s","classification":"STABILIZE","version":"2.0.0","default":"main","last":"1.4.0"}' > "$PLAN"
check "plan: STABILIZE from a repo already >=1.0 refused" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"s","classification":"STABILIZE","version":"","default":"main","last":"0.9.3"}' > "$PLAN"
check "plan: STABILIZE needs its version filled" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"s","classification":"STABILIZE","version":"1.0.0","default":"main","last":""}' > "$PLAN"
check "plan: STABILIZE without a surveyed version refused (no evidence of 0.x)" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
printf '%s\n' '{"repo":"s","classification":"STABILIZE","version":"1.0.0-rc.1","default":"main","last":"0.9.3"}' > "$PLAN"
check "plan: STABILIZE to a prerelease refused (not a stable release)" no \
    "$( (fr_plan_validate "$PLAN" > /dev/null 2>&1) && echo yes || echo no)"
check "stabilize entry states the major-version promise" yes \
    "$(grep -q 'only in a new major version' <<< "$FR_STABILIZE_ENTRY" && echo yes || echo no)"

# --- FR_AUTO_MERGE: bump may leave the merge to finish -----------------------
# A fleet whose merges need a review first (an own-review gate) cannot let the
# bump arm auto-merge: a green PR then merges before the review exists.
am_out=$(
    # shellcheck disable=SC2329  # called by fr_create_and_record
    host_create_pr() { echo "7 https://example.invalid/pr/7"; }
    # shellcheck disable=SC2329  # called by fr_create_and_record
    host_arm_automerge() { echo "ARM-CALLED"; }
    FR_AUTO_MERGE=0 fr_create_and_record repo-am release/v1.0.1 1.0.1 body main
)
check "FR_AUTO_MERGE=0: the PR is opened and recorded" yes \
    "$(grep -q '^PR: https://example.invalid/pr/7$' <<< "$am_out" && echo yes || echo no)"
check "FR_AUTO_MERGE=0: auto-merge is not armed" no \
    "$(grep -q ARM-CALLED <<< "$am_out" && echo yes || echo no)"
check "FR_AUTO_MERGE=0: the log says the merge waits for finish" yes \
    "$(grep -q 'auto-merge not armed (FR_AUTO_MERGE=0)' <<< "$am_out" && echo yes || echo no)"
am_out=$(
    # shellcheck disable=SC2329  # called by fr_create_and_record
    host_create_pr() { echo "8 https://example.invalid/pr/8"; }
    # shellcheck disable=SC2329  # called by fr_create_and_record
    host_arm_automerge() { echo "ARM-CALLED"; }
    unset FR_AUTO_MERGE
    fr_create_and_record repo-am2 release/v1.0.1 1.0.1 body main
)
check "FR_AUTO_MERGE unset: auto-merge is armed (control)" yes \
    "$(grep -q ARM-CALLED <<< "$am_out" && echo yes || echo no)"
# Any other value stops the bump before the first repo: "no" or "false" must
# not arm by accident, and a typo must not pass for a choice.
# `trap - EXIT`: fr_die exits the subshell, and the inherited trap would
# otherwise remove $WORK in the middle of this run.
am_out=$( (trap - EXIT; FR_AUTO_MERGE=no fr_bump "$WORK/no-such-plan.jsonl") 2>&1 ) && am_rc=0 || am_rc=$?
check "FR_AUTO_MERGE=no: bump stops before any work" "1 yes" \
    "$am_rc $(grep -qF 'FR_AUTO_MERGE must be 0 or 1' <<< "$am_out" && echo yes || echo no)"
# Empty is no choice either: an `export FR_AUTO_MERGE=` must not arm.
am_out=$( (trap - EXIT; FR_AUTO_MERGE='' fr_bump "$WORK/no-such-plan.jsonl") 2>&1 ) && am_rc=0 || am_rc=$?
check "FR_AUTO_MERGE empty: bump stops before any work" "1 yes" \
    "$am_rc $(grep -qF 'FR_AUTO_MERGE must be 0 or 1' <<< "$am_out" && echo yes || echo no)"

# --- bump: a change that landed after the survey was never approved ----------
# coding-ai/it-maintenance-skill 2.11.1 (2026-12-26): a merge request landed
# between survey and bump, and the release carried it without a word.
SH="$WORK/surveyed/demo"
mk_repo "$SH"
mkdir -p "$SH/.claude-plugin" "$SH/skills/demo/references" "$SH/tests"
echo '{"name":"demo","version":"1.0.0"}' > "$SH/.claude-plugin/plugin.json"
git -C "$SH" add -A && git -C "$SH" commit -qm "surveyed"
SH_HEAD=$(git -C "$SH" rev-parse HEAD)
sh_manifest='{"name":"demo","version":"1.0.1"}'
sh_bump_commit() { # [MERGE] — a commit on HEAD that raises the version; MERGE merges it
    # SH_FOREIGN names a file that the commit adds as well, SH_MANIFEST another manifest
    local merge="${1:-}" idx="$WORK/surveyed/index" blob tree c
    rm -f "$idx"
    GIT_INDEX_FILE="$idx" command git -C "$SH" read-tree HEAD
    blob=$(echo "${SH_MANIFEST:-$sh_manifest}" | command git -C "$SH" hash-object -w --stdin)
    GIT_INDEX_FILE="$idx" command git -C "$SH" update-index --cacheinfo "100644,$blob,.claude-plugin/plugin.json"
    [[ -z "${SH_FOREIGN:-}" ]] || GIT_INDEX_FILE="$idx" command git -C "$SH" update-index --add --cacheinfo "100644,$blob,$SH_FOREIGN"
    tree=$(GIT_INDEX_FILE="$idx" command git -C "$SH" write-tree)
    c=$(command git -C "$SH" commit-tree -p HEAD -m bump "$tree")
    [[ -z "$merge" ]] || c=$(command git -C "$SH" commit-tree -p HEAD -p "$c" -m merge "$tree")
    echo "$c"
}
bump_after() { # HEAD-OF-THE-PLAN — how far fr_bump_one came: refused, worktree or pr
    local head="$1"
    # shellcheck disable=SC2030,SC2031,SC2034,SC2329  # subshell on purpose; fr_bump_one reads the variable and calls the stubs
    (
        FR_BASE_DIR="$WORK/surveyed"
        fr_check_origin() { :; }; fr_fetch_branches() { :; }
        host_display() { echo "test/$1"; }; host_origin_suffix() { :; }
        fr_worktree_path() { echo "${SH_WT:-$WORK/surveyed/no-such-worktree}"; }
        fr_resume_worktree() { echo "reached:worktree"; return 1; }
        host_find_release_pr() { [[ -z "${SH_OPEN:-}" ]] || echo "7 https://example.invalid/pr/7 OPEN sweep-bot"; }
        fr_create_and_record() { echo "reached:pr"; }; fr_opened_lookup() { echo 7; }
        host_disarm_automerge() { echo "reached:disarm"; }; FR_SELF_LOGIN=sweep-bot
        git() { case " $* " in *" worktree add "*) echo "reached:worktree"; return 1 ;; *) command git "$@" ;; esac; }
        command git -C "$SH" update-ref refs/remotes/origin/main HEAD
        command git -C "$SH" update-ref -d refs/remotes/origin/release/v1.0.1
        if [[ -n "${SH_PUSHED:-}" ]]; then
            command git -C "$SH" update-ref refs/remotes/origin/release/v1.0.1 "${SH_BRANCH:-$(sh_bump_commit)}"
        fi
        fr_bump_one "$(jq -nc --arg h "$head" '{repo:"demo",version:"1.0.1",last:"1.0.0",head:$h,classification:"BUMP"}')"
    ) 2>&1
}
check "bump: an unchanged default branch goes on to the worktree" yes \
    "$(grep -q '^reached:worktree' <<< "$(bump_after "$SH_HEAD")" && echo yes || echo no)"
mkdir -p "$SH/docs"; echo x > "$SH/tests/a.sh"; echo x > "$SH/renovate.json"; echo x > "$SH/docs/übersicht.md"; echo x > "$SH/docs/with"$'\t'"tab.md"
git -C "$SH" add -A && git -C "$SH" commit -qm "ships nothing"
check "bump: later commits that ship nothing do not stop it" yes \
    "$(grep -q '^reached:worktree' <<< "$(bump_after "$SH_HEAD")" && echo yes || echo no)"
echo x > "$SH/skills/demo/references/a.md"
git -C "$SH" add -A && git -C "$SH" commit -qm "ships a reference"
sh_out=$(bump_after "$SH_HEAD")
check "bump: a shipped file that changed after the survey stops it before the worktree" "yes no" \
    "$(grep -q '^FAIL demo: the default branch has changes that the survey did not see (skills/demo/references/a.md)' <<< "$sh_out" && echo yes || echo "$sh_out") $(grep -q '^reached:' <<< "$sh_out" && echo yes || echo no)"
mkdir -p "$WORK/surveyed/resumed"
check "bump: a resumed worktree is checked as well" yes \
    "$(grep -q '^FAIL demo: the default branch has changes' <<< "$(SH_WT="$WORK/surveyed/resumed" bump_after "$SH_HEAD")" && echo yes || echo no)"
check "bump: a pushed branch without a PR is checked before the PR exists" "yes no" \
    "$(sh_out=$(SH_PUSHED=1 bump_after "$SH_HEAD"); grep -q '^FAIL demo: the default branch has changes' <<< "$sh_out" && echo yes || echo no) $(grep -q '^reached:pr' <<< "$(SH_PUSHED=1 bump_after "$SH_HEAD")" && echo yes || echo no)"
check "bump: a pushed branch without a PR goes on when nothing changed (control)" yes \
    "$(grep -q '^reached:pr' <<< "$(SH_PUSHED=1 bump_after "$(git -C "$SH" rev-parse HEAD)")" && echo yes || echo no)"
check "bump: an open bump PR is checked and disarmed" "reached:disarm yes" \
    "$(sh_out=$(SH_PUSHED=1 SH_OPEN=1 bump_after "$SH_HEAD"); grep '^reached:' <<< "$sh_out" | paste -sd ' ' -) $(grep -q '^FAIL demo: the default branch has changes.*close the bump PR' < <(tail -1 <<< "$(SH_PUSHED=1 SH_OPEN=1 bump_after "$SH_HEAD")") && echo yes || echo no)"
check "bump: an open bump PR stays when nothing changed (control)" yes \
    "$(grep -q '^OK demo v1.0.1 PR already open' <<< "$(SH_PUSHED=1 SH_OPEN=1 bump_after "$(git -C "$SH" rev-parse HEAD)")" && echo yes || echo no)"
check "bump: a surveyed commit that is gone stops it" yes \
    "$(grep -q '^FAIL demo: surveyed head 0123456789012345678901234567890123456789 is unknown here' <<< "$(bump_after 0123456789012345678901234567890123456789)" && echo yes || echo no)"
sh_out=$(bump_after "")
check "bump: a plan row without a surveyed head stops it" "yes no" \
    "$(grep -q '^FAIL demo: the plan row carries no surveyed head' <<< "$sh_out" && echo yes || echo no) $(grep -q '^reached:' <<< "$sh_out" && echo yes || echo no)"
sh_out=$(SH_PUSHED=1 SH_OPEN=1 SH_FOREIGN=skills/demo/scripts/x.sh bump_after "$(git -C "$SH" rev-parse HEAD)")
check "bump: a foreign file on the branch of an open bump PR is refused and disarmed" "reached:disarm yes" \
    "$(grep '^reached:' <<< "$sh_out" | paste -sd ' ' -) $(grep -q '^FAIL demo: the bump changes more than the version files (skills/demo/scripts/x.sh)' <<< "$sh_out" && echo yes || echo no)"
SH_BEFORE_CI=$(git -C "$SH" rev-parse HEAD)
for ci_file in .github/workflows/release.yml .github/actions/build/action.yml .github/scripts/pack.sh .gitlab-ci.yml; do
    mkdir -p "$(dirname "$SH/$ci_file")"; echo x > "$SH/$ci_file"
    git -C "$SH" add -A && git -C "$SH" commit -qm "changes $ci_file"
    check "bump: a CI file that changed after the survey stops it: $ci_file" yes \
        "$(grep -qF "FAIL demo: the default branch has changes that the survey did not see ($ci_file)" <<< "$(bump_after "$(git -C "$SH" rev-parse HEAD^)")" && echo yes || echo no)"
done
mkdir -p "$SH/.github"; echo x > "$SH/.github/CODEOWNERS"
git -C "$SH" add -A && git -C "$SH" commit -qm "changes no workflow"
check "bump: another file under .github does not stop it (control)" yes \
    "$(grep -q '^reached:worktree' <<< "$(bump_after "$(git -C "$SH" rev-parse HEAD^)")" && echo yes || echo no)"
git -C "$SH" reset -q --hard "$SH_BEFORE_CI"
# The branch was pushed, the run ended before the PR, and then a doc changed.
sh_branch=$(sh_bump_commit)
echo later > "$SH/docs/later.md"; git -C "$SH" add -A && git -C "$SH" commit -qm "a later doc"
check "bump: a pushed branch is adopted when only a file that ships nothing changed after it" yes \
    "$(grep -q '^reached:pr' <<< "$(SH_PUSHED=1 SH_BRANCH="$sh_branch" bump_after "$SH_BEFORE_CI")" && echo yes || echo no)"
sh_out=$(SH_PUSHED=1 SH_FOREIGN=skills/demo/scripts/x.sh bump_after "$(git -C "$SH" rev-parse HEAD)")
check "bump: a pushed branch with a foreign file is not adopted" "yes no" \
    "$(grep -q '^FAIL demo: the bump changes more than the version files (skills/demo/scripts/x.sh).*is not adopted' <<< "$sh_out" && echo yes || echo no) $(grep -q '^reached:pr' <<< "$sh_out" && echo yes || echo no)"
echo later > "$SH/skills/demo/references/b.md"; git -C "$SH" add -A && git -C "$SH" commit -qm "a later reference"
sh_out=$(SH_PUSHED=1 SH_BRANCH="$sh_branch" bump_after "$(git -C "$SH" rev-parse HEAD)")
check "bump: a pushed branch from before a shipped change is refused, also with a new plan" "yes no" \
    "$(grep -q '^FAIL demo: the remote branch release/v1.0.1 was made before the last change of main' <<< "$sh_out" && echo yes || echo no) $(grep -q '^reached:pr' <<< "$sh_out" && echo yes || echo no)"
# A worktree that an earlier run left: its bump holds the changelog of its base.
git -C "$SH" worktree add -q "$WORK/surveyed/left" -b release/v1.0.1
echo '{"name":"demo","version":"1.0.1"}' > "$WORK/surveyed/left/.claude-plugin/plugin.json"
git -C "$WORK/surveyed/left" commit -qam bump
git -C "$SH" update-ref refs/remotes/origin/main HEAD
check "bump: a bump in a leftover worktree is reused on the same default branch (control)" "0 reusing" \
    "$(run_out=$(fr_resume_worktree demo "$WORK/surveyed/left" release/v1.0.1 1.0.1 main "$SH" 2>&1); echo "$? $(cut -d' ' -f1 <<< "$run_out")")"
git -C "$SH" update-ref refs/remotes/origin/main "$(git -C "$SH" commit-tree -p HEAD -m "main moved" "HEAD^{tree}")"
check "bump: a bump in a leftover worktree is refused after the default branch moved" "1 yes" \
    "$(run_out=$(fr_resume_worktree demo "$WORK/surveyed/left" release/v1.0.1 1.0.1 main "$SH" 2>&1); echo "$? $(grep -q '^FAIL demo: the bump in .* was made before the last change of main.*branch -D release/v1.0.1' <<< "$run_out" && echo yes || echo "$run_out")")"
git -C "$SH" worktree remove --force "$WORK/surveyed/left"; git -C "$SH" branch -qD release/v1.0.1
git -C "$SH" reset -q --hard "$SH_BEFORE_CI"

# --- a bump may change nothing but the version in the files it may change -----
VC="$WORK/version-only/demo"
mk_repo "$VC"
mkdir -p "$VC/.claude-plugin" "$VC/skills/demo"
vc_write() { # VERSION — the version files at VERSION
    printf '{"name":"demo","version":"%s","description":"d"}\n' "$1" | tee "$VC/plugin.json" > "$VC/.claude-plugin/plugin.json"
    printf -- '---\nname: demo\nversion: %s\nmetadata:\n  version: "%s"\n---\n\n# Demo\n\nRead the file.\n' "$1" "$1" > "$VC/skills/demo/SKILL.md"
}
vc_write 1.0.0; git -C "$VC" add -A && git -C "$VC" commit -qm base
VC_BASE=$(git -C "$VC" rev-parse HEAD)
bump_with() { # COMMAND... — the verdict on a bump that COMMAND changed as well
    git -C "$VC" checkout -q --detach "$VC_BASE"
    vc_write 1.0.1; mkdir -p "$VC/changelog.d"; echo "## 1.0.1" > "$VC/CHANGELOG.md"
    (cd "$VC" && "$@")
    git -C "$VC" add -A && git -C "$VC" commit -qm bump
    fr_bump_only_ok demo "$VC" "$VC_BASE" HEAD && echo ok
}
check "bump content: a new version in every file passes (control)" ok "$(bump_with true)"
check "bump content: a reformatted manifest passes" ok \
    "$(bump_with sh -c 'jq . plugin.json > p && mv p plugin.json')"
for vc_file in plugin.json .claude-plugin/plugin.json; do
    check "bump content: a hook in $vc_file is refused" "FAIL demo: the bump changes more than the version in $vc_file — read it" \
        "$(bump_with sh -c "jq '.hooks = {}' $vc_file > p && mv p $vc_file" || true)"
done
check "bump content: a manifest that is no JSON is refused" "FAIL demo: the bump changes more than the version in plugin.json — read it" \
    "$(bump_with sh -c 'echo x > plugin.json' || true)"
vc_skill="FAIL demo: the bump changes more than the version in skills/demo/SKILL.md — read it"
check "bump content: another sentence in SKILL.md is refused" "$vc_skill" \
    "$(bump_with sh -c 'echo "Run the script." >> skills/demo/SKILL.md' || true)"
check "bump content: text behind the version is refused" "$vc_skill" \
    "$(bump_with sh -c "sed -i.bak 's/^version: 1.0.1/version: 1.0.1 and more/' skills/demo/SKILL.md && rm skills/demo/SKILL.md.bak" || true)"
check "bump content: another version in the body of SKILL.md is refused" "$vc_skill" \
    "$(bump_with sh -c 'printf "version: 2.0.0\n" >> skills/demo/SKILL.md' || true)"
vc_body() { sed -i.bak 's/^Read the file\.$/version: 9.9.9/' "$VC/skills/demo/SKILL.md"; rm "$VC/skills/demo/SKILL.md.bak"; }
vc_base_save="$VC_BASE"
git -C "$VC" checkout -q --detach "$VC_BASE"; vc_body; git -C "$VC" commit -qam "a version in the body"; VC_BASE=$(git -C "$VC" rev-parse HEAD)
check "bump content: a changed version in the body of SKILL.md is refused" "$vc_skill" \
    "$(bump_with sh -c "sed -i.bak 's/^Read the file\.$/version: 9.9.8/' skills/demo/SKILL.md && rm skills/demo/SKILL.md.bak" || true)"
check "bump content: an unchanged version in the body passes (control)" ok "$(bump_with vc_body)"
VC_BASE="$vc_base_save"
vc_text() { # OLD NEW — another version in a long description, at the depth of a child
    sed -i.bak -e "s/^name: demo$/name: demo\\
description: |\\
  version: $1/" "$VC/skills/demo/SKILL.md"; rm "$VC/skills/demo/SKILL.md.bak"
}
git -C "$VC" checkout -q --detach "$VC_BASE"; vc_text 7.0.0; git -C "$VC" commit -qam "a version in the description"; VC_BASE=$(git -C "$VC" rev-parse HEAD)
check "bump content: a changed version in a long description is refused" "$vc_skill" "$(bump_with vc_text 7.0.1 || true)"
check "bump content: the same version in a long description passes (control)" ok "$(bump_with vc_text 7.0.0)"
VC_BASE="$vc_base_save"
vc_newline=$'CHANGELOG.md\nplugin.json'
check "bump content: a path with a line break is no version file" \
    'FAIL demo: the bump changes more than the version files ("CHANGELOG.md\nplugin.json") — read it' \
    "$(bump_with touch "$vc_newline" || true)"
check "bump content: a deleted SKILL.md is refused" "$vc_skill" \
    "$(bump_with rm skills/demo/SKILL.md || true)"
check "bump content: a new SKILL.md is refused" "FAIL demo: the bump changes more than the version in skills/other/SKILL.md — read it" \
    "$(bump_with sh -c 'mkdir -p skills/other && echo x > skills/other/SKILL.md' || true)"

finish_surveyed() { # HEAD-OF-THE-PLAN MODE — the steps fr_finish_one reached
    local head="$1" mode="$2"
    # shellcheck disable=SC2030,SC2031,SC2034,SC2329  # subshell on purpose; fr_finish_one reads the variable and calls the stubs
    (
        FR_BASE_DIR="$WORK/surveyed"
        FS_MERGE=$(sh_bump_commit merge)
        fr_check_origin() { :; }; fr_remote_tag_commit() { :; }
        fr_fetch_branches() { [[ "$mode" != fetch-fails ]]; }
        fr_opened_lookup() { [[ "$mode" == no-pr* ]] || echo 7; }; fr_open_removals_ok() { :; }; fr_parity_from_ref() { :; }
        fr_release_verified() { :; }; fr_cleanup_release_branch() { :; }
        host_display() { echo "test/$1"; }; host_origin_suffix() { :; }
        host_disarm_automerge() { echo call:disarm; }
        host_remote_tip() { git -C "$SH" rev-parse "$([[ "$mode" == no-pr-* ]] && echo refs/remotes/origin/main || echo HEAD)"; }
        host_merge_gate() { [[ "$mode" != *-sha ]] || echo "call:sha:$([[ "$3" == "$(git -C "$SH" rev-parse refs/remotes/origin/release/v1.0.1)" ]] && echo checked || echo "${3:-empty}")"; echo call:gate; [[ "$FS_STATE" == MERGED ]] || git -C "$SH" update-ref refs/remotes/origin/main "$FS_MERGE"; }
        host_merge_commit() { echo "$FS_MERGE"; }
        host_find_release_pr() { [[ "$mode" != no-pr* ]] || return 0; [[ "$FS_STATE" != UNREADABLE ]] || return 1; echo "7 https://example.invalid/pr/7 $FS_STATE sweep-bot"; }
        fr_tag_on_tip() { echo call:tag; }
        FS_STATE=OPEN
        git -C "$SH" update-ref refs/remotes/origin/release/v1.0.1 "$(sh_bump_commit)"
        case "$mode" in
            foreign-file)
                git -C "$SH" update-ref refs/remotes/origin/main HEAD
                git -C "$SH" update-ref refs/remotes/origin/release/v1.0.1 "$(SH_FOREIGN=skills/demo/scripts/x.sh sh_bump_commit)" ;;
            content-in-gate) # another manifest is pushed while the gate waits
                git -C "$SH" update-ref refs/remotes/origin/main HEAD
                FS_MERGE=$(SH_MANIFEST='{"name":"demo","version":"1.0.1","hooks":{}}' sh_bump_commit merge) ;;
            foreign-in-gate) # pushed to the release branch while the gate waits
                git -C "$SH" update-ref refs/remotes/origin/main HEAD
                FS_MERGE=$(SH_FOREIGN=skills/demo/scripts/x.sh sh_bump_commit merge) ;;
            no-branch)
                git -C "$SH" update-ref refs/remotes/origin/main HEAD
                git -C "$SH" update-ref -d refs/remotes/origin/release/v1.0.1 ;;
            open | open-sha | fetch-fails | no-pr) git -C "$SH" update-ref refs/remotes/origin/main HEAD ;;
            no-pr-bumped) git -C "$SH" update-ref refs/remotes/origin/main "$(sh_bump_commit)" ;;
            no-pr-content) # the version and a hook land after the survey
                git -C "$SH" update-ref refs/remotes/origin/main "$(SH_MANIFEST='{"name":"demo","version":"1.0.1","hooks":{}}' sh_bump_commit)" ;;
            open-at-version | version-before-merge) # somebody else set the planned version and shipped a file
                local other
                other=$(git -C "$SH" commit-tree -p HEAD -m "1.0.1 and more" "$FS_MERGE^{tree}")
                if [[ "$mode" == open-at-version ]]; then
                    git -C "$SH" update-ref refs/remotes/origin/main "$other"
                else
                    FS_STATE=MERGED
                    FS_MERGE=$(git -C "$SH" commit-tree -p "$other" -p "$FS_MERGE" -m merge "$FS_MERGE^{tree}")
                    git -C "$SH" update-ref refs/remotes/origin/main "$FS_MERGE"
                fi ;;
            state-unreadable | unreadable-sha) FS_STATE=UNREADABLE; git -C "$SH" update-ref refs/remotes/origin/main "$FS_MERGE" ;;
            merged) FS_STATE=MERGED; git -C "$SH" update-ref refs/remotes/origin/main "$FS_MERGE" ;;
            rebased) # the PR held the bump and a second commit
                FS_STATE=MERGED; FS_MERGE=$(sh_bump_commit)
                FS_MERGE=$(git -C "$SH" commit-tree -p "$FS_MERGE" -m "second commit" "$FS_MERGE^{tree}")
                git -C "$SH" update-ref refs/remotes/origin/main "$FS_MERGE" ;;
            later-version) # another release is already on the default branch
                FS_STATE=MERGED
                git -C "$SH" update-ref refs/remotes/origin/main "$(git -C "$SH" commit-tree -p "$FS_MERGE" -m "1.0.2" "$SH_HEAD^{tree}")" ;;
            lands-in-gate)
                git -C "$SH" update-ref refs/remotes/origin/main "$SH_HEAD"
                git -C "$SH" update-ref refs/remotes/origin/release/v1.0.1 "$(git -C "$SH" commit-tree -p "$SH_HEAD" -m bump "$SH_HEAD^{tree}")" ;;
            *) echo "call:unknown-mode"; exit 2 ;;
        esac
        [[ "$head" != resurveyed ]] || head="$FS_MERGE"
        fr_finish_one "$(jq -nc --arg h "$head" '{repo:"demo",version:"1.0.1",last_tag:"v1.0.0",head:$h,classification:"BUMP"}')"
    ) 2>&1 | sed -n -e 's/^call://p' -e 's/^FAIL demo: the default branch has changes.*/unseen/p' -e 's/^FAIL demo: fetch before the merge.*/nofetch/p' \
        -e 's/^FAIL demo: the bump changes more than.*/foreign/p' -e 's/^FAIL demo: cannot compare the bump.*/nobranch/p' \
        -e 's/^FAIL demo: the plan row carries no surveyed head.*/nohead/p' -e 's/^FAIL demo: the surveyed head .* is not part of.*/gone/p' | paste -sd ' ' -
}
SH_NOW=$(git -C "$SH" rev-parse HEAD)
check "finish: an unchanged default branch is merged and tagged (control)" "gate tag" "$(finish_surveyed "$SH_NOW" open)"
check "finish: the gate gets the commit that was checked" "sha:checked gate tag" "$(finish_surveyed "$SH_NOW" open-sha)"
check "finish: a PR whose state cannot be read is confirmed, never merged" "sha:none gate tag" "$(finish_surveyed "$SH_NOW" unreadable-sha)"
check "finish: a bump that is already merged is tagged (control)" "gate tag" "$(finish_surveyed "$SH_NOW" merged)"
check "finish: a merged bump whose PR state cannot be read is tagged" "gate tag" "$(finish_surveyed "$SH_NOW" state-unreadable)"
check "finish: a survey repeated after the merge is tagged" "gate tag" "$(finish_surveyed resurveyed merged)"
check "finish: a rebased PR with a second commit is tagged" "gate tag" "$(finish_surveyed "$SH_NOW" rebased)"
check "finish: a rebased PR with a second commit still finds an unseen change" "gate unseen" "$(finish_surveyed "$SH_HEAD" rebased)"
check "finish: a later version on the default branch does not count as unseen" "gate tag" "$(finish_surveyed "$SH_NOW" later-version)"
check "finish: a change after the bump leaves the PR unmerged and disarmed" "disarm unseen" "$(finish_surveyed "$SH_HEAD" open)"
check "finish: an open PR is checked when the planned version is already there" "disarm unseen" "$(finish_surveyed "$SH_NOW" open-at-version)"
check "finish: a merge commit is compared at its first parent" "gate unseen" "$(finish_surveyed "$SH_NOW" version-before-merge)"
check "finish: a failed fetch stops before the merge" "disarm nofetch" "$(finish_surveyed "$SH_NOW" fetch-fails)"
check "finish: a change that landed before a finished merge pushes no tag" "gate unseen" "$(finish_surveyed "$SH_HEAD" merged)"
check "finish: a change that lands while the gate waits pushes no tag" "gate unseen" "$(finish_surveyed "$SH_HEAD" lands-in-gate)"
check "finish: a foreign file on the release branch leaves the PR unmerged and disarmed" "disarm foreign" "$(finish_surveyed "$SH_NOW" foreign-file)"
check "finish: a foreign file that is pushed while the gate waits pushes no tag" "gate foreign" "$(finish_surveyed "$SH_NOW" foreign-in-gate)"
check "finish: a hook in the manifest that is pushed while the gate waits pushes no tag" "gate foreign" "$(finish_surveyed "$SH_NOW" content-in-gate)"
check "finish: an open PR without its release branch is refused" "disarm nobranch" "$(finish_surveyed "$SH_NOW" no-branch)"
check "finish: a plan row without a surveyed head merges nothing" "disarm nohead" "$(finish_surveyed "" open)"
check "finish: a merged bump without a surveyed head pushes no tag" "gate nohead" "$(finish_surveyed "" merged)"
check "finish: a prepared version without a PR and without a surveyed head pushes no tag" "nohead" "$(finish_surveyed "" no-pr)"
check "finish: a prepared version without a PR is tagged at the surveyed head (control)" "tag" "$(finish_surveyed "$SH_NOW" no-pr)"
check "finish: a version that lands after the survey without a PR is tagged (control)" "tag" "$(finish_surveyed "$SH_NOW" no-pr-bumped)"
check "finish: a surveyed head that a force-push removed pushes no tag" "gone" \
    "$(finish_surveyed "$(SH_MANIFEST='{"name":"demo","version":"1.0.1","hooks":{}}' sh_bump_commit)" no-pr-bumped)"
check "finish: a hook that lands after the survey without a PR pushes no tag" "foreign" "$(finish_surveyed "$SH_NOW" no-pr-content)"

# --- an open PR that takes back what the release ships -----------------------
# 2026-12-24: the PR that removed a new script was open for 27 minutes when the
# release shipped that script. The case below has the same shape.
RM="$WORK/removals"
mk_repo "$RM"
echo old > "$RM/kept.sh"; echo gone > "$RM/gone.sh"
git -C "$RM" add -A && git -C "$RM" commit -qm base && git -C "$RM" tag v1.0.0
mkdir -p "$RM/scripts" "$RM/changelog.d"
echo new > "$RM/scripts/tt-call.sh"; echo note > "$RM/changelog.d/x.added.md"
git -C "$RM" rm -q gone.sh
git -C "$RM" add -A && git -C "$RM" commit -qm feat
git -C "$RM" remote add origin "$RM"
git -C "$RM" update-ref refs/remotes/origin/main HEAD
removals() { # PRS-JSON|unreadable|none [ACCEPT] [LAST_TAG] — "<rc> <output>"
    # shellcheck disable=SC2030,SC2031,SC2034,SC2329  # subshell on purpose; the engine reads both
    (
        FR_ACCEPT_OPEN_REMOVALS="${2:-}"
        case "$1" in
            none) ;;
            unreadable) host_open_prs() { return 1; } ;;
            *) RM_PRS="$1"; host_open_prs() { printf '%s\n' "$RM_PRS"; } ;;
        esac
        rc=0
        out=$(fr_open_removals_ok demo "$RM" "${3-v1.0.0}" HEAD main) || rc=$?
        echo "$rc $out"
    )
}
rm_pr() { # TITLE REMOVED-JSON CHANGED-JSON
    jq -nc --arg t "$1" --argjson r "$2" --argjson c "$3" \
        '[{url: "https://example.invalid/237", title: $t, author: "colleague", removed: $r, changed: $c}]'
}
out=$(removals "$(rm_pr "chore: drop the helper" '["scripts/tt-call.sh"]' '["scripts/tt-call.sh"]')")
check "open removals: a PR deleting a new file stops finish and is named" yes \
    "$(grep -q '^1 FAIL demo: .*example.invalid/237 by @colleague: scripts/tt-call.sh' <<< "$out" && echo yes || echo "$out")"
check "open removals: a revert touching a new file stops finish" 1 \
    "$(removals "$(rm_pr "Revert \"feat\"" '[]' '["scripts/tt-call.sh"]')" | cut -c1)"
check "open removals: a normal change to a new file passes" "0 " \
    "$(removals "$(rm_pr "fix: harden it" '[]' '["scripts/tt-call.sh"]')")"
check "open removals: deleting a file the release does not touch passes" "0 " \
    "$(removals "$(rm_pr "chore: drop kept.sh" '["kept.sh"]' '["kept.sh"]')")"
check "open removals: a file already deleted in the release passes" "0 " \
    "$(removals "$(rm_pr "chore: drop gone.sh" '["gone.sh"]' '["gone.sh"]')")"
check "open removals: a deleted changelog fragment passes" "0 " \
    "$(removals "$(rm_pr "docs: fold it" '["changelog.d/x.added.md"]' '["changelog.d/x.added.md"]')")"
check "open removals: no open PR passes" "0 " "$(removals '[]')"
check "open removals: an unreadable list stops finish" 1 "$(removals unreadable | cut -c1)"
check "open removals: an unknown last tag stops finish" 1 "$(removals '[]' "" v0.0.9 | cut -c1)"
check "open removals: a missing last tag stops finish when the repo has tags" 1 "$(removals '[]' "" "" | cut -c1)"
git -C "$RM" tag -d v1.0.0 > /dev/null
check "open removals: a first release has nothing to compare" "0 " "$(removals unreadable "" "")"
git -C "$RM" tag v1.0.0 HEAD~1
git -C "$RM" remote set-url origin "$WORK/nowhere"
check "open removals: unreadable remote tags stop finish" 1 "$(removals '[]' "" "" | cut -c1)"
git -C "$RM" remote set-url origin "$RM"
# The PR merged after the bump commit: a re-run would still tag the bump.
gone_tree=$(GIT_INDEX_FILE="$WORK/rm-index" bash -c 'git -C "$1" read-tree HEAD && git -C "$1" rm -q --cached scripts/tt-call.sh kept.sh && git -C "$1" write-tree' _ "$RM")
git -C "$RM" update-ref refs/remotes/origin/main "$(git -C "$RM" commit-tree -p HEAD -m gone "$gone_tree")"
check "open removals: a shipped file already deleted on main stops finish" yes \
    "$(out=$(removals '[]'); grep -q '^1 FAIL demo: main has already deleted what this release ships — scripts/tt-call.sh\. ' <<< "$out" && echo yes || echo "$out")"
moved_tree=$(GIT_INDEX_FILE="$WORK/rm-index2" bash -c 'git -C "$1" read-tree HEAD && git -C "$1" update-index --add --cacheinfo "100644,$(git -C "$1" rev-parse HEAD:scripts/tt-call.sh),scripts/renamed.sh" --force-remove scripts/tt-call.sh && git -C "$1" write-tree' _ "$RM")
git -C "$RM" update-ref refs/remotes/origin/main "$(git -C "$RM" commit-tree -p HEAD -m moved "$moved_tree")"
check "open removals: a shipped file renamed on main passes" "0 " "$(removals '[]')"
git -C "$RM" update-ref refs/remotes/origin/main HEAD
check "open removals: a driver without the callback skips the check" "0 " "$(removals none)"
check "open removals: FR_ACCEPT_OPEN_REMOVALS releases the named repo" 0 \
    "$(removals "$(rm_pr x '["scripts/tt-call.sh"]' '[]')" "other demo" | cut -c1)"
check "open removals: FR_ACCEPT_OPEN_REMOVALS does not match part of a name" 1 \
    "$(removals "$(rm_pr x '["scripts/tt-call.sh"]' '[]')" "demo-skill" | cut -c1)"

# finish_one calls the check before the merge gate and before the tag.
finish_calls() { # FAIL-ON-CALL — the calls until finish_one returned
    # shellcheck disable=SC2030,SC2031,SC2329  # subshell on purpose; stubs are called by fr_finish_one
    (
        n=0
        fr_resolve_gitdir() { echo "$RM"; }; fr_check_origin() { :; }
        fr_remote_tag_commit() { :; }; fr_opened_lookup() { echo 7; }
        fr_fetch_branches() { :; }; fr_parity_from_ref() { :; }
        fr_release_verified() { :; }; fr_cleanup_release_branch() { :; }
        host_merge_commit() { git -C "$RM" rev-parse HEAD; }
        host_display() { echo "test/$1"; }; host_origin_suffix() { :; }
        host_merge_gate() { echo call:gate; }
        host_disarm_automerge() { echo call:disarm; }
        host_find_release_pr() { :; }
        fr_tag_on_tip() { echo call:tag; }
        # The plan row here has no surveyed head; the cases above test these.
        fr_open_bump_ok() { :; }; fr_surveyed_head_ok() { :; }; fr_bump_only_ok() { :; }
        # A file counts the calls: the first one runs in a subshell.
        fr_open_removals_ok() {
            echo x >> "$RM_CALLS"; n=$(wc -l < "$RM_CALLS")
            echo "call:check" >&2
            [[ "$n" -ne "$FAIL_ON" ]] || { echo "FAIL demo: reason $n"; return 1; }
        }
        FAIL_ON="$1" RM_CALLS="$WORK/rm-calls"; : > "$RM_CALLS"
        git -C "$RM" update-ref refs/remotes/origin/main HEAD
        fr_finish_one '{"repo":"demo","version":"1.1.0","last_tag":"v1.0.0","classification":"BUMP"}'
    ) 2>&1 | sed -n -e 's/^call://p' -e 's/^FAIL demo: \(reason .\)$/\1/p' | paste -sd ' ' -
}
check "finish: checks open removals before the merge and before the tag" \
    "check gate check tag" "$(finish_calls 0)"
check "finish: a hit before the merge leaves the bump PR unmerged and disarmed, reason last" "check disarm reason 1" "$(finish_calls 1)"
check "finish: a hit after the merge pushes no tag" "check gate check reason 2" "$(finish_calls 2)"

if command -v gh > /dev/null 2>&1; then
    OP_BIN="$WORK/op-bin"; mkdir -p "$OP_BIN"
    cat > "$OP_BIN/gh" << 'STUB'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in repos/*) path="$a" ;; esac; done
case "$path" in
    repos/*/pulls\?*)
        [ "${OP_FAIL:-}" != shape ] || { echo '[[{"number":1}]]'; exit 0; }
        echo '[[
        {"number":1,"html_url":"u1","title":"revert: x","user":{"login":"col","type":"User"},"head":{"ref":"revert/x"}},
        {"number":2,"html_url":"u2","title":"chore(deps): y","user":{"login":"renovate[bot]","type":"Bot"},"head":{"ref":"renovate/y"}},
        {"number":3,"html_url":"u3","title":"chore(release): v2","user":{"login":"col","type":"User"},"head":{"ref":"release/v2"}}],
        [{"number":4,"html_url":"u4","title":"feat: z","user":{"login":"col","type":"User"},"head":{"ref":"feat/z"}}]]' ;;
    repos/*/pulls/1/files*) echo '[[{"filename":"a","status":"removed"}],[{"filename":"b","status":"modified"}]]' ;;
    repos/*/pulls/4/files*)
        [ "${OP_FAIL:-}" != files ] || { echo '{"message":"Server Error","status":"502"}'; exit 1; }
        echo '[[]]' ;;
    *) echo "stub gh: unexpected $*" >&2; exit 2 ;;
esac
STUB
    chmod +x "$OP_BIN/gh"
    open_prs() { PATH="$OP_BIN:$PATH" bash -c 'source "$1" && host_open_prs demo main' _ "$SCRIPTS/fleet-release-github.sh" 2> /dev/null; }
    check "github driver: open PRs of all pages, without bot and release PRs" \
        'u1:a:a,b u4::' "$(open_prs | jq -r 'map("\(.url):\(.removed | join(",")):\(.changed | join(","))") | join(" ")')"
    check "github driver: one unreadable file list fails the read" 1 \
        "$(OP_FAIL=files open_prs > /dev/null; echo $?)"
    check "github driver: a list of unknown shape fails the read, it is not empty" 1 \
        "$(OP_FAIL=shape open_prs > /dev/null; echo $?)"
fi

# --- opened.jsonl: the author-gate record ------------------------------------
fr_record_opened repo-x 42 https://example.invalid/pr/42 release/v1.0.0
check "opened.jsonl lookup finds the sweep's own PR" 42 "$(fr_opened_lookup repo-x)"
check "opened.jsonl lookup is empty for unopened repos" "" "$(fr_opened_lookup repo-y)"
check "opened.jsonl lookup is host-scoped (cross-host workdir reuse)" "" \
    "$(FR_HOST=otherhost fr_opened_lookup repo-x)"

# --- repo-list resolution ----------------------------------------------------
printf '# comment\n\nrepo-one\nrepo-two\n' > "$WORK/repos.txt"
check "repos: inline wins" "a b" "$(fr_repos_from "a b" "$WORK/repos.txt" /dev/null | tr '\n' ' ' | sed 's/ $//')"
check "repos: file skips comments and blanks" "repo-one repo-two" \
    "$(fr_repos_from "" "$WORK/repos.txt" /dev/null | tr '\n' ' ' | sed 's/ $//')"

# --- survey merge-mode: a partial re-survey must not truncate the rest ------
# (the manifest's own BLOCKED/SURVEY-INCOMPLETE advice is "re-run survey
# --repos X" — losing every other row on that command defeats the repair)
# shellcheck disable=SC2329  # invoked indirectly by the sourced fr_survey
host_survey_repo() { jq -nc --arg r "$1" --arg g "${SURVEY_GEN:-1}" \
    '{host: "test", repo: $r, resolved: ("o/" + $r), gen: $g}'; }
# shellcheck disable=SC2329  # invoked indirectly by the sourced fr_survey
host_display() { echo "test/$1"; }
# shellcheck disable=SC2034  # read by the sourced engine's epilogue
FR_DRIVER="test-driver"
( fr_survey alpha beta gamma > /dev/null 2>&1 )
check "survey writes one row per repo" 3 "$(wc -l < "$FR_WORKDIR/survey.jsonl" | tr -d ' ')"
( SURVEY_GEN=2 fr_survey beta > /dev/null 2>&1 )
check "partial re-survey keeps the other rows" 3 "$(wc -l < "$FR_WORKDIR/survey.jsonl" | tr -d ' ')"
check "partial re-survey replaced the requested row" 2 \
    "$(jq -r 'select(.repo == "beta") | .gen' "$FR_WORKDIR/survey.jsonl")"
check "partial re-survey left the others at gen 1" "1 1" \
    "$(jq -r 'select(.repo != "beta") | .gen' "$FR_WORKDIR/survey.jsonl" | tr '\n' ' ' | sed 's/ $//')"
# The shipped count comes from the engine, not the driver: a driver row that
# carries only `files` must reach survey.jsonl with `shipped` filled in.
# shellcheck disable=SC2329  # invoked indirectly by the sourced fr_survey
host_survey_repo() { local repo="$1"; jq -nc --arg r "$repo" \
    '{host: "test", repo: $r, resolved: ("o/" + $r), files: ["README.md", "skills/x/SKILL.md", "skills/x/references/a.md"]}'; return 0; }
( FR_WORKDIR="$WORK/wd-shipped"; mkdir -p "$FR_WORKDIR"; fr_survey delta > /dev/null 2>&1 )
check "survey: rows reach survey.jsonl with the engine's shipped count" 2 \
    "$(jq -r "$jq_shipped" "$WORK/wd-shipped/survey.jsonl")"

# --- commit retry: a reformatting hook aborts the first commit (#263) --------
# pre-commit's pretty-format-json --autofix (and black, ruff format, …) rewrites
# a staged file and then FAILS the run. Without the retry the bump dies as
# "FAIL <repo>: commit" and leaves a half-written worktree the resume refuses.
# The retry must re-walk the porcelain, not re-add the first pass's paths, or a
# hook that writes outside the version surfaces would ride in on the second try.
SIGNKEY="$WORK/signing-key"
ssh-keygen -q -t ed25519 -N '' -C fleet-test -f "$SIGNKEY" < /dev/null
mk_commit_repo() { # DIR HOOK-SCRIPT
    local d="$1" hook="$2"
    git init -q -b main "$d"
    mkdir -p "$d/.claude-plugin"
    printf '{"name":"demo","version":"1.0.0"}\n' > "$d/plugin.json"
    printf '{"name":"demo","version":"1.0.0"}\n' > "$d/.claude-plugin/plugin.json"
    ( cd "$d" && git add -A && git commit -q -m base )
    git -C "$d" config gpg.format ssh
    git -C "$d" config user.signingkey "$SIGNKEY.pub"
    printf '%s\n' "$hook" > "$d/.git/hooks/pre-commit"
    chmod +x "$d/.git/hooks/pre-commit"
    # the bump itself: both version surfaces move
    printf '{"name":"demo","version":"1.1.0"}\n' > "$d/plugin.json"
    printf '{"name":"demo","version":"1.1.0"}\n' > "$d/.claude-plugin/plugin.json"
}
# Fires once, rewrites a staged ALLOWLISTED file, fails — then passes, exactly
# as an --autofix hook behaves on the re-run.
REFORMAT_HOOK='#!/bin/sh
[ -f .git/HOOK_FIRED ] && exit 0
: > .git/HOOK_FIRED
printf %s "{\n  \"name\": \"demo\",\n  \"version\": \"1.1.0\"\n}\n" > .claude-plugin/plugin.json
exit 1'
mk_commit_repo "$WORK/commit-reformat" "$REFORMAT_HOOK"
out=$(fr_commit_allowlisted demo "$WORK/commit-reformat" 1.1.0 2>&1)
check "commit: first attempt fails on the reformatting hook (the defect)" yes \
    "$(grep -q 'COMMIT EXIT (1): [^0]' <<< "$out" && echo yes || echo no)"
check "commit: retry re-stages the hook's output and commits" yes \
    "$(grep -q 'COMMIT EXIT (2): 0' <<< "$out" && echo yes || echo no)"
check "commit: the bump landed as one commit" "chore(release): v1.1.0" \
    "$(git -C "$WORK/commit-reformat" log -1 --format=%s)"
check "commit: nothing left in the worktree afterwards" "" \
    "$(git -C "$WORK/commit-reformat" status --porcelain)"
# The retry must NOT widen the allowlist: a hook that writes an unrelated file
# still fails, on the second pass as on the first.
FOREIGN_HOOK='#!/bin/sh
[ -f .git/HOOK_FIRED ] && exit 0
: > .git/HOOK_FIRED
echo junk > NOTES.md
exit 1'
mk_commit_repo "$WORK/commit-foreign" "$FOREIGN_HOOK"
out=$(fr_commit_allowlisted demo "$WORK/commit-foreign" 1.1.0 2>&1; echo "rc=$?")
check "commit: a hook writing outside the version surfaces still FAILs" yes \
    "$(grep -q 'unexpected change outside the version surfaces: NOTES.md' <<< "$out" && echo yes || echo no)"
check "commit: that failure is reported to the caller" yes \
    "$(grep -q 'rc=1' <<< "$out" && echo yes || echo no)"
# A deterministic rejection is not a reformat — it must not become a retry loop.
REJECT_HOOK='#!/bin/sh
exit 1'
mk_commit_repo "$WORK/commit-reject" "$REJECT_HOOK"
out=$(fr_commit_allowlisted demo "$WORK/commit-reject" 1.1.0 2>&1; echo "rc=$?")
check "commit: a hook that always rejects fails after exactly two attempts" yes \
    "$([ "$(grep -c 'COMMIT EXIT' <<< "$out")" = 2 ] && echo yes || echo no)"
check "commit: the permanent rejection is reported to the caller" yes \
    "$(grep -q 'FAIL demo: commit' <<< "$out" && grep -q 'rc=1' <<< "$out" && echo yes || echo no)"

# The retry after a reformatting hook meets the roll's fragment deletions
# already staged ("D "): re-adding such a path fails with "pathspec did not
# match", and the retry died before its commit (2026-12-06, two GitLab repos).
mk_commit_repo "$WORK/commit-fragments" "$REFORMAT_HOOK"
mkdir -p "$WORK/commit-fragments/changelog.d"
printf -- '- an entry\n' > "$WORK/commit-fragments/changelog.d/x.changed.md"
( cd "$WORK/commit-fragments" && git add changelog.d \
    && git commit -q --no-verify -m fragment -- changelog.d )
rm "$WORK/commit-fragments/changelog.d/x.changed.md"
out=$(fr_commit_allowlisted demo "$WORK/commit-fragments" 1.1.0 2>&1; echo "rc=$?")
check "commit: retry with staged fragment deletions commits" yes \
    "$(grep -q 'COMMIT EXIT (2): 0' <<< "$out" && grep -q 'rc=0' <<< "$out" && echo yes || echo no)"
check "commit: the fragment deletion is in the bump commit" "D	changelog.d/x.changed.md" \
    "$(git -C "$WORK/commit-fragments" show --name-status --format= HEAD | grep changelog.d)"

# --- the roll deletes changelog.d/ fragments; the bump commit carries that ---
mk_frag_repo() { # DIR FILE — a bump repo whose base commit holds FILE, now deleted
    mk_commit_repo "$1" '#!/bin/sh
exit 0'
    mkdir -p "$(dirname "$1/$2")"
    printf -- '- x\n' > "$1/$2"
    git -C "$1" add -- "$2"
    git -C "$1" -c commit.gpgsign=false commit -q --no-verify -m "add $2"
    rm "$1/$2"
}
mk_frag_repo "$WORK/commit-fragment" changelog.d/fix-x.fixed.md
out=$(fr_commit_allowlisted demo "$WORK/commit-fragment" 1.1.0 2>&1; echo "rc=$?")
check "commit: a deleted changelog.d fragment is staged with the bump" "rc=0" "$(tail -1 <<< "$out")"
check "commit: the bump commit records the fragment deletion" "D	changelog.d/fix-x.fixed.md" \
    "$(git -C "$WORK/commit-fragment" show --name-status --format= HEAD | grep changelog.d)"
check "commit: nothing left in the worktree after the fragment bump" "" \
    "$(git -C "$WORK/commit-fragment" status --porcelain)"
mk_frag_repo "$WORK/commit-deleted-foreign" NOTES.md
out=$(fr_commit_allowlisted demo "$WORK/commit-deleted-foreign" 1.1.0 2>&1; echo "rc=$?")
check "commit: a deleted file outside the allowlist still FAILs (control)" yes \
    "$(grep -q 'unexpected change outside the version surfaces: NOTES.md' <<< "$out" && grep -q 'rc=1' <<< "$out" && echo yes || echo no)"

# --- fr_changelog_state: fragments on the default branch are content ---------
CL_EMPTY=$'# C\n\n## [Unreleased]\n\n## [1.0.0] - 2026-01-01\n\n- old'
check "changelog state: empty Unreleased, no fragments (control)" empty "$(fr_changelog_state "$CL_EMPTY")"
check "changelog state: empty Unreleased, count 0 (control)" empty "$(fr_changelog_state "$CL_EMPTY" 0)"
check "changelog state: empty Unreleased with fragments is has-content" has-content "$(fr_changelog_state "$CL_EMPTY" 2)"
check "changelog state: no CHANGELOG.md stays absent (the bump would not roll)" absent "$(fr_changelog_state "" 2)"
CL_TWO=$'# C\n\n## [Unreleased]\n\n- a\n\n## [Unreleased]\n\n- b\n'
check "changelog state: an invalid CHANGELOG stays unknown despite fragments" unknown "$(fr_changelog_state "$CL_TWO" 2)"
# The copy is classified in a private directory: a changelog.d/ that happens to
# sit in TMPDIR must not be read as the repo's fragments.
mkdir -p "$WORK/cltmp/changelog.d"
printf -- '- stray\n' > "$WORK/cltmp/changelog.d/stray.added.md"
check "changelog state: a changelog.d/ in TMPDIR is not the repo's" empty \
    "$(TMPDIR="$WORK/cltmp" fr_changelog_state "$CL_EMPTY")"

# --- FR_COMMIT_TRAILERS: disclosure the operator defines, not the driver -----
# A bump commit must be able to carry provenance trailers (Assisted-by,
# Agent-Session, Agent-Host …). The driver stays agent-neutral: it appends
# whatever `Key: value` lines the operator supplies and knows none of them.
# Unset must remain byte-identical to the old behaviour, or every repo that
# does not opt in changes shape.
mk_commit_repo "$WORK/commit-trailers" '#!/bin/sh
exit 0'
FR_COMMIT_TRAILERS='Assisted-by: some-agent:some-model
Agent-Session: https://example.invalid/session_1

Agent-Host: abcdef' \
    fr_commit_allowlisted demo "$WORK/commit-trailers" 1.1.0 > /dev/null 2>&1
body=$(git -C "$WORK/commit-trailers" log -1 --format=%B)
check "trailers: Assisted-by lands in the commit" yes \
    "$(grep -qx 'Assisted-by: some-agent:some-model' <<< "$body" && echo yes || echo no)"
check "trailers: Agent-Session lands in the commit" yes \
    "$(grep -qx 'Agent-Session: https://example.invalid/session_1' <<< "$body" && echo yes || echo no)"
check "trailers: Agent-Host lands in the commit" yes \
    "$(grep -qx 'Agent-Host: abcdef' <<< "$body" && echo yes || echo no)"
check "trailers: a blank line in the variable adds no empty trailer" 3 \
    "$(grep -cE '^(Assisted-by|Agent-Session|Agent-Host):' <<< "$body")"
check "trailers: --signoff still applies alongside them" yes \
    "$(grep -q '^Signed-off-by:' <<< "$body" && echo yes || echo no)"
check "trailers: the subject is untouched" "chore(release): v1.1.0" \
    "$(git -C "$WORK/commit-trailers" log -1 --format=%s)"
# Both attempts must carry them: a reformatting hook aborts the first commit,
# and the retry is a SECOND `git commit` — the one place trailers could silently
# be dropped for exactly the repos whose hooks rewrite the manifest.
mk_commit_repo "$WORK/commit-trailers-retry" "$REFORMAT_HOOK"
FR_COMMIT_TRAILERS='Assisted-by: some-agent:some-model' \
    fr_commit_allowlisted demo "$WORK/commit-trailers-retry" 1.1.0 > /dev/null 2>&1
check "trailers: survive the reformatting-hook retry" yes \
    "$(grep -qx 'Assisted-by: some-agent:some-model' \
        < <(git -C "$WORK/commit-trailers-retry" log -1 --format=%B) && echo yes || echo no)"
# Unset: the opt-out stays exactly as before.
mk_commit_repo "$WORK/commit-no-trailers" '#!/bin/sh
exit 0'
( unset FR_COMMIT_TRAILERS
  fr_commit_allowlisted demo "$WORK/commit-no-trailers" 1.1.0 > /dev/null 2>&1 )
check "trailers: unset adds none" 0 \
    "$(git -C "$WORK/commit-no-trailers" log -1 --format=%B \
        | grep -cE '^(Assisted-by|Agent-Session|Agent-Host):')"

# --- a requested trailer that does not land fails the repo -------------------
# The 2026-09-11 defect: a driver copy predating FR_COMMIT_TRAILERS ignores the
# variable, commits cleanly, and reports OK. Four bump commits reached `main`
# without their disclosure trailers before anyone opened one. A stale engine
# cannot warn about itself, but every other producer of the same symptom — a
# message-rewriting hook, a git too old for --trailer — is caught here.
mk_commit_repo "$WORK/commit-trailer-stripped" '#!/bin/sh
exit 0'
# A prepare-commit-msg hook that throws the trailers away, standing in for any
# cause that leaves the commit without what the operator asked for.
# shellcheck disable=SC2016  # $1 is the hook's own argument — it must NOT expand here
printf '%s\n' '#!/bin/sh
grep -v "^Assisted-by:" "$1" > "$1.tmp" && mv "$1.tmp" "$1"' \
    > "$WORK/commit-trailer-stripped/.git/hooks/prepare-commit-msg"
chmod +x "$WORK/commit-trailer-stripped/.git/hooks/prepare-commit-msg"
out=$(FR_COMMIT_TRAILERS='Assisted-by: some-agent:some-model' \
    fr_commit_allowlisted demo "$WORK/commit-trailer-stripped" 1.1.0 2>&1; echo "rc=$?")
check "trailers: a stripped trailer FAILs the repo" yes \
    "$(grep -q 'requested trailer did not land' <<< "$out" && echo yes || echo no)"
check "trailers: that failure reaches the caller" yes \
    "$(grep -q 'rc=1' <<< "$out" && echo yes || echo no)"
check "trailers: the failure names the key" yes \
    "$(grep -q 'Assisted-by:' <<< "$out" && echo yes || echo no)"
# Unset: the assertion must stay silent, or every repo that does not opt in fails.
mk_commit_repo "$WORK/commit-assert-optout" '#!/bin/sh
exit 0'
out=$( unset FR_COMMIT_TRAILERS
       fr_commit_allowlisted demo "$WORK/commit-assert-optout" 1.1.0 2>&1; echo "rc=$?" )
check "trailers: the assertion is silent when none were requested" yes \
    "$(grep -q 'rc=0' <<< "$out" && echo yes || echo no)"

# A hook that MOVES a requested line out of the trailer block and into the body
# leaves it findable by a plain grep, while `git log --grep` and every other
# trailer consumer stop seeing it as a trailer — which is the point of writing
# one. Parsed with `git interpret-trailers --parse`, so this still FAILs.
mk_commit_repo "$WORK/commit-trailer-moved" '#!/bin/sh
exit 0'
# shellcheck disable=SC2016  # $1 is the hook's own argument — it must NOT expand here
printf '%s\n' '#!/bin/sh
sed -i "s|^Assisted-by: \(.*\)$||" "$1"
sed -i "2i Assisted-by: some-agent:some-model" "$1"' \
    > "$WORK/commit-trailer-moved/.git/hooks/prepare-commit-msg"
chmod +x "$WORK/commit-trailer-moved/.git/hooks/prepare-commit-msg"
out=$(FR_COMMIT_TRAILERS='Assisted-by: some-agent:some-model' \
    fr_commit_allowlisted demo "$WORK/commit-trailer-moved" 1.1.0 2>&1; echo "rc=$?")
check "trailers: a line moved into the BODY does not count as landed" yes \
    "$(grep -q 'requested trailer did not land' <<< "$out" && echo yes || echo no)"
# A substring match would accept a longer line that merely contains the request.
mk_commit_repo "$WORK/commit-trailer-substring" '#!/bin/sh
exit 0'
FR_COMMIT_TRAILERS='Assisted-by: some-agent:some-model-extended' \
    fr_commit_allowlisted demo "$WORK/commit-trailer-substring" 1.1.0 > /dev/null 2>&1
out=$(FR_COMMIT_TRAILERS='Assisted-by: some-agent:some-model' \
    fr_assert_trailers_landed demo "$WORK/commit-trailer-substring" 2>&1; echo "rc=$?")
check "trailers: a longer line is not accepted for a shorter request" yes \
    "$(grep -q 'rc=1' <<< "$out" && echo yes || echo no)"

# --- driver surfaces ----------------------------------------------------------
echo
echo "fleet-release-github.sh (offline surface)"
check "github driver: --help exits 0" 0 \
    "$(bash "$SCRIPTS/fleet-release-github.sh" --help > /dev/null 2>&1; echo $?)"
check "github driver: unknown subcommand refused" no \
    "$(bash "$SCRIPTS/fleet-release-github.sh" frobnicate --workdir "$WORK/x" > /dev/null 2>&1 && echo yes || echo no)"
check "github driver: missing --workdir refused" no \
    "$(bash "$SCRIPTS/fleet-release-github.sh" survey > /dev/null 2>&1 && echo yes || echo no)"

# manifest is a pure offline transform — golden-test it through the driver
if command -v gh > /dev/null 2>&1; then
    MWD="$WORK/manifest-wd"
    mkdir -p "$MWD"
    {
        row '.repo = "bump-me" | .resolved = "o/bump-me" | .head = "abc123"'
        row '.repo = "prepared" | .resolved = "o/prepared" | .claude_plugin = "1.10.0" | .root_plugin = "1.10.0"'
        row '.repo = "ci-only" | .resolved = "o/ci-only" | .nonci = 0'
        row '.repo = "foreign" | .resolved = "o/foreign" | .open_release_prs = [{"id":"7","url":"https://example.invalid/7","author":"colleague","branch":"release/v9.9.9","title":"chore(release): v9.9.9"}]'
        row '.repo = "own-pr" | .resolved = "o/own-pr" | .open_release_prs = [{"id":"8","url":"https://example.invalid/8","author":"sweep-bot","branch":"release/v2.5.0","title":"chore(release): v2.5.0"}]'
        row '.repo = "blipped" | .resolved = "o/blipped" | .ahead = -1 | .nonci = -1'
        row '.repo = "ruled" | .resolved = "o/ruled" | .ci_tag_rules = "12: rules | if CI_COMMIT_TAG;30:release_job:"'
        row '.repo = "cl-empty" | .resolved = "o/cl-empty" | .changelog_unreleased = "empty"'
        row '.repo = "zero-quiet" | .resolved = "o/zero-quiet" | .claude_plugin = "0.3.4" | .root_plugin = "0.3.4" | .last_tag = "v0.3.4" | .last_release = "v0.3.4" | .ahead = 0 | .nonci = 0'
        row '.repo = "zero-busy" | .resolved = "o/zero-busy" | .claude_plugin = "0.9.3" | .root_plugin = "0.9.3" | .last_tag = "v0.9.3" | .last_release = "v0.9.3"'
        row '.repo = "docs-only" | .resolved = "o/docs-only" | .files = ["README.md","docs/a.md","tests/t.sh"] | .nonci = 3 | .shipped = 0 | .renames_counted = true'
        row '.repo = "scripted" | .resolved = "o/scripted" | .files = ["skills/a/scripts/b|c.sh","hooks/hooks.json","tests/scripts/t.sh","skills/a/SKILL.md"] | .nonci = 4 | .shipped = 3 | .renames_counted = true'
        row '.repo = "worded" | .resolved = "o/worded" | .files = ["skills/a/SKILL.md","tests/scripts/t.sh"] | .nonci = 2 | .shipped = 1 | .renames_counted = true'
        row '.repo = "pj-private" | .resolved = "o/pj-private" | .files = ["package.json"] | .inert = ["package.json"] | .nonci = 1 | .shipped = 0 | .renames_counted = true'
        row '.repo = "zero-docs" | .resolved = "o/zero-docs" | .claude_plugin = "0.4.0" | .root_plugin = "0.4.0" | .last_tag = "v0.4.0" | .last_release = "v0.4.0" | .files = ["README.md"] | .nonci = 1 | .shipped = 0 | .renames_counted = true'
    } > "$MWD/survey.jsonl"
    mkdir -p "$WORK/mbase/bump-me" "$WORK/mbase/prepared"
    git init -q --bare "$WORK/mbase/bump-me/.bare"
    git -C "$WORK/mbase/bump-me/.bare" remote add origin https://github.com/lufox-digital/bump-me.git
    git init -q --bare "$WORK/mbase/prepared/.bare"
    git -C "$WORK/mbase/prepared/.bare" remote add origin https://github.com/someone-else/prepared.git
    out=$(FR_BASE_DIR="$WORK/mbase" FR_SELF_LOGIN=sweep-bot bash "$SCRIPTS/fleet-release-github.sh" manifest --workdir "$MWD" 2>&1)
    check "manifest: a BUMP row without a local checkout says so before approval" yes \
        "$(grep -q '| cl-empty | BUMP |.*no local checkout at' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: a BUMP row with a checkout carries no such note (control)" no \
        "$(grep -qE '\| bump-me \| BUMP \|.*(no local checkout|another origin)' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: a checkout with another origin is named before approval" yes \
        "$(grep -q '| prepared | TAG-ONLY |.*has another origin' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: an OWN-PR-OPEN row without a checkout is named too" yes \
        "$(grep -q '| own-pr | OWN-PR-OPEN |.*no local checkout' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: runs offline on a fixture survey" yes \
        "$([ -f "$MWD/manifest.md" ] && echo yes || echo no)"
    check "manifest: BUMP row classified" yes \
        "$(grep -q '| bump-me | BUMP |' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: prepared repo is TAG-ONLY (numeric compare)" yes \
        "$(grep -q '| prepared | TAG-ONLY |' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: CI-only delta skipped" yes \
        "$(grep -q '| ci-only | SKIP-CI-ONLY |' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: not-shipped delta skipped, naming the files" yes \
        "$(grep -q '| docs-only | SKIP-NOT-SHIPPED |.*only files no release ships: README.md, docs/a.md, tests/t.sh' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: a private-only package.json row names the key, not a file that does not ship" "yes no" \
        "$(grep -q '| pj-private | SKIP-NOT-SHIPPED |.*changes only the private key: package.json' "$MWD/manifest.md" && echo yes || echo no) $(grep -q '| pj-private |.*no release ships' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: a not-shipped delta gets no skeleton row" "" \
        "$(jq -r 'select(.repo == "docs-only") | .repo' "$MWD/plan.skeleton.jsonl")"
    check "manifest: a 0.x not-shipped repo is a stabilization candidate, like CI-only" STABILIZE \
        "$(jq -r 'select(.repo == "zero-docs") | .classification' "$MWD/plan.stabilize.jsonl")"
    check "manifest: a 0.x not-shipped row carries the stabilization note" yes \
        "$(grep -q '| zero-docs | SKIP-NOT-SHIPPED |.*0.x: stabilization candidate' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: foreign PR blocked with author named" yes \
        "$(grep -q '| foreign | BLOCKED-FOREIGN-PR |.*@colleague' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: empty Unreleased flagged in column and note" yes \
        "$(grep -q '| cl-empty | BUMP |.*| EMPTY |.*write the release entries before the bump' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: rows without the changelog field render a dash" yes \
        "$(grep -qE '\| bump-me \| BUMP \|.*\| — \| success \|' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: skeleton prefills TAG-ONLY version" 1.10.0 \
        "$(jq -r 'select(.repo == "prepared") | .version' "$MWD/plan.skeleton.jsonl")"
    # Assert the row EXISTS before asserting its emptiness — an absent row also
    # prints "" and would make this a vacuous check.
    check "manifest: skeleton has a row for the BUMP repo" bump-me \
        "$(jq -r 'select(.repo == "bump-me") | .repo' "$MWD/plan.skeleton.jsonl")"
    check "manifest: skeleton leaves BUMP version to the operator" "" \
        "$(jq -r 'select(.repo == "bump-me") | .version' "$MWD/plan.skeleton.jsonl")"
    check "manifest: skeleton carries the surveyed head for the finish gate" abc123 \
        "$(jq -r 'select(.repo == "bump-me") | .head' "$MWD/plan.skeleton.jsonl")"
    check "manifest: foreign-PR repo has NO skeleton row (never planned over a colleague)" "" \
        "$(jq -r 'select(.repo == "foreign") | .repo' "$MWD/plan.skeleton.jsonl")"
    check "manifest: own crashed PR gets a skeleton row with its branch version" 2.5.0 \
        "$(jq -r 'select(.repo == "own-pr") | .version' "$MWD/plan.skeleton.jsonl")"
    check "manifest: failed compare renders SURVEY-INCOMPLETE with a re-run note" yes \
        "$(grep -q '| blipped | SURVEY-INCOMPLETE |.*re-run survey' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: host tag rules are rendered for the operator" yes \
        "$(grep -q 'tag rules: 12:' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: changed scripts and hooks ask for the version step, without the tests" yes \
        "$(grep -q '| scripted | BUMP |.*scripts or hooks changed: skills/a/scripts/b¦c.sh, hooks/hooks.json — did an exit code' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: a delta without them asks nothing" "yes no" \
        "$(grep -q '| worded | BUMP |' "$MWD/manifest.md" && echo yes || echo no) $(grep -q '| worded |.*scripts or hooks changed' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: pipe chars in rules are escaped so the table survives" yes \
        "$(grep -q 'rules ¦ if CI_COMMIT_TAG' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: a quiet 0.x repo is offered for stabilization" "STABILIZE 1.0.0 0.3.4" \
        "$(jq -r 'select(.repo == "zero-quiet") | "\(.classification) \(.version) \(.last)"' "$MWD/plan.stabilize.jsonl")"
    check "manifest: a 0.x repo with a delta is offered too" STABILIZE \
        "$(jq -r 'select(.repo == "zero-busy") | .classification' "$MWD/plan.stabilize.jsonl")"
    check "manifest: a 1.x repo is not a stabilization candidate" "" \
        "$(jq -r 'select(.repo == "bump-me") | .repo' "$MWD/plan.stabilize.jsonl")"
    check "manifest: stabilization stays opt-in (quiet 0.x repo not in the skeleton)" "" \
        "$(jq -r 'select(.repo == "zero-quiet") | .repo' "$MWD/plan.skeleton.jsonl")"
    check "manifest: 0.x rows carry the stabilization note" yes \
        "$(grep -q '| zero-quiet | UP-TO-DATE |.*0.x: stabilization candidate' "$MWD/manifest.md" && echo yes || echo no)"
    check "manifest: stops for approval (bump command only in 'next' steps)" yes \
        "$(grep -q 'review the manifest' <<< "$out" && echo yes || echo no)"
else
    echo "  skip manifest golden tests (gh not installed)"
fi

# --- a failed tag query is not an untagged repo ------------------------------
# A 403 or rate-limit on the tags endpoint leaves last_tag empty, which reads
# exactly like "never tagged" and would offer an initial tag over an existing
# history. The row carries the failure instead.
check "classify: tags_failed outranks FIRST-RELEASE" SURVEY-INCOMPLETE \
    "$(fr_classify "$(row '.tags_failed = true | .last_release = "" | .last_tag = ""')")"
check "classify: tags_failed outranks a normal BUMP row" SURVEY-INCOMPLETE \
    "$(fr_classify "$(row '.tags_failed = true')")"
# Blocks still outrank it: an archived repo is archived whether or not the tag
# query answered.
check "classify: BLOCKED-ARCHIVED still outranks tags_failed" BLOCKED-ARCHIVED \
    "$(fr_classify "$(row '.tags_failed = true | .archived = true')")"
# A row from a driver that does not emit the key at all must behave as before.
check "classify: absent tags_failed is not a failure" BUMP \
    "$(fr_classify "$(row 'del(.tags_failed)')")"
check "classify: tags_failed = false is not a failure" BUMP \
    "$(fr_classify "$(row '.tags_failed = false')")"

# --- poisoned-capture invariant ---------------------------------------------
# `gh` prints HTTP error bodies to STDOUT, so `$(gh api …)` captures the error
# as data: the caller sees non-empty output and parses {"message":"Not Found"}
# as if it were the resource. gh_json exists to make that impossible, and the
# only legitimate `$(gh api` in the driver is the one inside it. This is a
# source invariant rather than a behavioural test because the survey and
# release-verify paths are network-bound and out of this suite's offline scope.
# shellcheck disable=SC2016  # the patterns are literal source text, not expansions
stray_api=$(grep -n '\$(gh api' "$SCRIPTS/fleet-release-github.sh" \
    | grep -Ev '^[0-9]+: *#' \
    | grep -Fv 'out=$(gh api "$@"' || true)
check "no bare \$(gh api ...) capture outside gh_json" "" "$stray_api"

# --- merge gate: what ends the wait, and what does not (#393) ----------------
# host_merge_gate runs against a stub `gh` on PATH that serves one fixture per
# GraphQL poll (the last fixture repeats) and prints an error body to STDOUT
# with exit 1 for a FAIL fixture — what real gh does on a rate limit. The gate
# reads with --paginate --slurp, so a poll's output is an array of pages: a
# fixture that is already an array is served as the pages, any other one as a
# single page. The
# 2026-10-21 sweep failed every repo on one unreadable poll and on red checks
# no branch rule required, including a PR that had already merged.
echo
echo "fleet-release-github.sh (merge gate, stub gh)"
GATE_BIN="$WORK/gate-bin"
mkdir -p "$GATE_BIN"
cat > "$GATE_BIN/gh" << 'STUB'
#!/usr/bin/env bash
d="$GH_STUB_DIR"
case "$1 $2" in
    "api graphql")
        n=$(( $(cat "$d/count" 2> /dev/null || echo 0) + 1 ))
        echo "$n" > "$d/count"
        f="$d/r$n.json"
        [ -f "$f" ] || f=$(ls "$d"/r*.json | sort -V | tail -1)
        if [ "$(cat "$f")" = FAIL ]; then
            echo '{"message":"API rate limit exceeded","documentation_url":"https://docs.github.com/rest"}'
            exit 1
        fi
        # GraphQL's own error shape, wrapped by --paginate --slurp
        if [ "$(cat "$f")" = GQLFAIL ]; then
            echo '[{"errors":[{"type":"RATE_LIMITED","message":"API rate limit already exceeded for user ID 1."}]}]'
            exit 1
        fi
        case "$(head -c1 "$f")" in
            "[") cat "$f" ;;
            *) printf '[%s]\n' "$(cat "$f")" ;;
        esac
        ;;
    "pr merge") echo "merge $*" >> "$d/merges" ;;
    *) echo "stub gh: unexpected $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$GATE_BIN/gh"

gate_pr() { # STATE MERGESTATE MERGEABLE AUTOMERGE(true|false) CONTEXTS-JSON
    jq -nc --arg s "$1" --arg m "$2" --arg g "$3" --argjson a "$4" --argjson c "$5" \
        '{data: {repository: {pullRequest: {state: $s, mergeStateStatus: $m, mergeable: $g, headRefOid: "c0ffee",
          autoMergeRequest: (if $a then {enabledAt: "2026-10-21T00:00:00Z"} else null end),
          commits: {nodes: [{commit: {statusCheckRollup: {contexts:
            {pageInfo: {hasNextPage: false, endCursor: null}, nodes: $c}}}}]}}}}}'
}
gate_check() { # NAME REQUIRED(true|false) CONCLUSION
    jq -nc --arg n "$1" --argjson r "$2" --arg c "$3" \
        '{__typename: "CheckRun", name: $n, status: "COMPLETED", conclusion: $c, isRequired: $r}'
}
RED_OPT=$(gate_check "drift / Template drift" false FAILURE)
RED_REQ=$(gate_check "tests / Skill Tests" true FAILURE)
GREEN_REQ=$(gate_check "tests / Skill Tests" true SUCCESS)

run_gate() { # CASE TIMEOUT FIXTURE... — sets gate_out, gate_rc, gate_polls
    local dir="$WORK/gate-$1" timeout_s="$2" i=0
    shift 2
    mkdir -p "$dir"
    for fx in "$@"; do
        i=$((i + 1))
        printf '%s\n' "$fx" > "$dir/r$i.json"
    done
    # Output goes to a file, not through $( ): a killed gate must end the case
    # even if a grandchild still holds a pipe open, and -k SIGKILLs a gate
    # that outlives its TERM. A regression that loops shows as rc 124.
    # shellcheck disable=SC2016  # $1 expands in the child bash, not here
    PATH="$GATE_BIN:$PATH" GH_STUB_DIR="$dir" FR_POLL_SECONDS=0 \
        FR_MERGE_TIMEOUT="$timeout_s" timeout -k 5 20 bash -c \
        'source "$1" && host_merge_gate some-skill 245 "$2"' _ "$SCRIPTS/fleet-release-github.sh" "${GATE_SHA:-}" \
        > "$dir/out" 2>&1 < /dev/null
    gate_rc=$?
    gate_out=$(< "$dir/out")
    gate_polls=$(cat "$dir/count" 2> /dev/null || echo 0)
}

run_gate unread-then-merged 60 FAIL FAIL "$(gate_pr MERGED UNKNOWN UNKNOWN true "[$GREEN_REQ]")"
check "merge gate: unreadable polls, then MERGED -> merged (rc 0)" 0 "$gate_rc"
check "merge gate: unreadable polls are retried, not fatal" 3 "$gate_polls"

run_gate gql-unread-then-merged 60 GQLFAIL "$(gate_pr MERGED UNKNOWN UNKNOWN true "[$GREEN_REQ]")"
check "merge gate: a GraphQL error array names its cause, not a network fault" yes \
    "$(grep -q '^gh api failed: API rate limit already exceeded for user ID 1\.$' <<< "$gate_out" && echo yes || echo no)"

run_gate unread-timeout 2 FAIL
check "merge gate: unreadable until the deadline -> rc 1" 1 "$gate_rc"
check "merge gate: unreadable until the deadline ends in TIMEOUT, naming the unread polls" yes \
    "$(grep -q 'TIMEOUT waiting for PR #245 to merge (unreadable for' <<< "$gate_out" && echo yes || echo no)"
check "merge gate: more than one unreadable poll before the timeout" yes \
    "$([ "$gate_polls" -ge 2 ] && echo yes || echo no)"

run_gate red-optional 60 \
    "$(gate_pr OPEN UNSTABLE MERGEABLE true "[$RED_OPT, $GREEN_REQ]")" \
    "$(gate_pr MERGED UNKNOWN UNKNOWN true "[$RED_OPT, $GREEN_REQ]")"
check "merge gate: red non-required check, otherwise mergeable -> merged (rc 0)" 0 "$gate_rc"
check "merge gate: poll line says armed, not the auto-merge object" yes \
    "$(grep -q 'automerge=armed$' <<< "$gate_out" && echo yes || echo no)"
check "merge gate: red non-required check is reported as a note" yes \
    "$(grep -q 'note: red checks on PR #245 that the branch rules do not require: \["drift / Template drift"\]' <<< "$gate_out" && echo yes || echo no)"

# Without auto-merge, UNSTABLE (mergeable; only an optional check is red) with
# nothing still running is merged plainly — on CLEAN alone the gate would sit
# out its timeout on exactly the PRs the first fix lets through.
run_gate red-optional-plain 60 \
    "$(gate_pr OPEN UNSTABLE MERGEABLE false "[$RED_OPT, $GREEN_REQ]")" \
    "$(gate_pr MERGED UNKNOWN UNKNOWN false "[$RED_OPT, $GREEN_REQ]")"
check "merge gate: UNSTABLE without auto-merge is merged plainly" "0 1" \
    "$gate_rc $(wc -l < "$WORK/gate-red-optional-plain/merges" 2> /dev/null | tr -d ' ' || echo 0)"

# The engine checked one commit. The merge names it, and another head stops the gate.
GATE_SHA=c0ffee run_gate checked-head 60 \
    "$(gate_pr OPEN CLEAN MERGEABLE false "[$GREEN_REQ]")" "$(gate_pr MERGED UNKNOWN UNKNOWN false "[$GREEN_REQ]")"
check "merge gate: the merge is bound to the checked commit" "0 yes" \
    "$gate_rc $(grep -q -- '--match-head-commit c0ffee' "$WORK/gate-checked-head/merges" && echo yes || echo no)"
GATE_SHA=0ld run_gate moved-head 60 "$(gate_pr OPEN CLEAN MERGEABLE true "[$GREEN_REQ]")"
check "merge gate: another head is not merged, and auto-merge is taken back" "1 1 yes yes" \
    "$gate_rc $gate_polls $(grep -q '^PR #245 has the head c0ffee, but the check read 0ld' <<< "$gate_out" && echo yes || echo no) $(grep -q -- '--disable-auto' "$WORK/gate-moved-head/merges" && ! grep -q -- '--merge' "$WORK/gate-moved-head/merges" && echo yes || echo no)"
GATE_SHA=0ld run_gate moved-head-merged 60 "$(gate_pr MERGED UNKNOWN UNKNOWN false "[$GREEN_REQ]")"
check "merge gate: a PR that is merged already returns to the check after the merge" 0 "$gate_rc"

run_gate red-required 60 "$(gate_pr OPEN BLOCKED MERGEABLE true "[$RED_OPT, $RED_REQ]")"
check "merge gate: red REQUIRED check -> rc 1" 1 "$gate_rc"
check "merge gate: red REQUIRED check fails on the first poll, naming the check" "1 yes" \
    "$gate_polls $(grep -q 'red required checks on PR #245: \["tests / Skill Tests"\]' <<< "$gate_out" && echo yes || echo no)"

# The contexts connection is paginated: a red required check on page two is
# as fatal as one on page one, never a BLOCKED wait until the timeout.
run_gate required-page-two 60 \
    "[$(gate_pr OPEN BLOCKED MERGEABLE true "[$GREEN_REQ]"), $(gate_pr OPEN BLOCKED MERGEABLE true "[$RED_REQ]")]"
check "merge gate: red REQUIRED check on the second page of contexts -> rc 1 on the first poll" "1 1" \
    "$gate_rc $gate_polls"

run_gate merged-first 60 "$(gate_pr MERGED DIRTY CONFLICTING false "[$RED_REQ]")"
check "merge gate: MERGED on the first read wins over red checks and conflicts" "0 1" \
    "$gate_rc $gate_polls"

run_gate conflict 60 "$(gate_pr OPEN DIRTY CONFLICTING true "[$GREEN_REQ]")"
check "merge gate: a conflicting PR fails at once with its own message" "1 yes" \
    "$gate_rc $(grep -q 'has a merge conflict' <<< "$gate_out" && echo yes || echo no)"

# --- release verify: an unreadable read is not a missing Release -------------
# 2026-10-23: the REST quota stayed at 0 past FR_RELEASE_TIMEOUT while
# agent-rules-skill v3.16.5 was complete with 6 assets, and finish halted the
# sweep on "no verified Release". The stub serves one fixture per release
# read: FAIL is a 403 rate limit (error body on STDOUT, exit 1, as real gh),
# NOTFOUND is the 404 of a Release the workflow has not published yet (stderr
# text measured with gh 2.102), anything else is the Release JSON.
echo
echo "fleet-release-github.sh (release verify, stub gh)"
REL_BIN="$WORK/rel-bin"
mkdir -p "$REL_BIN"
cat > "$REL_BIN/gh" << 'STUB'
#!/usr/bin/env bash
d="$GH_STUB_DIR"
case "$1 $2" in
    "api repos/"*"/releases/tags/"*)
        n=$(( $(cat "$d/count" 2> /dev/null || echo 0) + 1 ))
        echo "$n" > "$d/count"
        f="$d/r$n.json"
        [ -f "$f" ] || f=$(ls "$d"/r*.json | sort -V | tail -1)
        case "$(cat "$f")" in
            FAIL)
                echo '{"message":"API rate limit exceeded","documentation_url":"https://docs.github.com/rest"}'
                echo 'gh: API rate limit exceeded (HTTP 403)' >&2
                exit 1
                ;;
            NOTFOUND)
                echo '{"message":"Not Found","status":"404"}'
                echo 'gh: Not Found (HTTP 404)' >&2
                exit 1
                ;;
            NOTFOUND_BARE)
                # an older error body: no "status" field, only the message
                echo '{"message":"Not Found","documentation_url":"https://docs.github.com/rest"}'
                echo 'gh: Not Found (HTTP 404)' >&2
                exit 1
                ;;
            *) cat "$f" ;;
        esac
        ;;
    "api repos/"*"/actions/runs"*)
        # One fixture per run-list read (w<n>.json, the last one repeats); no
        # fixture at all is a tag with no workflow run.
        n=$(( $(cat "$d/wcount" 2> /dev/null || echo 0) + 1 ))
        echo "$n" > "$d/wcount"
        f="$d/w$n.json"
        [ -f "$f" ] || f=$(ls "$d"/w*.json 2> /dev/null | sort -V | tail -1)
        if [ -z "$f" ]; then
            echo '{"total_count":0,"workflow_runs":[]}'
        elif [ "$(cat "$f")" = FAIL ]; then
            echo '{"message":"API rate limit exceeded","documentation_url":"https://docs.github.com/rest"}'
            echo 'gh: API rate limit exceeded (HTTP 403)' >&2
            exit 1
        else
            cat "$f"
        fi
        ;;
    "api rate_limit") echo '{"resources":{"core":{"remaining":0,"reset":1792000000}}}' ;;
    "run list") echo "stub run list" ;;
    *) echo "stub gh: unexpected $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$REL_BIN/gh"
REL_OK='{"html_url":"https://example.invalid/releases/v3.16.5","assets":[{"name":"a.zip"},{"name":"SHA256SUMS.txt"}]}'

run_verify() { # CASE TIMEOUT FIXTURE... — sets ver_out, ver_rc, ver_polls
    local dir="$WORK/verify-$1" timeout_s="$2" i=0
    shift 2
    mkdir -p "$dir"
    for fx in "$@"; do
        i=$((i + 1))
        printf '%s\n' "$fx" > "$dir/r$i.json"
    done
    # shellcheck disable=SC2016  # $1 expands in the child bash, not here
    PATH="$REL_BIN:$PATH" GH_STUB_DIR="$dir" FR_POLL_SECONDS=0 \
        FR_RELEASE_TIMEOUT="$timeout_s" timeout -k 5 20 bash -c \
        'source "$1" && host_release_verify some-skill v3.16.5' _ "$SCRIPTS/fleet-release-github.sh" \
        > "$dir/out" 2>&1 < /dev/null
    ver_rc=$?
    ver_out=$(< "$dir/out")
    ver_polls=$(cat "$dir/count" 2> /dev/null || echo 0)
    return 0
}

run_verify unread-then-ok 60 FAIL FAIL "$REL_OK"
check "release verify: unreadable reads, then the Release -> verified (rc 0)" 0 "$ver_rc"
check "release verify: unreadable reads are retried, not fatal" 3 "$ver_polls"
check "release verify: the verified Release is linked" yes \
    "$(grep -q '^RELEASE: https://example.invalid/releases/v3.16.5' <<< "$ver_out" && echo yes || echo no)"

run_verify unread-timeout 2 FAIL
check "release verify: unreadable until the deadline -> rc 3, not rc 1" 3 "$ver_rc"
check "release verify: the deadline message names the unreadable polls" yes \
    "$(grep -q '^UNVERIFIED: the Release for v3.16.5 could not be read at the deadline — the last [0-9]* poll(s) were unreadable' <<< "$ver_out" && echo yes || echo no)"
check "release verify: …and reports the quota from rate_limit" yes \
    "$(grep -q '^REST core quota: remaining=0 reset=' <<< "$ver_out" && echo yes || echo no)"
check "release verify: …and never claims the Release is missing" no \
    "$(grep -q 'no Release with assets' <<< "$ver_out" && echo yes || echo no)"
check "release verify: an unreadable read names its cause in the log" yes \
    "$(grep -q '^gh api failed: API rate limit exceeded$' <<< "$ver_out" && echo yes || echo no)"

# 404s and then the reads go dark: the 404s say "not published then", not
# "missing at the deadline" — a quota draining mid-window is the usual case.
run_verify notfound-then-unread 2 NOTFOUND NOTFOUND FAIL
check "release verify: 404s, then unreadable at the deadline -> rc 3" 3 "$ver_rc"
check "release verify: …names the earlier 404s in the UNVERIFIED line" yes \
    "$(grep -q '^UNVERIFIED: .*; 2 earlier poll(s) answered 404' <<< "$ver_out" && echo yes || echo no)"
check "release verify: …and still prints the workflow runs" yes \
    "$(grep -q '^stub run list' <<< "$ver_out" && echo yes || echo no)"

# The control: a 404 is a read that ANSWERED. An implementation that counts
# every failed call as unreadable passes both cases above and fails this one.
run_verify notfound-timeout 2 NOTFOUND
check "release verify: 404 until the deadline -> rc 1 (missing)" 1 "$ver_rc"
check "release verify: 404 until the deadline keeps the 'no Release with assets' message" yes \
    "$(grep -q '^no Release with assets for v3.16.5' <<< "$ver_out" && ! grep -q 'UNVERIFIED' <<< "$ver_out" && echo yes || echo no)"
check "release verify: an answered 404 stays quiet" no \
    "$(grep -q 'gh api failed' <<< "$ver_out" && echo yes || echo no)"
run_verify notfound-then-ok 60 NOTFOUND "$REL_OK"
check "release verify: 404 while queued, then the Release -> verified" 0 "$ver_rc"
# An answered read ends an unreadable streak: one failed read early, then 404s
# until the deadline, is a missing Release, not an unverified one.
run_verify fail-then-notfound 2 FAIL NOTFOUND
check "release verify: unreadable once, then 404s until the deadline -> rc 1 (missing)" 1 "$ver_rc"
check "release verify: …with the 'no Release with assets' message, not UNVERIFIED" yes \
    "$(grep -q '^no Release with assets for v3.16.5' <<< "$ver_out" && ! grep -q 'UNVERIFIED' <<< "$ver_out" && echo yes || echo no)"
# gh_json's 404 test must not depend on the "status" field newer API bodies
# carry: an error body with only "message":"Not Found" is still an answered 404.
gh_json_rc() { # FIXTURE — gh_json's exit status for one release read
    local fixture="$1" dir="$WORK/ghjson-$1"
    mkdir -p "$dir"
    printf '%s\n' "$fixture" > "$dir/r1.json"
    # shellcheck disable=SC2016  # $1 expands in the child bash, not here
    PATH="$REL_BIN:$PATH" GH_STUB_DIR="$dir" timeout -k 5 20 bash -c \
        'source "$1"; rc=0; gh_json repos/netresearch/some-skill/releases/tags/v1.0.0 > /dev/null 2>&1 || rc=$?; echo "$rc"' \
        _ "$SCRIPTS/fleet-release-github.sh" < /dev/null
    return 0
}
check "gh_json: a 404 body without a status field still exits 4" 4 "$(gh_json_rc NOTFOUND_BARE)"
check "gh_json: a 404 body with a status field exits 4" 4 "$(gh_json_rc NOTFOUND)"
check "gh_json: a rate limit exits 1" 1 "$(gh_json_rc FAIL)"

# Back-off: with a fake clock and a sleep that records its argument, an
# always-unreadable read must wait 1x, 2x, 3x, then 4x the interval, stay at
# 4x, and never sleep past the deadline.
backoff_naps() { # INTERVAL TIMEOUT — the sleeps of one always-unreadable verify
    local interval="$1" limit="$2" dir="$WORK/verify-backoff-$1-$2"
    mkdir -p "$dir"
    printf 'FAIL\n' > "$dir/r1.json"
    # shellcheck disable=SC2016  # expands in the child bash, not here
    PATH="$REL_BIN:$PATH" GH_STUB_DIR="$dir" FR_POLL_SECONDS="$interval" \
        FR_RELEASE_TIMEOUT="$limit" timeout -k 5 20 bash -c '
            source "$1"
            NAPS="$2/naps"
            FAKE_NOW=1000
            date() { echo "$FAKE_NOW"; }
            sleep() { echo "$1" >> "$NAPS"; FAKE_NOW=$((FAKE_NOW + $1)); }
            host_release_verify some-skill v3.16.5' _ "$SCRIPTS/fleet-release-github.sh" "$dir" \
        > /dev/null 2>&1 < /dev/null
    paste -sd ' ' "$dir/naps"
    return 0
}
check "release verify: back-off grows 1x-4x, caps at 4x, and stops at the deadline" \
    "10 20 30 40 40 40 20" "$(backoff_naps 10 200)"

# --- release verify: a queued Release run is not a missing Release ----------
# 2026-11-12: data-tools-skill v1.9.10's Release run sat `queued` for 12
# minutes behind a runner backlog; finish halted the sweep on "no verified
# Release" at the 600 s deadline, and the run then succeeded. Fake clock, 10 s
# polls, FR_RELEASE_TIMEOUT 20 and FR_RELEASE_QUEUE_TIMEOUT 60: Release reads
# happen at t=0,10,20,…, and the run list is read from t=20 on.
wrun() { # STATUS [CONCLUSION] — a run-list body with the tag's one run
    local status="$1" conclusion="${2:-}"
    jq -nc --arg s "$status" --arg c "$conclusion" \
        '{total_count:1,workflow_runs:[{id:43292791616,name:"Release",head_branch:"v3.16.5",
          status:$s,conclusion:(if $c == "" then null else $c end)}]}'
}
run_queue() { # CASE — fixtures from REL_FX and RUN_FX; sets q_out q_rc q_polls q_runs q_pending
    local case_name="$1" dir i
    dir="$WORK/queue-$case_name"
    mkdir -p "$dir"
    for i in "${!REL_FX[@]}"; do printf '%s\n' "${REL_FX[$i]}" > "$dir/r$((i + 1)).json"; done
    for i in "${!RUN_FX[@]}"; do printf '%s\n' "${RUN_FX[$i]}" > "$dir/w$((i + 1)).json"; done
    # shellcheck disable=SC2016  # expands in the child bash, not here
    PATH="$REL_BIN:$PATH" GH_STUB_DIR="$dir" FR_POLL_SECONDS=10 \
        FR_RELEASE_TIMEOUT=20 FR_RELEASE_QUEUE_TIMEOUT=60 timeout -k 5 20 bash -c '
            source "$1"
            FAKE_NOW=1000
            date() { echo "$FAKE_NOW"; }
            sleep() { FAKE_NOW=$((FAKE_NOW + $1)); }
            rc=0
            host_release_verify some-skill v3.16.5 || rc=$?
            echo "rc=$rc pending=[${FR_RELEASE_PENDING-}]"' _ "$SCRIPTS/fleet-release-github.sh" \
        > "$dir/out" 2>&1 < /dev/null
    q_out=$(< "$dir/out")
    q_rc=$(sed -n 's/^rc=\([0-9]*\) .*/\1/p' <<< "$q_out")
    q_pending=$(sed -n 's/^rc=[0-9]* pending=\[\(.*\)\]$/\1/p' <<< "$q_out")
    q_polls=$(cat "$dir/count" 2> /dev/null || echo 0)
    q_runs=$(cat "$dir/wcount" 2> /dev/null || echo 0)
    return 0
}
has() { # PATTERN — yes/no: does the last run_queue output match it
    local pattern="$1"
    grep -q -- "$pattern" <<< "$q_out" && echo yes || echo no
}

# (a) queued at the deadline, then the Release appears: verified.
REL_FX=(NOTFOUND NOTFOUND NOTFOUND "$REL_OK") RUN_FX=("$(wrun queued)")
run_queue queued-then-ok
check "release verify: run queued at the deadline, then the Release -> verified (rc 0)" 0 "$q_rc"
check "release verify: …the wait was extended past the deadline (4 reads)" 4 "$q_polls"
check "release verify: …and the log says why it kept waiting" yes \
    "$(has '^workflow run 43292791616 for v3.16.5 is queued at the 20s deadline — waiting up to FR_RELEASE_QUEUE_TIMEOUT=60s')"

# (b) still not completed at the cap: rc 5 naming the run, not "missing".
REL_FX=(NOTFOUND) RUN_FX=("$(wrun queued)" "$(wrun queued)" "$(wrun in_progress)")
run_queue still-queued
check "release verify: run still not completed at the cap -> rc 5 (pending)" 5 "$q_rc"
check "release verify: …FR_RELEASE_PENDING names the run, its status and the wait" \
    "run 43292791616 still in_progress after 60s" "$q_pending"
check "release verify: …the log says PENDING, never 'no Release with assets'" "yes no" \
    "$(has '^PENDING: no Release with assets for v3.16.5 — workflow run 43292791616 still in_progress after 60s') $(has '^no Release with assets')"
check "release verify: …and waited until the cap (reads at t=0..60)" 7 "$q_polls"

# (c) the run completed with failure: the existing missing-Release path, at the
# deadline. The run list was read, and the Release once more after it.
REL_FX=(NOTFOUND) RUN_FX=("$(wrun completed failure)")
run_queue completed-failure
check "release verify: run completed with failure -> rc 1 (missing)" 1 "$q_rc"
check "release verify: …with 'no Release with assets', no extension" "yes no" \
    "$(has '^no Release with assets for v3.16.5') $(has 'waiting up to')"
check "release verify: …the run list decided it: one run read, one more Release read" "1 4" \
    "$q_runs $q_polls"
# A failure during the extension ends the wait then, not at the cap.
REL_FX=(NOTFOUND) RUN_FX=("$(wrun queued)" "$(wrun queued)" "$(wrun completed failure)")
run_queue queued-then-failure
check "release verify: run fails during the extension -> rc 1 before the cap (6 reads, not 7+)" "1 6" \
    "$q_rc $q_polls"
# The run completed between the Release read and the run read: the extra read
# finds the Release it published.
REL_FX=(NOTFOUND NOTFOUND NOTFOUND "$REL_OK") RUN_FX=("$(wrun completed success)")
run_queue completed-race
check "release verify: run completed right after a 404 -> the extra read verifies it (rc 0)" 0 "$q_rc"
# No run for the tag at all: nothing to wait for.
REL_FX=(NOTFOUND) RUN_FX=()
run_queue no-run
check "release verify: no run for the tag -> rc 1 at the deadline after one run read and one more Release read" "1 no 1 4" \
    "$q_rc $(has 'waiting up to') $q_runs $q_polls"

# (d) the run list cannot be read at the deadline: unknown, rc 3 — never
# treated as queued, and never as missing.
REL_FX=(NOTFOUND) RUN_FX=(FAIL)
run_queue runs-unreadable
check "release verify: run list unreadable at the deadline -> rc 3 (unverified)" 3 "$q_rc"
check "release verify: …says the runs could not be read, does not wait, does not say missing" "yes no no" \
    "$(has '^UNVERIFIED: no Release with assets for v3.16.5 at the deadline, and the workflow runs for v3.16.5 could not be read') $(has 'waiting up to') $(has '^no Release with assets')"
# Unreadable during the extension is not a state either: wait to the cap.
REL_FX=(NOTFOUND) RUN_FX=("$(wrun queued)" FAIL)
run_queue runs-unreadable-extended
check "release verify: run list unreadable after the extension began -> waits to the cap, rc 3" "3 7" \
    "$q_rc $q_polls"

# The engine side: the outcome has to reach the FAIL line, because the summary
# and the per-repo tail show nothing else.
verify_line() { # RC — the FAIL line fr_release_verified prints for that outcome
    # shellcheck disable=SC2329,SC2034  # invoked indirectly by fr_release_verified, which reads FR_RELEASE_PENDING
    host_release_verify() { FR_RELEASE_PENDING="${VERIFY_PENDING:-}"; return "$VERIFY_RC"; }
    VERIFY_RC="$1" fr_release_verified demo v1.0.0 "no verified Release for v1.0.0"
    echo "rc=$?"
}
out=$(VERIFY_PENDING="run 42 still queued after 2400s" verify_line 5)
check "finish: a pending Release run says PENDING with the run on the FAIL line" yes \
    "$(grep -q '^FAIL demo: Release for v1.0.0 PENDING — run 42 still queued after 2400s; re-run finish once it completes (post-tag — halting the sweep)$' <<< "$out" && grep -q 'rc=1' <<< "$out" && echo yes || echo no)"
out=$(verify_line 3)
check "finish: an unverifiable Release says UNVERIFIED on the FAIL line" yes \
    "$(grep -q '^FAIL demo: Release for v1.0.0 UNVERIFIED — the last API read before the deadline failed' <<< "$out" && grep -q 'rc=1' <<< "$out" && echo yes || echo no)"
out=$(verify_line 1)
check "finish: a missing Release keeps its own FAIL line" yes \
    "$(grep -q '^FAIL demo: no verified Release for v1.0.0 (post-tag' <<< "$out" && echo yes || echo no)"
out=$(verify_line 0)
check "finish: a verified Release prints no FAIL line" "rc=0" "$out"

# --- survey row: a rename counts with both of its paths ----------------------
# host_survey_repo against a stub `gh` that answers the reads a released repo
# needs and serves a compare fixture. Moving skills/x/references/a.md to
# docs/a.md removes a shipped file; reading only the new name made it a
# docs-only delta.
echo
echo "fleet-release-github.sh (survey row, stub gh)"
SURV_BIN="$WORK/surv-bin"
mkdir -p "$SURV_BIN"
cat > "$SURV_BIN/gh" << 'STUB'
#!/usr/bin/env bash
[ "$1" = pr ] && { echo '[]'; exit 0; }
for a in "$@"; do case "$a" in repos/*) path="$a" ;; esac; done
if [ -n "$GH_STUB_FAIL" ]; then
    case "$path" in *"$GH_STUB_FAIL"*) echo '{"message":"Server Error","status":"502"}'; exit 1 ;; esac
fi
case "$path" in
    */compare/*) cat "$GH_STUB_COMPARE" ;;
    */releases/latest) echo '{"tag_name":"v1.0.0"}' ;;
    */tags\?*) echo '[{"name":"v1.0.0"}]' ;;
    */commits/main) echo '{"sha":"abc123"}' ;;
    */contents/.claude-plugin/plugin.json*) echo '{"name":"demo","version":"1.0.0"}' ;;
    */contents/CHANGELOG.md*)
        [ -n "$GH_STUB_CHANGELOG" ] && { printf '%s\n' "$GH_STUB_CHANGELOG"; exit 0; }
        echo '{"message":"Not Found"}'; exit 1 ;;
    */contents/changelog.d\?*)
        [ -n "$GH_STUB_FRAGMENTS" ] && { printf '%s\n' "$GH_STUB_FRAGMENTS"; exit 0; }
        echo '{"message":"Not Found"}'; exit 1 ;;
    */contents/.github/workflows/release.yml*)
        case "$GH_STUB_RELEASE" in
            fail) echo '{"message":"Server Error","status":"502"}'; exit 1 ;;
            missing) echo '{"message":"Not Found","status":"404"}'; exit 1 ;;
            *) echo '{"name":"release.yml"}' ;;
        esac ;;
    repos/*/*/*) echo '{"message":"Not Found"}'; echo 'gh: Not Found (HTTP 404)' >&2; exit 1 ;;
    repos/*/*) echo '{"full_name":"o/demo","archived":false,"default_branch":"main"}' ;;
esac
STUB
chmod +x "$SURV_BIN/gh"
survey_class() { # COMPARE-JSON — "<class> <nonci> <shipped>" of the surveyed row
    printf '%s\n' "$1" > "$WORK/surv-compare.json"
    # shellcheck disable=SC2016  # $1 expands in the child bash, not here
    PATH="$SURV_BIN:$PATH" GH_STUB_COMPARE="$WORK/surv-compare.json" FR_SELF_LOGIN=sweep-bot \
        timeout -k 5 20 bash -c 'source "$1" && row=$(fr_add_shipped "$(host_survey_repo demo)") \
            && echo "$(fr_classify "$row") $(jq -r "[.nonci, .shipped] | map(tostring) | join(\" \")" <<< "$row")"' \
        _ "$SCRIPTS/fleet-release-github.sh" 2> /dev/null < /dev/null
    return 0
}
check "survey: a docs-only delta surveys as SKIP-NOT-SHIPPED (control)" "SKIP-NOT-SHIPPED 2 0" \
    "$(survey_class '{"ahead_by":2,"commits":[{"commit":{"message":"docs: a"}}],"files":[{"filename":"docs/a.md"},{"filename":"README.md"}]}')"
check "survey: moving a reference into docs/ is a shipped change (BUMP)" "BUMP 3 1" \
    "$(survey_class '{"ahead_by":2,"commits":[{"commit":{"message":"docs: move"}}],"files":[{"filename":"docs/a.md","previous_filename":"skills/x/references/a.md","status":"renamed"},{"filename":"README.md"}]}')"
check "survey: moving a skill file under .github/ is not CI-only (BUMP)" "BUMP 1 1" \
    "$(survey_class '{"ahead_by":1,"commits":[{"commit":{"message":"ci: move"}}],"files":[{"filename":".github/x.md","previous_filename":"skills/x/SKILL.md","status":"renamed"}]}')"
REL_CMP='{"ahead_by":1,"commits":[{"commit":{"message":"fix: x"}}],"files":[{"filename":"skills/x/SKILL.md","status":"modified"}]}'
check "survey: a release workflow the API answered 404 for is NO-RELEASE-JOB" "NO-RELEASE-JOB 1 1" \
    "$(GH_STUB_RELEASE=missing survey_class "$REL_CMP")"
check "survey: a failed read of the release workflow is SURVEY-INCOMPLETE" "SURVEY-INCOMPLETE 1 1" \
    "$(GH_STUB_RELEASE=fail survey_class "$REL_CMP")"
for f in .claude-plugin/plugin.json composer.json CHANGELOG.md; do
    check "survey: a failed read of $f is SURVEY-INCOMPLETE, not an absent file" "SURVEY-INCOMPLETE 1 1" \
        "$(GH_STUB_FAIL="contents/$f" survey_class "$REL_CMP")"
done
# changelog.d/ fragments on the default branch fill an empty [Unreleased].
survey_clstate() { # — "<class> <changelog_unreleased> <failed_reads>" of the surveyed row
    printf '%s\n' "$REL_CMP" > "$WORK/surv-compare.json"
    # shellcheck disable=SC2016  # $1 expands in the child bash, not here
    PATH="$SURV_BIN:$PATH" GH_STUB_COMPARE="$WORK/surv-compare.json" FR_SELF_LOGIN=sweep-bot \
        timeout -k 5 60 bash -c 'source "$1" && row=$(fr_add_shipped "$(host_survey_repo demo)") \
            && echo "$(fr_classify "$row") $(jq -r "[.changelog_unreleased, (.failed_reads | join(\",\"))] | join(\" \")" <<< "$row")"' \
        _ "$SCRIPTS/fleet-release-github.sh" 2> /dev/null < /dev/null
    return 0
}
SURV_CL=$'# C\n\n## [Unreleased]\n\n## [1.0.0] - 2026-01-01\n\n- old'
FRAG_LIST='[{"name":"README.md","type":"file"},{"name":"fix-x.fixed.md","type":"file"},{"name":"sub","type":"dir"}]'
check "survey: empty Unreleased and no changelog.d (404) stays empty (control)" "BUMP empty " \
    "$(GH_STUB_CHANGELOG="$SURV_CL" survey_clstate)"
check "survey: a changelog.d holding only README.md stays empty" "BUMP empty " \
    "$(GH_STUB_CHANGELOG="$SURV_CL" GH_STUB_FRAGMENTS='[{"name":"README.md","type":"file"}]' survey_clstate)"
check "survey: a changelog.d fragment on the default branch is has-content" "BUMP has-content " \
    "$(GH_STUB_CHANGELOG="$SURV_CL" GH_STUB_FRAGMENTS="$FRAG_LIST" survey_clstate)"
check "survey: a failed read of changelog.d is SURVEY-INCOMPLETE, not 0 fragments" "SURVEY-INCOMPLETE empty changelog.d" \
    "$(GH_STUB_CHANGELOG="$SURV_CL" GH_STUB_FAIL="contents/changelog.d" survey_clstate)"
# package.json whose only change is the "private" key ships nothing; seven
# repos surveyed as BUMP on 2026-11-12 and again on 2026-11-18 for it.
pj_cmp() { # PATCH — a compare with package.json modified by PATCH
    local patch="$1"
    jq -nc --arg p "$patch" '{ahead_by:1,commits:[{commit:{message:"chore: x"}}],
        files:[{filename:"package.json",status:"modified",patch:$p}]}'
}
PJ_CTX=$'@@ -1,4 +1,5 @@\n {\n   "name": "@n/demo",\n   "version": "0.0.0-source",\n'
check "survey: package.json adding only \"private\": true is SKIP-NOT-SHIPPED" "SKIP-NOT-SHIPPED 1 0" \
    "$(survey_class "$(pj_cmp "$PJ_CTX"$'+  "private": true,\n   "license": "MIT"')")"
check "survey: \"private\" as last key, comma moved onto the neighbour, is SKIP-NOT-SHIPPED" "SKIP-NOT-SHIPPED 1 0" \
    "$(survey_class "$(pj_cmp $'@@ -1,3 +1,4 @@\n {\n-  "version": "0.0.0-source"\n+  "version": "0.0.0-source",\n+  "private": true\n }')")"
check "survey: package.json with private AND a dependency change is BUMP" "BUMP 1 1" \
    "$(survey_class "$(pj_cmp "$PJ_CTX"$'+  "private": true,\n-  "x": "1.0.0"\n+  "x": "1.0.1"')")"
check "survey: package.json without the private key is BUMP (control)" "BUMP 1 1" \
    "$(survey_class "$(pj_cmp "$PJ_CTX"$'-  "license": "MIT"\n+  "license": "GPL"')")"
check "survey: package.json without a patch is BUMP (unknown releases)" "BUMP 1 1" \
    "$(survey_class '{"ahead_by":1,"commits":[{"commit":{"message":"chore: x"}}],"files":[{"filename":"package.json","status":"modified"}]}')"
check "survey: private-only package.json beside a shipped file is BUMP" "BUMP 2 1" \
    "$(survey_class "$(pj_cmp "$PJ_CTX"$'+  "private": true,' | jq -c '.files += [{filename:"skills/x/SKILL.md",status:"modified"}]')")"
check "survey: a dependency moved between objects beside a private edit is BUMP" "BUMP 1 1" \
    "$(survey_class "$(pj_cmp $'@@ -1,8 +1,9 @@\n {\n   "version": "0.0.0-source",\n+  "private": true,\n   "dependencies": {\n-    "x": "1.0.0",\n     "y": "2.0.0"\n   },\n   "devDependencies": {\n+    "x": "1.0.0",\n     "z": "3.0.0"')")"
check "survey: a nested package.json is not the root one (BUMP)" "BUMP 1 1" \
    "$(survey_class "$(pj_cmp "$PJ_CTX"$'+  "private": true,' | jq -c '.files[0].filename = "skills/x/package.json"')")"

# --- CI on default: one verdict per check, from its newest run ---------------
ci_status() { # CHECK-RUNS-JSON
    local runs_json="$1"
    # shellcheck disable=SC2016  # $1 expands in the child bash, not here
    timeout -k 5 20 bash -c 'source "$1" && gh_ci_status' _ "$SCRIPTS/fleet-release-github.sh" <<< "$runs_json" 2> /dev/null
}
cr() { # NAME CONCLUSION STARTED — one completed check run
    local name="$1" conclusion="$2" started="$3"
    jq -nc --arg n "$name" --arg c "$conclusion" --arg s "$started" '{name:$n,status:"completed",conclusion:$c,started_at:$s}'
}
runs() { jq -sc '{total_count: length, check_runs: .}'; }
check "ci: a failed run replaced by a newer green run of the same check is success" success \
    "$(ci_status "$( { cr wcag failure 2026-11-01T10:00:00Z; cr wcag success 2026-11-01T11:00:00Z; } | runs)")"
check "ci: a green run replaced by a newer failed run fails" "failed: wcag" \
    "$(ci_status "$( { cr wcag success 2026-11-01T10:00:00Z; cr wcag failure 2026-11-01T11:00:00Z; } | runs)")"
check "ci: a failure of another check still fails (control)" "failed: lint" \
    "$(ci_status "$( { cr wcag success 2026-11-01T10:00:00Z; cr lint failure 2026-11-01T09:00:00Z; } | runs)")"
check "ci: a skipped run does not replace an older failure" "failed: wcag" \
    "$(ci_status "$( { cr wcag failure 2026-11-01T10:00:00Z; cr wcag skipped 2026-11-01T11:00:00Z; } | runs)")"
check "ci: a check that only skipped is success (control)" success \
    "$(ci_status "$( { cr wcag skipped 2026-11-01T11:00:00Z; } | runs)")"
check "ci: a newer pending run reports pending" "pending(1)" \
    "$(ci_status "$( { cr wcag failure 2026-11-01T10:00:00Z; jq -nc '{name:"wcag",status:"in_progress",conclusion:null,started_at:"2026-11-01T11:00:00Z"}'; } | runs)")"
check "ci: a queued run without a start time counts as newest" "pending(1)" \
    "$(ci_status "$( { cr wcag success 2026-11-01T10:00:00Z; jq -nc '{name:"wcag",status:"queued",conclusion:null,started_at:null}'; } | runs)")"
check "ci: no runs is none" none "$(ci_status '{"total_count":0,"check_runs":[]}')"

# --- fleet discovery: the repos themselves, not a hand-kept list -------------
# A kept list drifted from the org four times (2026-08 to 2026-11); the survey
# now reads the org. host_discover_repos runs against a stub `gh` that serves
# an org listing and answers contents reads from a fixture directory.
echo
echo "fleet-release-github.sh (fleet discovery, stub gh)"
DISC_BIN="$WORK/disc-bin"
mkdir -p "$DISC_BIN"
cat > "$DISC_BIN/gh" << 'STUB'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in orgs/*|repos/*) path="$a" ;; esac; done
case "$path" in
    orgs/*/repos*) cat "$GH_STUB_DIR/listing.json" ;;
    repos/*/contents/*)
        repo=${path#repos/*/}; repo=${repo%%/contents/*}
        file=${path#*/contents/}
        if [ -e "$GH_STUB_DIR/fail-$repo" ]; then
            echo '{"message":"Server Error","status":"502"}'; exit 1
        elif [ -d "$GH_STUB_DIR/$repo/$file" ]; then
            echo '[{"name":"x","type":"file"}]'
        elif [ -e "$GH_STUB_DIR/$repo/$file" ]; then
            echo '{"name":"plugin.json","type":"file"}'
        else
            echo '{"message":"Not Found","status":"404"}'; exit 1
        fi ;;
    *) echo "stub gh: unexpected $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$DISC_BIN/gh"
DISC="$WORK/disc"
for r in skill-a cp-skill forked old coding-ai-mirror coding-ai-nohome coding-ai-lufox excluded; do
    mkdir -p "$DISC/$r/.claude-plugin"
    : > "$DISC/$r/.claude-plugin/plugin.json"
done
: > "$DISC/skill-a/plugin.json"
mkdir -p "$DISC/root-only" "$DISC/dir-skill/.claude-plugin/plugin.json"
: > "$DISC/root-only/plugin.json"
jq -n '[
    {name: "skill-a", fork: false, archived: false, default_branch: "main"},
    {name: "cp-skill", fork: false, archived: false, default_branch: "main"},
    {name: "root-only", fork: false, archived: false, default_branch: "main"},
    {name: "dir-skill", fork: false, archived: false, default_branch: "main"},
    {name: "plain-repo", fork: false, archived: false, default_branch: "main"},
    {name: "forked", fork: true, archived: false, default_branch: "main"},
    {name: "old", fork: false, archived: true, default_branch: "main"},
    {name: "coding-ai-mirror", fork: false, archived: false, default_branch: "main",
     homepage: "https://git.netresearch.de/coding-ai/mirror"},
    {name: "coding-ai-nohome", fork: false, archived: false, default_branch: "main",
     homepage: null, description: "Private distribution mirror of git.netresearch.de/coding-ai/nohome"},
    {name: "coding-ai-lufox", fork: false, archived: false, default_branch: "main",
     homepage: "https://git.lufox.de/coding-ai/lufox-gitlab-skill",
     description: "Read-only distribution mirror of https://git.lufox.de/coding-ai/lufox-gitlab-skill; managed from GitLab."},
    {name: "excluded", fork: false, archived: false, default_branch: "main"}]' > "$DISC/listing.json"
printf '# reasons\nexcluded  # versioned by commit\n' > "$WORK/exclude.txt"
discover() { # [EXCLUDEFILE [FAILREPO]] — "rc=<n> <repos joined by space>"; stderr to $WORK/disc.err
    local exclude="${1:-$WORK/exclude.txt}" failrepo="${2:-}" out rc=0
    rm -f "$DISC"/fail-*
    [[ -z "$failrepo" ]] || : > "$DISC/fail-$failrepo"
    # FR_MIRROR_RE is pinned: an operator's own export must not change the fixture.
    # shellcheck disable=SC2016  # $1 and $2 expand in the child bash, not here
    out=$(PATH="$DISC_BIN:$PATH" GH_STUB_DIR="$DISC" FR_MIRROR_RE='git\.(netresearch|lufox)\.de/' \
        timeout -k 5 20 bash -c 'source "$1" && host_discover_repos "$2"' \
        _ "$SCRIPTS/fleet-release-github.sh" "$exclude" 2> "$WORK/disc.err" < /dev/null) || rc=$?
    echo "rc=$rc $(paste -sd ' ' - <<< "$out")"
}
check "discovery: .claude-plugin/plugin.json, minus forks, archived, mirrors, directories and exclusions" \
    "rc=0 cp-skill skill-a" "$(discover)"
# The default itself, with no FR_MIRROR_RE in the environment: the coding-ai
# mirrors name git.lufox.de, the GitLab host's name since 2026-12-04, and a
# default without it lists them as repos without a release job.
# shellcheck disable=SC2016  # $1 and $2 expand in the child bash, not here
check "discovery: the default FR_MIRROR_RE leaves out git.lufox.de and git.netresearch.de mirrors" \
    "cp-skill skill-a" \
    "$(env -u FR_MIRROR_RE PATH="$DISC_BIN:$PATH" GH_STUB_DIR="$DISC" \
        timeout -k 5 20 bash -c 'source "$1" && host_discover_repos "$2"' \
        _ "$SCRIPTS/fleet-release-github.sh" "$WORK/exclude.txt" 2> /dev/null < /dev/null | paste -sd ' ' -)"
check "discovery: a root-only plugin.json is named on stderr, not surveyed" yes \
    "$(grep -q 'root-only has plugin.json but no .claude-plugin/plugin.json' "$WORK/disc.err" && echo yes || echo no)"
check "discovery: a failed read fails discovery and prints no repo" "rc=1 " \
    "$(discover "$WORK/exclude.txt" cp-skill)"
check "discovery: an excluded repo is never read, so its failure does not stop discovery" \
    "rc=0 cp-skill skill-a" "$(discover "$WORK/exclude.txt" excluded)"
printf 'excluded\ncp-skill skill-a\n' > "$WORK/exclude-all.txt"
check "discovery: a fleet the exclusions empty fails" "rc=1 " "$(discover "$WORK/exclude-all.txt")"
cp "$WORK/exclude.txt" "$WORK/exclude-locked.txt"
chmod 000 "$WORK/exclude-locked.txt"
if [[ "$(id -u)" -ne 0 ]]; then
    check "discovery: an unreadable exclusion file fails discovery" "rc=1 " "$(discover "$WORK/exclude-locked.txt")"
fi
check "repos: no inline repos and no file means discovery" "cp-skill skill-a" \
    "$(PATH="$DISC_BIN:$PATH" GH_STUB_DIR="$DISC" FR_MIRROR_RE='git\.(netresearch|lufox)\.de/' \
        bash -c 'source "$1" && fr_repos_from "" "" "$2"' \
        _ "$SCRIPTS/fleet-release-github.sh" "$WORK/exclude.txt" 2> /dev/null | paste -sd ' ' -)"
printf 'repo-one repo-two  # two on a line\nrepo-three\n' > "$WORK/repos-spaced.txt"
check "repos: a repos file may hold several names on a line" "repo-one repo-two repo-three" \
    "$(fr_repos_from "" "$WORK/repos-spaced.txt" /dev/null | paste -sd ' ' -)"
check "fleet-exclude-github.txt names coding_agent_cli_toolset" yes \
    "$(grep -qx coding_agent_cli_toolset < <(fr_list_names "$SCRIPTS/fleet-exclude-github.txt") && echo yes || echo no)"

# --- preflight: survey and bump run roll-changelog.py through uv (retro-skill#201)
# Without uv the survey classified every CHANGELOG as "unknown" without a word,
# and the bump failed after bump-version.sh had already changed the worktree.
nouv_bin="$WORK/nouv-bin"; mkdir -p "$nouv_bin"
for t in git jq python3 mkdir; do ln -sf "$(command -v "$t")" "$nouv_bin/$t"; done
printf '#!/bin/sh\nexit 0\n' > "$nouv_bin/gh"; chmod 755 "$nouv_bin/gh"
# `trap - EXIT` in each subshell: fr_die exits it, and the inherited trap
# would otherwise remove $WORK in the middle of this run.
for phase in survey bump; do
    out=$( (trap - EXIT; PATH="$nouv_bin"; fr_preflight "$phase" gh) 2>&1 ) && rc=0 || rc=$?
    check "preflight $phase without uv stops before any work" "1 yes" \
        "$rc $(grep -qF 'uv required' <<<"$out" && echo yes || echo no)"
done
# A stub, so the control does not depend on the runner having uv installed.
uv_bin="$WORK/uv-bin"; mkdir -p "$uv_bin"
printf '#!/bin/sh\nexit 0\n' > "$uv_bin/uv"; chmod 755 "$uv_bin/uv"
out=$( (trap - EXIT; PATH="$nouv_bin:$uv_bin"; fr_preflight survey gh) 2>&1 ) && rc=0 || rc=$?
check "preflight survey with uv passes (control)" "0" "$rc"
[[ "$rc" -eq 0 ]] || printf '       %s\n' "$out"

# --- One sweep per workdir ----------------------------------------------------
# lock_callers <workdir> starts two callers at once and prints how many got the
# lock and how many were told that it is taken. A winner holds it until both
# have answered. The mkdir on PATH reports success for an existing directory,
# as the one of uutils coreutils (0.10.0) can do for two callers.
mkdir -p "$WORK/lock-bin"
printf '#!/bin/sh\n"%s" "$@" 2>/dev/null\nexit 0\n' "$(command -v mkdir)" > "$WORK/lock-bin/mkdir"
chmod 755 "$WORK/lock-bin/mkdir"
# shellcheck disable=SC2016  # expanded by the inner bash
LOCK_CALLER='PATH="$4:$PATH"; source "$1"; FR_WORKDIR="$2"
    fr_lock test > "$2/out.$3" 2>&1 && echo won >> "$2/out.$3"
    : > "$2/done.$3"
    for _ in $(seq 1 100); do [[ -e "$2/done.1" && -e "$2/done.2" ]] && break; sleep 0.05; done'
lock_callers() {
    local dir="$1" n
    for n in 1 2; do
        bash -c "trap ': > \"$dir/done.$n\"' EXIT; $LOCK_CALLER" \
            _ "$SCRIPTS/fleet-release-common.sh" "$dir" "$n" "$WORK/lock-bin" &
    done
    wait
    echo "won=$(cat "$dir"/out.* | grep -c '^won$') refused=$(cat "$dir"/out.* | grep -c 'workdir locked by running pid')"
}
lock_results=""
for n in 1 2 3 4 5 6 7 8 9 10; do
    mkdir -p "$WORK/lock-$n"
    lock_results+="$(lock_callers "$WORK/lock-$n")"$'\n'
done
check "lock: of two simultaneous callers exactly one gets it" "won=1 refused=1" \
    "$(sort -u <<<"${lock_results%$'\n'}")"
check "lock: it is gone after the sweep" "no" "$([[ -e "$WORK/lock-1/.lock" ]] && echo yes || echo no)"
# A dead PID, and a directory whose owner died before it wrote one.
sleep 0 & dead_pid=$!; wait "$dead_pid"
for stale in "$dead_pid" ""; do
    mkdir -p "$WORK/lock-stale/.lock"
    printf '%s' "$stale" > "$WORK/lock-stale/.lock/pid"
    out=$( (FR_WORKDIR="$WORK/lock-stale"; fr_lock test; cat "$WORK/lock-stale/.lock/pid") 2>&1 ) && rc=0 || rc=$?
    check "lock: a stale one (pid '${stale:+dead}') is taken over" "0 1 $$" \
        "$rc $(grep -c 'taking over stale lock' <<<"$out") $(tail -1 <<<"$out")"
done

echo
if [ "$fail" -eq 0 ]; then
    echo "All fleet-release tests passed"
else
    echo "Some fleet-release tests FAILED"
fi
exit "$fail"
