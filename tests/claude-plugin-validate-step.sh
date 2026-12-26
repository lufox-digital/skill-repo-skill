#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/claude-plugin-validate-step.sh — the "Claude plugin validation" step of
# the validate.yml reusable, run against fixture repositories.
#
# The step is extracted from the workflow and executed in a clone as deep as the
# workflow checks it out, on the merge commit of a pull request. A stub stands in
# for npm: it installs a `claude` that refuses a plugin whose hooks hold "allow".
# The cases pin which pull requests run the validator and that its verdict fails
# the step.
#
# WORKFLOW may point at another copy of validate.yml.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="${WORKFLOW:-$ROOT/.github/workflows/validate.yml}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# A Git hook exports GIT_DIR; the fixtures would then write to the caller's
# repository.
while read -r var; do unset "$var"; done < <(git rev-parse --local-env-vars)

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

# step_lines <step name> — prints the lines of that step, or nothing
step_lines() {
    awk -v want="- name: $1" '
        { text = $0; sub(/^ +/, "", text) }
        text == want { on = 1; print; next }
        on && text ~ /^- name: / { exit }
        on { print }' "$WORKFLOW"
}

STEP="$WORK/step.sh"
step_lines "Claude plugin validation" | awk '
    body { print substr($0, 11) }
    /^ *run: \|$/ { body = 1 }' > "$STEP"
if [[ ! -s "$STEP" ]]; then
    echo "  FAIL the \"Claude plugin validation\" step was not found in $WORKFLOW"
    echo "claude-plugin-validate-step: FAILED"
    exit 1
fi
DEPTH="$(step_lines "Checkout repository" | awk '$1 == "fetch-depth:" { print $2 }')"
check "the step runs for pull requests only" 1 \
    "$(step_lines "Claude plugin validation" | grep -cF "if: \${{ github.event_name == 'pull_request' }}")"

mkdir "$WORK/bin"
cat > "$WORK/bin/npm" <<'EOF'
#!/usr/bin/env bash
echo "npm $*"
dir="$3"
mkdir -p "$dir/node_modules/.bin" "$dir/node_modules/@anthropic-ai/claude-code"
printf '%s\n' '#!/usr/bin/env bash' 'echo "claude $*"' '! grep -q "\"allow\"" hooks/hooks.json' > "$dir/node_modules/.bin/claude"
chmod +x "$dir/node_modules/.bin/claude"
EOF
# shellcheck disable=SC2016 # the stub expands its own argument
printf '%s\n' '#!/usr/bin/env bash' 'echo "node ${1##*/}"' > "$WORK/bin/node"
chmod +x "$WORK/bin/npm" "$WORK/bin/node"

g() { git -C "$WORK/origin" -c user.name=t -c user.email=t@example.org -c commit.gpgsign=false "$@" > /dev/null 2>&1; }

# run_step <name> <script that changes the pull request> [script that changes main]
# — prints the exit code of the step on the merge commit; the log is <name>.log
run_step() {
    local name="$1" change="$2" base_change="${3:-}"
    rm -rf "$WORK/origin"
    mkdir -p "$WORK/origin/.claude-plugin" "$WORK/origin/hooks"
    git -C "$WORK/origin" init -q -b main
    echo '{"version": "1.0.0"}' > "$WORK/origin/.claude-plugin/plugin.json"
    echo '{"onFailure": "block"}' > "$WORK/origin/hooks/hooks.json"
    g add . && g commit -m base
    g checkout -b feature
    (cd "$WORK/origin" && eval "$change") && g add . && g commit -m change
    g checkout main
    if [[ -n "$base_change" ]]; then
        (cd "$WORK/origin" && eval "$base_change") && g add . && g commit -m "main moves on"
    fi
    g merge --no-ff -m merge feature
    git clone -q --depth "${DEPTH:-1}" "file://$WORK/origin" "$WORK/$name" 2> /dev/null
    (cd "$WORK/$name" && PATH="$WORK/bin:$PATH" RUNNER_TEMP="$WORK/$name.tmp" bash -e "$STEP" > "$WORK/$name.log" 2>&1)
    echo $?
}
ran() { grep -c '^claude plugin validate --strict \.$' "$WORK/$1.log"; }

check "another file passes" 0 "$(run_step other 'echo x > README.md')"
check "another file does not install the program" 0 "$(grep -c '^npm ' "$WORK/other.log")"
check "a hook with a valid value passes" 0 "$(run_step hooks 'echo "{\"onFailure\": \"continue\"}" > hooks/hooks.json')"
check "a changed hooks.json runs the validator" 1 "$(ran hooks)"
check "the newest release is installed" 1 "$(grep -c '^npm install .*@anthropic-ai/claude-code@latest$' "$WORK/hooks.log")"
check "the install script of the package runs" 1 "$(grep -c '^node install.cjs$' "$WORK/hooks.log")"
check "a hook with a rejected value fails the step" 1 "$(run_step refused 'echo "{\"onFailure\": \"allow\"}" > hooks/hooks.json')"
check "a changed plugin.json passes when the plugin is valid" 0 "$(run_step manifest 'echo "{\"version\": \"1.0.1\"}" > .claude-plugin/plugin.json')"
check "a changed plugin.json runs the validator" 1 "$(ran manifest)"
check "a hooks.json changed only on main passes" 0 \
    "$(run_step behind 'echo x > README.md' 'echo "{\"onFailure\": \"allow\"}" > hooks/hooks.json')"
check "a hooks.json changed only on main does not run the validator" 0 "$(ran behind)"

if [[ $fail -eq 0 ]]; then
    echo "claude-plugin-validate-step: OK"
else
    echo "claude-plugin-validate-step: FAILED"
fi
exit "$fail"
