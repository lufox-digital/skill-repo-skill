<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Plugin Hooks

A skill repository can ship Claude Code hooks in `hooks/hooks.json`. A hook
that registers, runs and exits 0 can still do nothing: `cli-tools-skill`
shipped one for months that could never have fired, and no check noticed.
Measured against the [hooks reference](https://code.claude.com/docs/en/hooks)
and a live session (2026-09).

## Contents

- Pick the event that fires
- Read the input the event actually carries
- Plain stdout does not reach the model
- Start the hook script
- Verify live, not only in unit tests
- Route requests to a plugin agent

## Pick the event that fires

`PostToolUse` fires only after a tool call **succeeds**. A Bash command that
exits non-zero — `command not found` is exit 127 — fires
**`PostToolUseFailure`** instead. A hook meant to react to failures must
register for `PostToolUseFailure`; add `PostToolUse` only for the case where a
failing command sits inside a pipeline or list whose overall status is 0.

## Read the input the event actually carries

| Event | Where the text is |
|---|---|
| `PostToolUseFailure` | top-level `error`: first line `Exit code N`, then stdout and stderr interleaved |
| `PostToolUse` (Bash) | `tool_response.stdout` / `tool_response.stderr` |

There is no top-level `output` or `stdout`. Match only the lines the failing
program prints (e.g. `bash: line 1: rg: command not found`), not a phrase
anywhere in the text, or ordinary output that quotes it triggers the hook.

## Plain stdout does not reach the model

Plain stdout from these events goes nowhere the model sees. To add context
without signalling an error, emit JSON:

```json
{"hookSpecificOutput": {"hookEventName": "PostToolUseFailure", "additionalContext": "…"}}
```

The other path is exit status 2: its stderr is shown to Claude as feedback on
the failed or completed call. Use it for a genuine objection, not for advice
on a call that behaved normally.

Keep the text to what the hook knows: a shell's `command not found` means the
name did not resolve on PATH, not that the tool is absent. A hint hook fails
open — any exception exits 0 with no output — so it can never break the call
it observes. A guard is the exception: see the next section.

## Start the hook script

A hook `command` without `args` runs through `sh -c`. Three things decide
whether it starts at all, and each was measured in the 2026-10 rollout of
Python 3.11 across the skill repositories.

**Quote the path placeholder.** An unquoted `${CLAUDE_PLUGIN_ROOT}` is split
at every space in the install path. Under a plugin root containing a space,
all nine hook commands of the fleet failed to open their script ("No such file
or directory"); quoted, all nine started. Write
`env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory "${CLAUDE_PLUGIN_ROOT}" "${CLAUDE_PLUGIN_ROOT}/scripts/x.py"`
— double quotes; in single quotes the placeholder reaches the program
unexpanded, or an inner `sh -c '…'` expands and splits it — or use exec
form, where `command` is the executable and `args` holds one argument per
element without any shell. For uv that is `"command": "env"` with
`"args": ["-u", "VIRTUAL_ENV", "-u", "CONDA_PREFIX", "uv", "run", "--directory", "${CLAUDE_PLUGIN_ROOT}", "${CLAUDE_PLUGIN_ROOT}/scripts/x.py"]`. `validate-skill.sh` warns about an unquoted placeholder.

**The launcher's own exit code counts.** Exit 2 blocks the call; any other
non-zero exit, a timeout or "command not found" (127) lets it through. `uv run`
exits **2** when it finds no Python that satisfies the script's
`requires-python`, so a hook that cannot start blocks as if it had objected.
Decide per hook which way a failure to start should fall:

| Hook | Command | A start failure |
|---|---|---|
| Guard (it denies) | `env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python ">=3.11" --directory "${CLAUDE_PLUGIN_ROOT}" "${CLAUDE_PLUGIN_ROOT}/…/guard.py"` with `"onFailure": "block"` | blocks: a guard that cannot run must not silently let everything through |
| Hint (it only adds context; it denies, if at all, through JSON) | `env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --python ">=3.11" --directory "${CLAUDE_PLUGIN_ROOT}" "${CLAUDE_PLUGIN_ROOT}/…/hint.py" \|\| true` | lets the call through |
| Guard that blocks with its own exit 2 but is documented as fail-open | `if env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --directory "${CLAUDE_PLUGIN_ROOT}" --no-python-downloads ">=3.11" >/dev/null 2>&1; then env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --offline --python ">=3.11" --directory "${CLAUDE_PLUGIN_ROOT}" "${CLAUDE_PLUGIN_ROOT}/…/gate.py"; fi` | lets the call through; once it runs, its exit 2 still blocks |

`|| true` would turn the third hook's own exit 2 into a pass, so it never
blocks; the bare guard form would block every call on a machine without
Python 3.11. The `uv python find` test separates the two: measured, it exits 0
on `python:3.9-slim` without starting the script, and passes the script's exit
2 through on `python:3.12-slim`. Without uv the test fails and the hook is
skipped. The script must declare only standard-library dependencies, because
`--offline` makes a package missing from uv's cache an exit 2.

**Name the Python floor in the `uv run` itself.** Without `--python`, uv
takes the version from a `.python-version` in the plugin root. A file that
pins a patch release the machine lacks makes `uv run --offline` exit 2 with
"No interpreter found for Python 3.13.99". Measured with uv 0.13.13 and that
pin: the hint form hid its hint, and the fail-open guard form returned exit 2,
which blocks, because its `uv python find ">=3.11"` test passed and only the
run failed. With `--python ">=3.11"` both ran on the installed 3.15.2, and the
guard's own exit 2 still came through.

The value is the script's own `requires-python`, copied, and the same value
goes into the `uv python find` test. `">=3.11"` above is the fleet floor; a
script that declares `">=3.12"` writes `--python ">=3.12"`. A request below the
script's floor wins over it: measured, `--python 3.12` started a script that
declares `">=3.14"` on 3.12 with only a warning, and a script using newer
syntax then fails with exit 1, which lets the call through. The guard form without `--offline`
needs the floor too: without it uv tries to download the pinned release, and a
release that does not exist ends in exit 2. Quote the specifier: unquoted,
`>=3.11` is a shell redirect. `validate-skill.sh` accepts `--python` with a
quoted specifier or a bare version number directly after `run` or
`run --offline`, before `--directory`.

`onFailure: "block"` turns every failure of the hook — crash, timeout, missing
uv — into a block. Claude Code honours it from v2.1.295; older clients ignore
the field, so say so in the `compatibility` line of `SKILL.md`. The only
other value is `"continue"`: the call goes through when the hook fails, but exit 2
still blocks, also uv's own, so a hint hook keeps its `|| true`. With any further
value, such as `"allow"`, on a `PreToolUse`, `PermissionRequest` or
`PreSkillShellCommand` hook, Claude Code loads nothing of the plugin, neither
skills nor the other hooks; on other events it ignores that hook entry.
`validate-skill.sh` reports such a value as an error. For every other value,
run `claude plugin validate --strict .`: without `--strict`, a hook entry that
Claude Code ignores, for example one with an unknown event name, is only a
warning with exit code 0. When `claude` is installed, `validate-skill.sh` runs
the command and reports its errors and warnings. A guard's
timeout must cover the first start on a machine without Python 3.11, when uv
downloads one (36 MiB, 1.8 s in a `python:3.9-slim` container).

**A hint hook stays off the network.** Without `--offline`, that first start
downloads the interpreter inside the hook. With `--offline`, uv uses only what
is installed: on Python 3.9 it exits 2 after 0.3 s without a download, which
`|| true` turns into a pass; on 3.12 the script runs as before. Any other
`uv run` of a skill script installs the interpreter, and the hook works from
then on.

**Keep uv out of the project directory.** A hook runs in the session's
current directory, which is the user's project or a repository they just
cloned. `uv run` and `uv python find` look for a `.venv` there and in every
parent directory, and execute its `bin/python3` to inspect it, so a
repository that ships a `.venv/` runs its own code without a permission
prompt (CWE-427). `--directory "${CLAUDE_PLUGIN_ROOT}"` moves that search
into the plugin; `--no-project`, `--no-config`, `--script` and
`--python-preference only-system` do not stop it (measured with uv 0.13.13).
An active `VIRTUAL_ENV` or `CONDA_PREFIX` is used even with `--directory`,
so the commands above clear both with `env -u`. `--directory` also moves the
script's working directory to the plugin root: a script that resolves relative
paths from the command it checks (`--body-file body.md`, `git -C sub`) takes
the session's directory from the `cwd` field of the hook input before the
first check, and stays at the plugin root when the field is missing or the
directory is gone, because a guard with `onFailure: block` that raises blocks
every call:

```python
session_dir = payload.get("cwd")
if isinstance(session_dir, str) and os.path.isdir(session_dir):
    with contextlib.suppress(OSError):
        os.chdir(session_dir)
```

A script that starts `uv run` itself from there repeats `--directory` and
the cleared environment for that call. `--directory` needs uv 0.4.16 or
later. The search still walks up from the plugin root, so a `.venv` above
it (for example `~/.venv`) is used; that directory belongs to the user, as
does every directory on `PATH`. A script that the agent starts from
a Markdown file that the agent reads needs its working directory in the
project, so it uses the two-step form in `repository-quality-rules.md`,
section "Python-Skripte", instead of `--directory`.

`validate-skill.sh` accepts a `uv` call in `hooks/hooks.json` only in the
forms above: `env -u VIRTUAL_ENV -u CONDA_PREFIX uv run [--offline]` or
`uv python find`, followed directly by `--directory "${CLAUDE_PLUGIN_ROOT}"` or a
directory below it. Every other `uv` in a hook command is an error, and so is
a hook that starts a script whose shebang calls uv, unless that script is the
argument directly after such a `uv run`. It does not see a `uv` that a shell
script started by the hook runs.

## Keep the tests of a hook out of the real temporary directory

A test that imports the hook cannot redirect it with `TMPDIR`: `tempfile.gettempdir()`
keeps its first answer. Set `tempfile.tempdir` to a directory of the test before you import
the hook, because a hook can compute its path at the import. Keep the old value, and restore
it in the cleanup, also after a failure. Otherwise a marker file of the test in `/tmp` silences the real hook,
or the other way round.

## Verify live, not only in unit tests

Unit tests prove the script; they cannot prove Claude Code calls it, with
this input, and shows the result. Load the checkout as a plugin and make the
model trigger the hook:

```bash
claude -p --plugin-dir <checkout> --allowedTools Bash \
  "Run: bash -c 'PATH=/nonexistent; rg --version'. Quote verbatim any hook context you received, or say NONE."
```

`NONE` means the hook is dead, whatever its tests say. Repeat once after
installing from the marketplace, since `${CLAUDE_PLUGIN_ROOT}` then points
into the plugin cache.

## Route requests to a plugin agent

An agent's `description` alone rarely makes the main loop delegate to it.
Measured on 2026-12-09 for the `ui-engineer` agent of coding-ai/ui-agent,
with paired `claude -p --plugin-dir` runs over 12 UI and 8 non-UI prompts:

| Arm | UI prompts delegated | Non-UI prompts delegated |
|---|---|---|
| description only | 0 of 12 | 0 of 8 |
| description with "Use proactively" | 1 of 12 | 0 of 8 |
| `UserPromptSubmit` hint hook | 11 of 12 | 0 of 8 |

The hook matches a term list against the prompt and returns
`additionalContext` that asks for the Agent tool with the agent's
`subagent_type` as the first call. The hint tells the model to skip a
prompt that asks for no work (a question for information, a complaint, a
mention), the agent's own session and an explicit "do not delegate". A task
phrased as a question ("Can you build a landing page?") still gets the hint. The hook skips a
prompt whose start, after leading whitespace, is one of the turns the harness
or another tool injects: `<task-notification`, `<local-command-`,
`<command-`, `<system-reminder`, `<teammate-message`, "Another Claude
session sent a message" and "The plannotator plugin sent a message". Without
that check a completion notice that mentions CSS starts another agent. Check
only the start: a typed prompt can carry a pasted tag further in. Keep the term list under unit
tests driven by the plugin's `eval_queries.json`, and add a positive case for
every veto: a veto such as "brand new" silently drops "build a brand new
landing page". The hook runs in every session of everyone who installs the plugin. Before
release, run `is_ui_prompt` (or its equivalent) over the typed prompts in the
stored transcripts `~/.claude/projects/*/*.jsonl`. A typed prompt is a record
with `"type": "user"`, without `isMeta: true`, without
`isCompactSummary: true` and without a `tool_result` block. Take its `message.content` if it is a string, else the text of its
`text` blocks; a prompt with a pasted screenshot also holds `image` blocks.
Most `user` records are tool results. Read every match that is no task for the
agent, and add each one as a negative case to `eval_queries.json`.

Naming, also measured on 2026-12-09:

- A plugin agent is `<plugin>:<agent>`, for the Agent tool's
  `subagent_type` and for `claude --agent ui-agent:ui-engineer` alike.
- The agent's `skills:` frontmatter loads its skills into the context only
  when the agent runs as a subagent. Started with `claude --agent`, it must
  load them with the Skill tool; say so in the agent's prompt. The frontmatter
  names the plugin's own skills bare, as `ui-engineer` does with
  `skills: [ui-workflow]`.
- In a Skill tool call and in skill text, a plugin skill is
  `<plugin>:<skill>`. A bare name there resolves only where a personal copy
  of the skill exists, so write the prefixed form.
