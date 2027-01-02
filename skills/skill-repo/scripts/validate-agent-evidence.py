#!/usr/bin/env -S uv run --script
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Check captured agent evidence; never run an agent or infer tools from prose.

Usage: uv run validate-agent-evidence.py RUN.json
Exit: 0 = measured pass, 1 = measured fail, 2 = invalid or incomplete evidence.
The collector and independent outcome verifier are trusted inputs. Hashes bind
their files, not their truth. See references/agent-evidence.md for the contract.
"""

import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path

PROVENANCE = (
    "model",
    "harness",
    "tool_environment",
    "skill_revision",
    "task_revision",
    "target_revision",
    "effort",
)


def require(condition, message):
    """Reject evidence that violates a contract prerequisite."""
    if not condition:
        raise ValueError(message)


def nonempty(value):
    """Accept only nonblank string identifiers and provenance."""
    return isinstance(value, str) and bool(value.strip())


def artifact(spec, root):
    """Read a UTF-8 artifact after confining its path and checking its hash."""
    require(isinstance(spec, dict), "artifact must name path and sha256")
    require(nonempty(spec.get("path")), "artifact path is required")
    path = (root / spec["path"]).resolve()
    require(
        path.is_relative_to(root.resolve()),
        "artifact must remain inside the run directory",
    )
    require(path.is_file(), f"missing artifact: {spec['path']}")
    content = path.read_bytes()
    require(
        hashlib.sha256(content).hexdigest() == spec.get("sha256"),
        f"artifact hash mismatch: {spec['path']}",
    )
    return content.decode("utf-8")


def trajectory_events(text):
    """Identify supported ATIF JSON or complete Claude JSON/JSONL events."""
    try:
        raw = json.loads(text)
    except json.JSONDecodeError:
        raw = [json.loads(line) for line in text.splitlines() if line.strip()]
    if isinstance(raw, dict) and isinstance(raw.get("steps"), list):
        return "atif", raw["steps"], raw.get("continued_trajectory_ref") is not None
    if isinstance(raw, dict):
        raw = [raw]
    require(
        isinstance(raw, list) and bool(raw),
        "trajectory must contain ATIF steps or Claude events",
    )
    require(all(isinstance(e, dict) for e in raw), "invalid trajectory event")
    require(
        any(e.get("type") in {"assistant", "result"} for e in raw),
        "unknown trajectory format",
    )
    return "claude", raw, False


def optional_container(value, kind, label):
    """Normalize optional null containers while rejecting other wrong types."""
    if value is None:
        return kind()
    require(isinstance(value, kind), f"invalid {label}")
    return value


def atif_calls(event):
    """Extract invocations only from ATIF agent steps."""
    if event.get("source") != "agent":
        return []
    calls = []
    raw = optional_container(event.get("tool_calls"), list, "ATIF tool calls")
    for call in raw:
        require(isinstance(call, dict), "invalid ATIF tool call")
        calls.append(
            {
                "id": call.get("tool_call_id"),
                "name": call.get("function_name"),
                "arguments": call.get("arguments", {}),
            }
        )
    return calls


def atif_results(event):
    """Collect ATIF returned and failed call IDs separately."""
    observation = optional_container(event.get("observation"), dict, "ATIF observation")
    results = optional_container(observation.get("results"), list, "ATIF results")
    returned, failed = set(), set()
    for result in results:
        require(isinstance(result, dict), "invalid ATIF observation result")
        extra = optional_container(result.get("extra"), dict, "ATIF result extra")
        call_id = result.get("source_call_id")
        if call_id:
            returned.add(call_id)
            if result.get("is_error") or extra.get("is_error"):
                failed.add(call_id)
    return returned, failed, False, []


def claude_blocks(event):
    """Read full Claude message blocks; ignore partial stream deltas."""
    message = event.get("message", {})
    require(isinstance(message, dict), "invalid Claude message")
    content = message.get("content", [])
    return (
        [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []
    )


def claude_calls(event):
    """Extract invocations only from complete Claude assistant messages."""
    if event.get("type") != "assistant":
        return []
    return [
        {"id": b.get("id"), "name": b.get("name"), "arguments": b.get("input", {})}
        for b in claude_blocks(event)
        if b.get("type") == "tool_use"
    ]


def claude_results(event):
    """Keep returned IDs, tool failures, and terminal run errors distinct."""
    returned, failed = set(), set()
    if event.get("type") == "result":
        denials = optional_container(
            event.get("permission_denials"), list, "Claude permission denials"
        )
        return returned, failed, bool(event.get("is_error")), denials
    if event.get("type") != "user":
        return returned, failed, False, []
    for block in claude_blocks(event):
        if block.get("type") != "tool_result":
            continue
        call_id = block.get("tool_use_id")
        if call_id:
            returned.add(call_id)
            if block.get("is_error"):
                failed.add(call_id)
    return returned, failed, False, []


def claude_completed(events):
    """Require an explicit successful terminal result after an assistant turn."""
    turns = [e for e in events if e.get("type") in {"assistant", "user", "result"}]
    if not turns or not any(e.get("type") == "assistant" for e in turns):
        return False
    final = turns[-1]
    return (
        final.get("type") == "result"
        and final.get("subtype") == "success"
        and final.get("is_error") is False
    )


def recorded_calls(text):
    """Read calls, successful returns, completeness, failures, and permission denials.

    ATIF is Harbor's steps/tool_calls/observation format. Claude stream-json
    uses complete assistant/user messages, so partial deltas cannot count twice.
    """
    fmt, events, continued = trajectory_events(text)
    require(all(isinstance(e, dict) for e in events), "invalid trajectory event")
    calls, returned, failed, denials = [], set(), set(), []
    broken = continued
    if fmt == "atif":
        require(
            any(e.get("source") == "agent" for e in events),
            "trajectory contains no recorded agent step",
        )
        extract_calls, extract_results = atif_calls, atif_results
    else:
        broken = not claude_completed(events)
        extract_calls, extract_results = claude_calls, claude_results
    for event in events:
        calls.extend(extract_calls(event))
        event_returns, event_failures, event_error, event_denials = extract_results(
            event
        )
        returned.update(event_returns)
        failed.update(event_failures)
        denials.extend(event_denials)
        broken = broken or event_error
    require(
        all(
            nonempty(c["id"])
            and nonempty(c["name"])
            and isinstance(c["arguments"], dict)
            for c in calls
        ),
        "tool call needs id, name and structured arguments",
    )
    call_ids = {c["id"] for c in calls}
    require(
        len(call_ids) == len(calls),
        "duplicate tool call id makes the evidence ambiguous",
    )
    require(returned.issubset(call_ids), "tool result has no matching recorded call")
    broken = broken or not call_ids.issubset(returned)
    return calls, returned - failed, broken, failed, denials


def selected(calls, expected):
    """Match an actual skill invocation or an exact installed skill read."""
    skill = expected["skill"]
    for call in calls:
        args = call["arguments"]
        if call["name"].lower() in {"skill", "invokeskill"}:
            value = args.get("skill") or args.get("name") or args.get("command")
            if isinstance(value, str) and value.strip().lstrip("/") == skill:
                return True
        # Read-based hosts must name the exact installed path in the contract.
        if (
            call["name"] == "Read"
            and expected.get("skill_path")
            and args.get("file_path") == expected["skill_path"]
        ):
            return True
    return False


def measured_verdict(result):
    """Combine only the measured boolean checks into a pass or fail verdict."""
    checks = []
    for key in ("routing_pass", "tools_pass", "outcome_pass"):
        if result[key] is not None:
            checks.append(result[key])
    return "pass" if all(checks) else "fail"


def validate_record(record):
    """Validate the collector's run contract before reading trajectory artifacts."""
    require(
        isinstance(record, dict)
        and type(record.get("schema_version")) is int
        and record["schema_version"] == 1,
        "schema_version must be 1",
    )
    require(
        record.get("evaluation") in {"selection", "task"},
        "evaluation must be selection or task",
    )
    for field in ("run_id", "case_id"):
        require(nonempty(record.get(field)), f"{field} is required")
    require(
        record.get("arm") in {"before", "after", "without"}, "unknown comparison arm"
    )
    require(
        record.get("split") in {"training", "validation", "holdout"},
        "unknown dataset split",
    )
    require(
        record.get("status") in {"completed", "error", "timeout", "blocked"},
        "unknown run status",
    )
    provenance = record.get("provenance")
    require(isinstance(provenance, dict), "provenance is required")
    for field in PROVENANCE:
        require(nonempty(provenance.get(field)), f"provenance.{field} is required")
    expected = record.get("expected")
    require(
        isinstance(expected, dict) and nonempty(expected.get("skill")),
        "expected.skill is required",
    )
    require(
        type(expected.get("should_trigger")) is bool, "should_trigger must be boolean"
    )
    require(
        "skill_path" not in expected or nonempty(expected["skill_path"]),
        "skill_path must be a path string",
    )
    requirements = expected.get("tool_calls", [])
    require(isinstance(requirements, list), "expected.tool_calls must be a list")
    for item in requirements:
        require(
            isinstance(item, dict) and nonempty(item.get("name")),
            "required tool needs a name",
        )
        require(
            "arguments_contains" not in item or nonempty(item["arguments_contains"]),
            "arguments_contains must be a nonempty literal",
        )
    return provenance, expected, requirements


