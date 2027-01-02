#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# tests/run-hook.sh — scripts/run-hook.sh, the entry point of the pre-commit
# hooks: it runs a script in its version on main and falls back to the copy of
# the pinned rev. "main" is a file:// directory here, so no case needs network.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# The caller's git configuration (signing, hooks path) must not reach the
# throwaway repositories.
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

# A pinned checkout with a stub script, and a "main" with a newer one.
pinned="$WORK/pinned"
main="$WORK/main"
mkdir -p "$pinned/scripts" "$pinned/skills/skill-repo/scripts" "$main"
cp "$ROOT/scripts/run-hook.sh" "$pinned/scripts/"
printf 'echo "pinned $*"\n' >"$pinned/skills/skill-repo/scripts/stub.sh"
mkdir "$WORK/tmp"
url="file://$main"
run() { TMPDIR="$WORK/tmp" SKILL_REPO_SCRIPTS_URL="$url" bash "$pinned/scripts/run-hook.sh" stub.sh "$@" 2>"$WORK/err"; }
on_main() { printf '#!/usr/bin/env bash\n%s\n' "$1" >"$main/stub.sh"; }
notice() { grep -c 'running the copy of the pinned rev' "$WORK/err"; }

on_main 'echo "main $*"'
check "the version on main runs, with its arguments" "main --a b c" "$(run --a 'b c')"
check "no notice when main was loaded" 0 "$(notice)"

on_main 'exit 3'
run >/dev/null
check "the exit code of the script is returned" 3 "$?"

on_main 'if then'
check "a script with a syntax error falls back" "pinned x" "$(run x)"
: >"$main/stub.sh"
check "an empty file falls back" "pinned x" "$(run x)"
echo 'Access denied by proxy policy.' >"$main/stub.sh"
check "a text that is no script falls back" "pinned x" "$(run x)"
rm "$main/stub.sh"
check "a file that cannot be loaded falls back" "pinned x" "$(run x)"
check "the fallback says so" 1 "$(notice)"
printf 'exit 4\n' >"$pinned/skills/skill-repo/scripts/stub.sh"
run >/dev/null
check "the exit code of the pinned copy is returned" 4 "$?"

# Two answers only an HTTP server gives: an error status whose body is a valid
# script, and no answer at all.
printf 'echo "pinned $*"\n' >"$pinned/skills/skill-repo/scripts/stub.sh"
python3 - "$WORK/port" <<'PY' &
import http.server, sys, time
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/slow/"):
            time.sleep(20)
        self.send_response(404)
        self.end_headers()
        self.wfile.write(b"#!/usr/bin/env bash\necho body of the error page\n")
    def log_message(self, *args):
        pass
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w") as f:
    f.write(f"{server.server_port}\n")
server.serve_forever()
PY
server=$!
trap 'kill "$server" 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
[ -s "$WORK/port" ] || { echo "  FAIL the HTTP server did not start"; exit 1; }
url="http://127.0.0.1:$(cat "$WORK/port")/error"
check "the body of an HTTP error is not run" "pinned x" "$(run x)"
url="http://127.0.0.1:$(cat "$WORK/port")/slow"
SECONDS=0
check "a server that does not answer falls back" "pinned x" "$(run x)"
check "after at most 10 seconds" yes "$([ "$SECONDS" -le 10 ] && echo yes || echo no)"
check "no temporary file is left behind" "" "$(ls -A "$WORK/tmp")"

# As a commit hook in a linked worktree git sets GIT_DIR and GIT_INDEX_FILE to
# the repository being committed. The launcher must leave its index alone and
# pass both on: "git commit <path>" commits from a temporary index, so only
# with GIT_INDEX_FILE does the script see what is being committed.
on_main 'git ls-files | sort | tr "\n" " "'
repo="$WORK/repo"
git init -q -b main "$repo"
git -C "$repo" config user.name t
git -C "$repo" config user.email t@example.invalid
git -C "$repo" commit -q --allow-empty -m init
git -C "$repo" worktree add -q "$WORK/linked" -b linked
cat >"$repo/.git/hooks/pre-commit" <<EOF
#!/usr/bin/env bash
SKILL_REPO_SCRIPTS_URL="file://$main" bash "$pinned/scripts/run-hook.sh" stub.sh >"$WORK/seen"
EOF
chmod +x "$repo/.git/hooks/pre-commit"
echo a >"$WORK/linked/a"
echo b >"$WORK/linked/b"
git -C "$WORK/linked" add a b
git -C "$WORK/linked" commit -q -m a a
check "a commit in a linked worktree succeeds" 0 "$?"
check "the script sees the index of the commit" "a " "$(cat "$WORK/seen")"
check "the other staged file is still staged afterwards" "A  b" "$(git -C "$WORK/linked" status --porcelain 2>&1)"

# Each hook names an existing script, and that script works as a single file,
# because only that file is loaded.
entries="$(sed -n 's/^  entry: //p' "$ROOT/.pre-commit-hooks.yaml")"
check "every hook goes through run-hook.sh" "$(wc -l <<<"$entries")" "$(grep -c '^scripts/run-hook\.sh [a-z-]*\.sh$' <<<"$entries")"
while read -r _ name; do
    alone="$WORK/alone"
    rm -rf "$alone"
    mkdir "$alone"
    cp "$ROOT/skills/skill-repo/scripts/$name" "$alone/"
    (cd "$ROOT" && bash "$alone/$name" >"$WORK/out" 2>&1)
    check "$name works as a single file" 0 "$?"
done <<<"$entries"

# The downloaded validator must work alone, including aliased skill files.
# These fixtures intentionally have no plugin metadata. Inspect manifest errors only.
sample="$WORK/sample"
nested="$sample/skills/demo"
mkdir -p "$nested/evals" "$sample/evals"
echo '# Demo' >"$nested/SKILL.md"
ln -s skills/demo/SKILL.md "$sample/SKILL.md"
cp "$ROOT/skills/skill-repo/scripts/validate-skill.sh" "$main/"
manifest_errors() {
    TMPDIR="$WORK/tmp" SKILL_REPO_SCRIPTS_URL="file://$main" bash "$pinned/scripts/run-hook.sh" validate-skill.sh "$sample" >"$WORK/log" 2>&1
    grep -c 'invalid behavioral manifest:' "$WORK/log"
}
echo '{"schema_version":1,"skill":"demo","change":"test","cases":[{"id":"a","category":"positive"}],"justifications":{"negative":"n","regression":"r","exceptional":"e"}}' >"$sample/evals/behavior-manifest.json"
cp "$sample/evals/behavior-manifest.json" "$nested/evals/"
check "valid manifests work with a standalone hook" 0 "$(manifest_errors)"
echo '{}' >"$nested/evals/behavior-manifest.json"
check "nested manifest checked despite root alias" 1 "$(manifest_errors)"
echo '{}' >"$sample/evals/behavior-manifest.json"
check "both invalid manifests reported" 2 "$(manifest_errors)"

if [ "$fail" = 0 ]; then echo "run-hook: all checks passed"; else echo "run-hook: FAILED"; fi
exit "$fail"
