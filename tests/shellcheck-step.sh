#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/shellcheck-step.sh — the "ShellCheck scripts" step of the validate.yml
# reusable: it takes the newest release, checks the file against the digest of
# the API, and fails when the linter finds something.
#
# The step is extracted from the workflow and executed. Stubs stand in for gh,
# sudo and sleep; the "release" holds a shellcheck that refuses a script with the
# word REFUSED. WORKFLOW may point at another copy of validate.yml.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="${WORKFLOW:-$ROOT/.github/workflows/validate.yml}"
# In /tmp, whatever TMPDIR says: the path goes into shell code below, and a
# space in it would split the arguments there.
WORK="$(mktemp -d /tmp/shellcheck-step.XXXXXX)"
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

BODY="$(step_body "ShellCheck scripts")"
if [[ -z "$BODY" ]]; then
    echo "  FAIL no step \"ShellCheck scripts\" with a run block in $WORKFLOW"
    exit 1
fi
# The step writes to fixed paths of the runner; the test keeps them in its own directory.
BODY="${BODY//\/tmp\//$WORK/tmp/}"
BODY="${BODY//-C \/tmp /-C $WORK/tmp }"
BODY="${BODY//\/usr\/local\/bin\/shellcheck/$WORK/bin/shellcheck}"

mkdir -p "$WORK/bin" "$WORK/release/shellcheck-v9.9.9" "$WORK/repo"
cat > "$WORK/release/shellcheck-v9.9.9/shellcheck" << 'STUB'
#!/usr/bin/env bash
[[ "$1" != --version ]] || { echo "version: 9.9.9 token: ${GH_TOKEN:-none}"; exit 0; }
! grep -q REFUSED "${@: -1}"
STUB
chmod +x "$WORK/release/shellcheck-v9.9.9/shellcheck"
tar -cJf "$WORK/release/asset.tar.xz" -C "$WORK/release" shellcheck-v9.9.9
GOOD="sha256:$(sha256sum "$WORK/release/asset.tar.xz" | cut -d' ' -f1)"

cat > "$WORK/bin/gh" << 'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_WORK/calls"
case "$1 $2" in
    "api repos/koalaman/shellcheck/releases/latest")
        [[ "$MODE" != no-api ]] || exit 1
        jq -n --arg d "$DIGEST" '{tag_name:"v9.9.9",assets:[
            {name:"shellcheck-v9.9.9.darwin.x86_64.tar.xz",digest:"sha256:0"},
            {name:"shellcheck-v9.9.9.linux.x86_64.tar.xz",digest:(if $d == "" then null else $d end)}]}' ;;
    "release download")
        [[ "$3" == v9.9.9 && "$*" == *"--pattern shellcheck-v9.9.9.linux.x86_64.tar.xz "* ]] || exit 1
        while [[ "$1" != --output ]]; do shift; done
        cp "$STUB_WORK/release/asset.tar.xz" "$2" ;;
    *) exit 1 ;;
esac
STUB
printf '#!/usr/bin/env bash\n"$@"\n' > "$WORK/bin/sudo"
printf '#!/usr/bin/env bash\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/gh" "$WORK/bin/sudo" "$WORK/bin/sleep"

run_step() { # MODE DIGEST — exit status of the step in $WORK/repo, output in $WORK/out
    rm -rf "$WORK/tmp" "$WORK/bin/shellcheck"; mkdir "$WORK/tmp"; : > "$WORK/calls"
    local rc=0
    (
        cd "$WORK/repo" || exit 9
        # GitHub runs the block with "bash --noprofile --norc -eo pipefail"
        env PATH="$WORK/bin:$PATH" STUB_WORK="$WORK" MODE="$1" DIGEST="$2" SEVERITY=error GH_TOKEN=x \
            bash --noprofile --norc -eo pipefail -c "$BODY"
    ) > "$WORK/out" 2>&1 || rc=$?
    echo "$rc"
}

echo 'echo hello' > "$WORK/repo/good.sh"
check "the newest release is taken and a good script passes" "0 yes" \
    "$(run_step ok "$GOOD") $(grep -q 'version: 9.9.9' "$WORK/out" && echo yes || echo no)"
check "the downloaded program does not get the job token" yes \
    "$(grep -q 'token: none' "$WORK/out" && echo yes || echo no)"
check "a file that differs from the digest stops the step before it runs" "1 no" \
    "$(run_step ok "sha256:$(printf '0%.0s' {1..64})") $(grep -q 'version:' "$WORK/out" && echo yes || echo no)"
check "a release without a digest is not used" "1 no" \
    "$(run_step ok "") $(grep -q '^release download' "$WORK/calls" && echo yes || echo no)"
check "an unreachable API is tried three times and named" "1 3 yes" \
    "$(run_step no-api "$GOOD") $(grep -c '^api ' "$WORK/calls") $(grep -q '::error::the newest shellcheck release could not be downloaded' "$WORK/out" && echo yes || echo no)"
echo 'echo REFUSED' > "$WORK/repo/bad.sh"
check "a finding fails the step" "1 yes" \
    "$(run_step ok "$GOOD") $(grep -q '::error::ShellCheck found errors' "$WORK/out" && echo yes || echo no)"

if [[ "$fail" -ne 0 ]]; then
    echo "Some shellcheck-step tests FAILED"
    exit 1
fi
echo "All shellcheck-step tests passed"