def evaluate(record, root):
    """Measure routing, tool execution, and independent task outcomes separately."""
    provenance, expected, requirements = validate_record(record)
    result = {
        "schema_version": 1,
        "run_id": record["run_id"],
        "case_id": record["case_id"],
        "evaluation": record["evaluation"],
        "arm": record["arm"],
        "split": record["split"],
        "provenance": provenance,
        "run_status": record["status"],
        "verdict": "incomplete",
        "routing_pass": None,
        "tools_pass": None,
        "outcome_pass": None,
    }
    if record["status"] != "completed":
        return result
    calls, returned, broken, failed, denials = recorded_calls(
        artifact(record.get("trajectory"), root)
    )
    result["failed_tool_calls"] = sorted(failed)
    result["permission_denials"] = denials
    if broken or (record["evaluation"] == "selection" and (failed or denials)):
        result["run_status"] = "error"
        return result
    triggered = selected([c for c in calls if c["id"] in returned], expected)
    result["triggered"] = triggered
    result["routing_pass"] = triggered == expected["should_trigger"]
    if requirements:
        result["tools_pass"] = all(
            any(
                c["name"] == req["name"]
                and c["id"] in returned
                and req.get("arguments_contains", "")
                in json.dumps(c["arguments"], sort_keys=True, ensure_ascii=False)
                for c in calls
            )
            for req in requirements
        )
    if record["evaluation"] == "task":
        outcome = json.loads(artifact(record.get("outcome"), root))
        require(
            isinstance(outcome, dict) and type(outcome.get("passed")) is bool,
            "outcome must contain boolean passed",
        )
        require(
            nonempty(outcome.get("verifier")),
            "outcome must identify the independent verifier",
        )
        require(
            outcome.get("target_revision") == provenance["target_revision"],
            "outcome target revision does not match the recorded target",
        )
        result["outcome_pass"] = outcome["passed"]
    result["verdict"] = measured_verdict(result)
    return result


