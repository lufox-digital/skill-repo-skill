#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
"""tests/review-bump-pr.py — review-bump-pr.py on real repositories and a fake forge.

Each test builds an origin, a clone and a bump made by the shipped scripts. Only gh
and glab are replaced: they answer with a head and record what is posted.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from collections.abc import Callable
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent / "skills/skill-repo/scripts"
SCRIPT = SCRIPTS / "review-bump-pr.py"
HOSTS = ("github", "gitlab")
AUTHOR = (
    *("-c", "user.name=t", "-c", "user.email=t@example.invalid"),
    *("-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"),
)
# Attributes come from this tree without files, so that a commit holds the bytes on disk.
NO_ATTRIBUTES = "--attr-source=4b825dc642cb6eb9a060e54bf8d69288fbee4904"

FAKE = """#!/usr/bin/env python3
import json, os, pathlib, sys
store = pathlib.Path(os.environ["FAKE_STATE"])
data = json.loads(store.read_text())
body = [a for a in sys.argv if a.startswith("body=")]
if body:
    data["posts"] += body
    out = {"html_url": "https://example.org/c/1", "id": 7}
else:
    sha = data["heads"].pop(0) if len(data["heads"]) > 1 else data["heads"][0]
    state = data["state"] or {"gh": "open", "glab": "opened"}[pathlib.Path(sys.argv[0]).name]
    target = data["targets"].pop(0) if len(data["targets"]) > 1 else data["targets"][0]
    out = {"head": {"sha": sha}, "base": {"ref": target}, "sha": sha, "target_branch": target}
    out["state"] = state
store.write_text(json.dumps(data))
print(json.dumps(out))
"""

SKILL = """---
name: x
description: "Use when testing"
metadata:
  version: "1.2.3"
---

# X

An example manifest:

    "version": "1.2.3",
"""

CHANGELOG = """# Changelog

## [Unreleased]

## [1.2.3] - 2026-12-01

### Added