CATEGORIES = {"positive", "negative", "regression", "exceptional"}


def manifest(spec):
    require(
        spec["schema_version"] == 1
        and nonempty(spec["skill"])
        and nonempty(spec["change"]),
        "invalid manifest",
    )
    cases = spec["cases"]
    require(isinstance(cases, list) and cases, "missing cases")
    ids = set()
    covered = set()
    for case in cases:
        require(
            nonempty(case["id"])
            and case["id"] not in ids
            and case["category"] in CATEGORIES,
            "invalid case",
        )
        ids.add(case["id"])
        covered.add(case["category"])
    for category in CATEGORIES - covered:
        require(
            nonempty(spec.get("justifications", {}).get(category)),
            f"missing {category}",
        )
    return {"structural": "valid", "behavior": "unmeasured"}


def require_comparisons(groups):
    arms = {}
    for arm, provider, model, _revision, harness, effort, tools in groups:
        config = (provider, model, harness, effort, tools)
        arms.setdefault(config, set()).add(arm)
    for pair in arms.values():
        require(
            "after" in pair and bool(pair & {"before", "without"}),
            "missing comparison arm",
        )


def experiment(spec, root):
    """Compare captured, independently graded holdout trials, never disable controls."""
    import math

    groups = {}
    ids = set()
    controls = spec["mandatory_controls"]
    require(
        isinstance(controls, list) and controls and all(nonempty(x) for x in controls),
        "list mandatory controls",
    )
    tasks = {}
    for trial in spec["trials"]:
        ref = trial["record"]
        record = json.loads(artifact(ref, root))
        result = evaluate(record, (root / ref["path"]).resolve().parent)
        require(
            record["evaluation"] == "task" and record["split"] == "holdout",
            "independent holdout required",
        )
        require(result["run_id"] not in ids, "duplicate trial")
        ids.add(result["run_id"])
        require(
            isinstance(trial["active_controls"], list)
            and set(controls) <= set(trial["active_controls"]),
            "control missing",
        )
        require(
            result["arm"] != "without"
            or (
                spec["optional"] is True and record["expected"]["skill"] not in controls
            ),
            "required skill",
        )
        prov = result["provenance"]
        key = (
            result["arm"],
            trial["provider"],
            prov["model"],
            prov["skill_revision"],
            prov["harness"],
            prov["effort"],
            prov["tool_environment"],
        )
        case = (record["case_id"], prov["task_revision"])
        counts = tasks.setdefault(key, {})
        counts[case] = counts.get(case, 0) + 1
        group = groups.setdefault(
            key,
            {"trials": 0, "passed": 0, "incomplete": 0, "cost_usd": 0, "seconds": 0},
        )
        group["trials"] += 1
        group["passed"] += int(result["verdict"] == "pass")
        group["incomplete"] += int(result["verdict"] == "incomplete")
        for field in ("cost_usd", "seconds"):
            value = trial[field]
            require(
                type(value) in (float, int) and math.isfinite(value) and value >= 0,
                "invalid measurement",
            )
            group[field] += value
    require_comparisons(groups)
    require(
        len(groups) >= 2
        and all(counts == next(iter(tasks.values())) for counts in tasks.values()),
        "unbalanced trials",
    )
    return {
        "groups": [dict(configuration=key, **groups[key]) for key in sorted(groups)],
        "verdict": "incomplete"
        if any(g["incomplete"] for g in groups.values())
        else "measured",
    }


def suite_result(spec, root, repo):
    """Regrade all four cases and compare the affected Git objects with HEAD."""
    import os
    import re

    def git(*args):
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        return subprocess.check_output(
            ["git", "--literal-pathspecs", "-C", str(repo), *args], env=env
        )

    require(
        spec["schema_version"] == 1
        and nonempty(spec["candidate"])
        and nonempty(spec["harness"]),
        "missing provenance",
    )

    def commit_id(rev):
        require(
            isinstance(rev, str) and re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", rev),
            "full commit required",
        )
        rev = bytes.fromhex(rev).hex()
        require(
            git("rev-parse", rev + "^{commit}").decode().strip() == rev,
            "invalid commit",
        )
        return rev

    require(git("rev-parse", "--show-prefix") == b"\n", "supply the repository root")
    base, tested = commit_id(spec["base"]), commit_id(spec["tested"])
    head = git("rev-parse", "HEAD").decode().strip()
    changed = (
        git("diff", "--no-renames", "--name-only", "-z", base, tested)
        .decode()
        .split("\0")[:-1]
    )
    require(changed, "empty change")
    deps = spec["dependencies"]
    require(
        isinstance(deps, list)
        and all(
            nonempty(p) and ".." not in Path(p).parts and not Path(p).is_absolute()
            for p in deps
        ),
        "invalid dependency paths",
    )
    scope = sorted(set(changed + [str(Path(p)) for p in deps]))
    original, installed = verify_scope(git, scope, deps, base, tested, head, repo)
    results = suite_cases(spec, root, base, tested)

    def sha(data):
        return hashlib.sha256(data).hexdigest()

    verdicts = {r["verdict"] for r in results.values()}
    verdict = "fail" if "fail" in verdicts else "pass"
    if "incomplete" in verdicts:
        verdict = "incomplete"
    return {
        "schema_version": 1,
        "candidate": spec["candidate"],
        "harness": spec["harness"],
        "tested": tested,
        "head": head,
        "base": base,
        "original": sha(original),
        "scope": scope,
        "installed": sha(installed),
        "patch": sha(
            git("diff", "--binary", "--no-ext-diff", "--no-textconv", base, tested)
        ),
        "suite": sha(json.dumps(spec, sort_keys=True).encode()),
        "cases": results,
        "verdict": verdict,
    }


def check_checkout(repo, installed):
    """Check installed types even when status ignores mode changes."""
    for row in installed.split(b"\0"):
        if not row:
            continue
        meta, name = row.split(b"\t", 1)
        path = repo / name.decode("utf-8", errors="surrogateescape")
        mode = meta.split()[0]
        if mode == b"160000":
            require(
                path.is_dir() and (path / ".git").exists(), "missing scoped submodule"
            )
        elif mode in (b"100644", b"100755"):
            require(
                path.is_file()
                and bool(path.lstat().st_mode & 0o100) == (mode == b"100755"),
                "working tree executable mode changed",
            )