- the old entry
"""


class Repository:
    """An origin with a main branch at 1.2.3, and a clone to work in."""

    def __init__(self, root: Path):
        self.origin, self.clone = root / "origin.git", root / "clone"
        self.env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")
        }
        self.run("git", "init", "-q", "--bare", "-b", "main", str(self.origin))
        self.run("git", "clone", "-q", str(self.origin), str(self.clone))
        manifest = {
            "$schema": "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
            "name": "x",
            "version": "1.2.3",
        }
        self.write("plugin.json", json.dumps(manifest, indent=2) + "\n")
        claude = {"name": "x", "version": "1.2.3", "skills": ["./skills/x"]}
        self.write(".claude-plugin/plugin.json", json.dumps(claude, indent=2) + "\n")
        self.write("skills/x/SKILL.md", SKILL)
        self.write("CHANGELOG.md", CHANGELOG)
        self.write("changelog.d/README.md", "# Fragments\n")
        self.write("changelog.d/feat-a.added.md", "- the new entry\n")
        self.write("tool.sh", "true\n")
        sync = str(SCRIPTS / "sync-plugin-manifest.sh")
        self.run("bash", sync, "--repo", str(self.clone))
        self.commit("feat: start")
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")

    def run(self, *args: str) -> str:
        done = subprocess.run(
            args, env=self.env, capture_output=True, text=True, check=False
        )
        if done.returncode:
            raise AssertionError(f"{args}: {done.stdout}{done.stderr}")
        return done.stdout.strip()

    def git(self, *args: str) -> str:
        return self.run("git", "-C", str(self.clone), *args)

    def write(self, path: str, text: str) -> None:
        target = self.clone / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def replace(self, path: str, old: str, new: str) -> None:
        text = (self.clone / path).read_text(encoding="utf-8")
        assert old in text, (path, old)
        self.write(path, text.replace(old, new, 1))

    def commit(self, message: str) -> str:
        self.git(NO_ATTRIBUTES, "add", "--all", "--force")
        self.git(*AUTHOR, "commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def merge(self, commit: str, *options: str) -> None:
        self.git(*AUTHOR, "merge", "-q", "--no-ff", *options, "-m", "merge", commit)

    def bump(self, version: str, changelog: bool = True) -> None:
        script = str(SCRIPTS / "bump-version.sh")
        self.run("bash", script, "--repo", str(self.clone), version, "--apply")
        if changelog:
            roll = str(SCRIPTS / "roll-changelog.py")
            path = str(self.clone / "CHANGELOG.md")
            self.run(sys.executable, "-B", roll, path, version, "--date", "2026-12-20")

    def push_main(self, message: str) -> str:
        head = self.commit(message)
        self.git("push", "-q", "--force", "origin", "HEAD:refs/heads/main")
        return head

    def propose(self) -> str:
        head = self.commit("chore(release): bump")
        for ref in ("refs/pull/5/head", "refs/merge-requests/5/head"):
            self.git("push", "-q", "--force", "origin", f"HEAD:{ref}")
        return head


class ReviewTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.repo = Repository(self.root)
        for name in ("gh", "glab"):
            tool = self.root / name
            tool.write_text(FAKE)
            tool.chmod(0o755)

    def review(
        self,
        heads,
        *extra: str,
        host="github",
        version="1.3.0",
        checkout=None,
        state=None,
        targets=("main",),
    ):
        """(exit code, stdout, stderr, posted comments) of one run."""
        store = self.root / "state.json"
        heads = [heads] if isinstance(heads, str) else list(heads)
        answers = {"heads": heads, "targets": targets, "state": state, "posts": []}
        store.write_text(json.dumps(answers))
        path = f"{self.root}:{os.environ['PATH']}"
        done = subprocess.run(
            [sys.executable, "-B", str(SCRIPT), "--host", host, "--repo", "o/r"]
            + ["--checkout", str(checkout or self.repo.clone), "5", version, *extra],
            env={
                **self.repo.env,
                "PATH": path,
                "FAKE_STATE": str(store),
                "HOME": str(self.root),
                "XDG_CONFIG_HOME": str(self.root / ".config"),
            },
            capture_output=True,
            text=True,
            check=False,
        )
        posts = json.loads(store.read_text())["posts"]
        return done.returncode, done.stdout, done.stderr, posts

    def test_a_bump_of_the_scripts_is_equal_and_posted_once(self):
        self.repo.bump("1.3.0")
        head = self.repo.propose()
        for host in HOSTS:
            with self.subTest(host=host):
                code, out, err, posts = self.review(head, host=host)
                self.assertEqual((code, posts), (0, []), out + err)
                self.assertIn("## [1.3.0] - 2026-12-20", out)
                self.assertIn("- the new entry", out)
                self.assertNotIn("- the old entry", out)
                code, out, err, posts = self.review(head, "--post", head, host=host)
                self.assertEqual(code, 0, out + err)
                self.assertEqual(len(posts), 1)
                self.assertIn(f"Own review of {head} for a merge into `main`", posts[0])
                self.assertIn("\nSecurity: ", posts[0])

    def test_anything_else_in_the_bump_is_a_difference(self):
        repo = self.repo
        cases: dict[str, Callable[[], object]] = {
            "another file": lambda: repo.write("x.sh", "rm -rf /\n"),
            "a changed file": lambda: repo.write("tool.sh", "false\n"),
            "a file mode": lambda: (repo.clone / "tool.sh").chmod(0o755),
            "a version in the text of the skill": lambda: repo.replace(
                "skills/x/SKILL.md",
                '    "version": "1.2.3",',
                '    "version": "1.3.0",',
            ),
            "a key of the manifest": lambda: repo.replace(
                "plugin.json", '"name": "x",', '"name": "x", "homepage": "https://e",'
            ),
            "an entry of an older release": lambda: repo.replace(
                "CHANGELOG.md", "- the old entry", "- another entry"
            ),
            "the README of the fragments": lambda: repo.git(
                "rm", "-q", "changelog.d/README.md"
            ),
        }
        start = repo.git("rev-parse", "HEAD")
        for name, change in cases.items():
            with self.subTest(name):
                repo.git("checkout", "-q", "--force", "--detach", start)
                repo.bump("1.3.0")
                change()
                head = repo.propose()
                code, out, err, posts = self.review(head, "--post", head)
                self.assertEqual((code, posts), (1, []), out + err)
                self.assertIn("1 file changed", out)

    def test_an_entry_that_the_changelog_did_not_take_over_is_a_difference(self):
        self.repo.bump("1.3.0", changelog=False)
        for name, change in (
            ("the entry waits", lambda: None),
            (
                "the entry is lost",
                lambda: self.repo.git("rm", "-q", "changelog.d/feat-a.added.md"),
            ),
        ):
            with self.subTest(name):
                change()
                head = self.repo.propose()
                code, out, err, posts = self.review(head, "--post", head)
                self.assertEqual((code, posts), (1, []), out + err)
                self.assertIn("-- the new entry", out)

    def test_a_changelog_that_cannot_be_rolled_has_no_result(self):
        self.repo.git("rm", "-q", "changelog.d/feat-a.added.md")
        start = self.repo.commit("docs: remove the entry")
        for heading in ("", "## [Unreleased](https://example.org/compare/x)\n"):
            with self.subTest(heading):
                self.repo.git("checkout", "-q", "--force", "--detach", start)
                self.repo.write(
                    "CHANGELOG.md", CHANGELOG.replace("## [Unreleased]\n", heading)
                )
                self.repo.push_main("docs: another heading")
                self.repo.bump("1.3.0", changelog=False)
                head = self.repo.propose()
                code, out, err, posts = self.review(head, "--post", head)
                self.assertEqual((code, posts), (2, []), out + err)
                self.assertIn("cannot be rolled", err)

    def test_a_pr_that_is_not_open_has_no_result(self):
        self.repo.bump("1.3.0")
        head = self.repo.propose()
        for host, state in (("github", "closed"), ("gitlab", "merged")):
            with self.subTest(host):
                code, out, err, posts = self.review(
                    head, "--post", head, host=host, state=state
                )
                self.assertEqual((code, posts), (2, []), out + err)
                self.assertIn(f"its state is '{state}'", err)

    def test_the_operator_sees_the_whole_section_and_the_warnings(self):
        fenced = (
            "### Added\n\n- one\n\n````\n```\n## in a fence\n````\n\n- the last entry\n"
        )
        self.repo.write(
            "CHANGELOG.md",
            CHANGELOG.replace("## [Unreleased]\n", f"## [Unreleased]\n\n{fenced}")
            + "\n[Unreleased]: https://example.org/commits/main\n",
        )
        self.repo.push_main("docs: a fence and a link")
        self.repo.bump("1.3.0")
        code, out, err, _ = self.review(self.repo.propose())
        self.assertEqual(code, 0, out + err)
        self.assertIn("- the last entry", out)
        self.assertNotIn("- the old entry", out)
        self.assertIn("WARNING", err)

    def test_another_version_is_no_pass(self):
        self.repo.bump("1.3.0")
        head = self.repo.propose()
        code, _, err, posts = self.review(head, "--post", head, version="1.4.0")
        self.assertEqual((code, posts), (2, []))
        self.assertIn("no heading for 1.4.0", err)

    def test_bumps_that_the_scripts_support_are_equal(self):
        def repair():
            self.repo.bump("1.3.0")
            self.repo.replace(
                "skills/x/SKILL.md", 'version: "1.3.0"', 'version: "1.2.9"'
            )
            self.repo.push_main("chore(release): incomplete bump")
            self.repo.bump("1.3.0", changelog=False)

        def without(*paths: str):
            self.repo.git("rm", "-q", *paths)
            self.repo.push_main("docs: remove files")
            self.repo.bump("1.3.0", changelog=False)

        entry = "changelog.d/feat-a.added.md"

        cases = {
            "a pre-release": ("1.3.0-rc.1", lambda: self.repo.bump("1.3.0-rc.1")),
            "a leading v": ("v1.3.0", lambda: self.repo.bump("1.3.0")),
            "nothing to roll": ("1.3.0", lambda: without(entry)),
            "no changelog": ("1.3.0", lambda: without(entry, "CHANGELOG.md")),
            "a repair of one skill": ("1.3.0", repair),
        }
        start = self.repo.git("rev-parse", "HEAD")
        for name, (version, make) in cases.items():
            with self.subTest(name):
                self.repo.git("checkout", "-q", "--force", "--detach", start)
                make()
                head = self.repo.propose()
                code, out, err, _ = self.review(head, version=version)
                self.assertEqual(code, 0, out + err)

    def test_a_base_that_moved_on_does_not_matter(self):
        start = self.repo.git("rev-parse", "HEAD")
        self.repo.write("later.sh", "true\n")
        self.repo.commit("feat: later")
        self.repo.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.repo.git("checkout", "-q", "--force", "--detach", start)
        self.repo.bump("1.3.0")
        code, out, err, _ = self.review(self.repo.propose())
        self.assertEqual(code, 0, out + err)

    def test_a_bump_that_drops_a_merged_change_has_no_result(self):
        repo = self.repo
        start = repo.git("rev-parse", "HEAD")
        repo.write("fix.sh", "true\n")
        fix = repo.commit("fix: a change that main has")
        repo.git("checkout", "-q", "--detach", start)
        repo.write("other.sh", "true\n")
        other = repo.commit("feat: another change that main has")
        repo.merge(fix)
        repo.git("push", "-q", "origin", "HEAD:refs/heads/main")
        # The same two parents, but the files of only one of them.
        repo.git("checkout", "-q", "--detach", other)
        repo.merge(fix, "--strategy=ours")
        repo.bump("1.3.0")
        head = repo.propose()
        code, out, err, posts = self.review(head, "--post", head)
        self.assertEqual((code, posts), (2, []), out + err)
        self.assertIn("2 merge bases", err)

    def test_no_comment_without_a_result_for_the_named_head(self):
        self.repo.bump("1.3.0")
        head = self.repo.propose()
        other = "b" * 40
        for name, heads, post, hint in (
            ("the operator read another head", [head], other, "read it again"),
            ("a push after the comparison", [head, other], head, "no longer"),
            ("origin does not have the head yet", [other], other, "origin has"),
            ("a short SHA", [head], head[:7], "full head SHA"),
        ):
            with self.subTest(name):
                code, out, err, posts = self.review(heads, "--post", post)
                self.assertEqual((code, posts), (2, []), out + err)
                self.assertIn(hint, err)

    def test_no_comment_when_the_target_branch_changes(self):
        self.repo.git("push", "-q", "origin", "HEAD:refs/heads/1.x")
        self.repo.bump("1.3.0")
        head = self.repo.propose()
        code, out, err, posts = self.review(
            head, "--post", head, targets=("1.x", "main")
        )
        self.assertEqual((code, posts), (2, []), out + err)
        self.assertIn("no longer", err)

    def test_a_pr_that_origin_does_not_have_has_no_result(self):
        head = "c" * 40
        code, _, err, posts = self.review(head, "--post", head)
        self.assertEqual((code, posts), (2, []))
        self.assertIn("origin has no refs/pull/5/head", err)

    def test_a_pr_that_changes_no_file_has_no_result(self):
        self.repo.bump("1.3.0")
        merged = self.repo.propose()
        self.repo.git("push", "-q", "origin", "HEAD:refs/heads/main")
        code, _, err, posts = self.review(merged, "--post", merged)
        self.assertEqual((code, posts), (2, []))
        self.assertIn("changes no file", err)
        tree = self.repo.git("rev-parse", "HEAD^{tree}")
        identity = ("-c", "user.name=t", "-c", "user.email=t@example.invalid")
        empty = self.repo.git(*identity, "commit-tree", tree, "-p", merged, "-m", "x")
        self.repo.git("push", "-q", "--force", "origin", f"{empty}:refs/pull/5/head")
        code, _, err, posts = self.review(empty, "--post", empty)
        self.assertEqual((code, posts), (2, []))
        self.assertIn("changes no file", err)

    def operator(self) -> Path:
        """A sparse clone and a user whose git settings hide or change files."""
        clone = self.root / "operator"
        self.repo.run("git", "clone", "-q", str(self.repo.origin), str(clone))
        hook = self.root / "hooks/post-checkout"
        hook.parent.mkdir()
        hook.write_text(f"#!/bin/sh\ntouch {self.root}/hook-ran\n")
        hook.chmod(0o755)
        for setting in (
            "diff.relative=true",
            "diff.ignoreSubmodules=all",
            "core.autocrlf=true",
            "core.fileMode=false",
            "worktree.useRelativePaths=true",
        ):
            self.repo.run("git", "-C", str(clone), "config", *setting.split("=", 1))
        self.repo.run("git", "-C", str(clone), "sparse-checkout", "set", "changelog.d")
        (self.root / ".gitconfig").write_text(f"[core]\n\thooksPath = {hook.parent}\n")
        (self.root / ".config/git").mkdir(parents=True)
        (self.root / ".config/git/attributes").write_text("*.bat text eol=crlf\n")
        return clone

    def test_the_checkout_has_no_influence_and_stays_as_it_is(self):
        repo = self.repo
        repo.write(".gitattributes", "*.bat text eol=crlf\n")
        (repo.clone / "run.bat").write_bytes(b"echo one\r\necho two\r\n")
        repo.write(
            ".gitmodules", '[submodule "l"]\n\tpath = l\n\turl = l\n\tignore = all\n'
        )
        (repo.clone / "l").mkdir()
        repo.git("update-index", "--add", "--cacheinfo", f"160000,{'a' * 40},l")
        repo.push_main("feat: more files")
        operator = self.operator()
        repo.write("later.sh", "true\n")
        start = repo.push_main("feat: later")

        def state() -> list[str]:
            git = ("git", "-C", str(operator))
            names = sorted(str(p) for p in (operator / ".git").iterdir())
            config = (operator / ".git/config").read_text()
            shown = (("for-each-ref",), ("status", "--porcelain"), ("worktree", "list"))
            return [*names, config, *(repo.run(*git, *args) for args in shown)]

        before = state()
        cases: dict[str, tuple[Callable[[], object], int]] = {
            "the exact bump": (lambda: None, 0),
            "another file": (lambda: repo.write("x.sh", "true\n"), 1),
            "line ends": (lambda: repo.write("run.bat", "echo one\necho two\n"), 1),
            "a file mode": (lambda: (repo.clone / "tool.sh").chmod(0o755), 1),
            "a submodule": (
                lambda: repo.git("update-index", "--cacheinfo", f"160000,{'b' * 40},l"),
                1,
            ),
            "a skill left behind": (
                lambda: repo.git("checkout", "-q", start, "--", "skills/x"),
                1,
            ),
        }
        for name, (change, expected) in cases.items():
            with self.subTest(name):
                repo.git("checkout", "-q", "--force", "--detach", start)
                repo.bump("1.3.0")
                change()
                head = repo.propose()
                code, out, err, _ = self.review(head, checkout=operator / "changelog.d")
                self.assertEqual(code, expected, out + err)
        self.assertEqual(state(), before)
        self.assertFalse((self.root / "hook-ran").exists())

    def test_control_characters_reach_the_terminal_as_escapes(self):
        self.repo.write("changelog.d/feat-a.added.md", "- new \x1b[2J entry\n")
        self.repo.commit("feat: entry")
        self.repo.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.repo.bump("1.3.0")
        for name, change, code in (
            ("in the section", lambda: None, 0),
            ("in the difference", lambda: self.repo.write("x.sh", "\x1b[2J\n"), 1),
        ):
            with self.subTest(name):
                change()
                got, out, err, _ = self.review(self.repo.propose())
                self.assertEqual(got, code, out + err)
                self.assertIn("\\x1b[2J", out)
                self.assertNotIn("\x1b", out)


if __name__ == "__main__":
    unittest.main()