def check_worktree(git, ancestors):
    """Reject hidden index entries and local changes in the watched paths."""
    flags = git("ls-files", "-v", "-z")
    for row in flags.split(b"\0"):
        if row and (row[:1].islower() or row[:1] == b"S"):
            require(not ancestors(row[2:]), "unsafe index flags in scope")
    status = git(
        "status",
        "--ignore-submodules=none",
        "--porcelain=v1",
        "-z",
        "--no-renames",
        "--untracked-files=all",
        "--ignored",
    )
    require(
        not any(ancestors(row[3:]) for row in status.split(b"\0") if row),
        "uncommitted changes in scope",
    )


def verify_scope(git, scope, deps, base, tested, head, repo):
    """Match literal paths in Git output. Evidence paths never become arguments."""
    from pathlib import PurePosixPath

    watched = {PurePosixPath(p) for p in scope}

    parents = {parent for item in watched for parent in item.parents}

    def ancestors(name):
        path = PurePosixPath(name.decode("utf-8", errors="surrogateescape"))
        return watched.intersection((path, *path.parents)) or (
            {path} if path in parents else set()
        )

    def tree(revision):
        entries = []
        seen = set()
        for row in git("ls-tree", "--full-tree", "-rz", revision).split(b"\0"):
            if not row:
                continue
            matches = ancestors(row.split(b"\t", 1)[1])
            if matches:
                seen.update(matches)
                entries.append(row)
        return b"\0".join(entries), seen

    installed, present = tree(tested)
    require(all(PurePosixPath(d) in present for d in deps), "unknown prerequisite")
    require(installed == tree(head)[0], "stale evidence")
    check_worktree(git, ancestors)
    check_checkout(repo, installed)
    return tree(base)[0], installed


def suite_cases(spec, root, base, tested):
    cases = spec["cases"]
    require(
        set(cases) == {"positive", "negative", "regression", "exceptional"},
        "four case categories required",
    )
    results = {}
    for category, ref in cases.items():
        record = json.loads(artifact(ref, root))
        result = evaluate(record, (root / ref["path"]).resolve().parent)
        require(
            record.get("category") == category
            and record.get("candidate") == spec["candidate"]
            and record.get("baseline") == base,
            "wrong case binding",
        )
        require(result["provenance"]["harness"] == spec["harness"], "wrong harness")
        require(
            result["arm"] == "after" and result["split"] != "training",
            "need validation or holdout",
        )
        require(
            result["provenance"]["skill_revision"] == tested, "wrong skill revision"
        )
        require(record["expected"]["skill"] == spec["skill"], "wrong skill")
        if category != "exceptional":
            require(
                record["expected"]["should_trigger"] == (category != "negative"),
                "wrong routing expectation",
            )
        if category != "negative":
            require(result["evaluation"] == "task", "independent outcome required")
        results[category] = result
    for field in ("case_id", "run_id"):
        require(len({r[field] for r in results.values()}) == 4, "reused " + field)

    return results


def main():
    """Validate a run record confined to the current working directory."""
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "record", type=Path, help="run record within cwd; artifacts resolve beside it"
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--manifest", action="store_true")
    mode.add_argument("--experiment", action="store_true")
    mode.add_argument(
        "--suite-repo",
        type=Path,
        help="validate a change suite against this repository HEAD",
    )
    args = parser.parse_args()
    try:
        root = Path.cwd().resolve()
        record_path = (root / args.record).resolve()
        if not record_path.is_relative_to(root):
            raise ValueError("record must remain inside the working directory")
        record = json.loads(record_path.read_text(encoding="utf-8"))
        if args.manifest:
            print(json.dumps(manifest(record)))
            return 0
        if args.experiment:
            result = experiment(record, record_path.parent)
            print(json.dumps(result))
            return 2 if result["verdict"] == "incomplete" else 0
        result = (
            suite_result(record, record_path.parent, args.suite_repo)
            if args.suite_repo
            else evaluate(record, record_path.parent)
        )
    except (
        ValueError,
        OSError,
        TypeError,
        KeyError,
        AttributeError,
        subprocess.CalledProcessError,
    ) as exc:
        print(
            json.dumps({"schema_version": 1, "verdict": "invalid", "error": str(exc)})
        )
        return 2
    print(json.dumps(result, indent=2, sort_keys=True))
    return {"pass": 0, "fail": 1, "incomplete": 2}[result["verdict"]]


if __name__ == "__main__":
    sys.exit(main())
