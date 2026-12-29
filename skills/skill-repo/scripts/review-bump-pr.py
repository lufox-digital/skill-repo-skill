#!/usr/bin/env -S uv run --script
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""review-bump-pr.py — repeat a release bump and compare it with the PR or MR.

Usage:
    review-bump-pr.py --host github|gitlab --repo OWNER/REPO [--checkout DIR]
                      NUMBER VERSION [--post SHA]

Fetches the head of the bump PR or MR, repeats the bump on the commit it started
from (bump-version.sh, and roll-changelog.py when the changelog changes or has
entries to roll) in a temporary repository, and compares all files, modes included.
When the two trees are equal, the PR holds what the two scripts write and nothing
else. The checkout only gets the fetched objects; its files, refs and settings stay.

It prints the new changelog section, because no script can read it for you: read it,
then run the same command with --post and the head SHA that the first run printed.
--post writes the result as a comment that names this SHA. It writes nothing when the
head is another one by then. A push in the moment of the write stays possible: the
comment then still names the SHA that was compared.

A difference is no proof of an error. A bump with an edited changelog, with a seeded
entry (a first stable release), or made with another version of the two scripts
differs too. Read the printed difference and review such a PR by hand.

DIR is a full checkout or bare clone of the repository (default: the current directory).
Needs git 2.41 or later, jq, and gh or glab, logged in. For GitLab, GITLAB_HOST names the instance.

Exit codes: 0 = equal, 1 = different, 2 = no result: a usage error, a PR that is not
open, or something could not be read, repeated or commented.
"""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
CHANGELOG = "CHANGELOG.md"
SECONDS = 120
# Set by git for its hooks; they would point every call at that repository.
HOOK_VARIABLES = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")
# The object name of a tree without files, which git knows without storing it.
EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"


class ReviewError(Exception):
    """A step of the review could not be done, so there is no result."""


def run(*args: str, env: dict[str, str] | None = None) -> str:
    """The standard output of a command that has to succeed."""
    name = " ".join(args[:3])
    if env is None:
        env = {k: v for k, v in os.environ.items() if k not in HOOK_VARIABLES}
    try:
        done = subprocess.run(
            args,
            env=env,
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            check=False,
            timeout=SECONDS,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ReviewError(f"{name}: {exc}") from exc
    if done.returncode != 0:
        raise ReviewError(f"{name}: {(done.stderr or done.stdout).strip()[:500]}")
    return done.stdout


def git(directory: Path, *args: str) -> str:
    return run("git", "-C", str(directory), *args)


class Scratch:
    """A temporary repository that reads the objects of the checkout.

    It takes no setting from the user, the system or the checkout, and it reads no
    .gitattributes: line endings, filters, sparse files, hooks and diff settings would
    change what is compared.
    """

    def __init__(self, tree: Path, checkout: Path):
        common = git(
            checkout, "rev-parse", "--path-format=absolute", "--git-common-dir"
        )
        kept = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.tree = tree
        self.env = {
            **kept,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_ATTR_NOSYSTEM": "1",
        }
        run("git", "init", "--quiet", str(tree), env=self.env)
        alternates = tree / ".git/objects/info/alternates"
        alternates.write_text(f"{common.strip()}/objects\n", encoding="utf-8")

    def git(self, *args: str) -> str:
        options = (f"--attr-source={EMPTY_TREE}", "-c", "core.attributesFile=/dev/null")
        return run("git", "-C", str(self.tree), *options, *args, env=self.env)


def require_open(state: str) -> None:
    if state not in ("open", "opened"):
        raise ReviewError(f"the PR is not open, its state is {state!r}")


class GitHub:
    ref = "refs/pull/{}/head"

    def __init__(self, repo: str, number: int):
        self.pr = f"repos/{repo}/pulls/{number}"
        self.comments = f"repos/{repo}/issues/{number}/comments"

    def head_and_base(self) -> tuple[str, str]:
        pr = json.loads(run("gh", "api", self.pr))
        require_open(pr["state"])
        return pr["head"]["sha"], pr["base"]["ref"]

    def comment(self, body: str) -> str:
        done = run("gh", "api", self.comments, "-f", f"body={body}")
        return json.loads(done)["html_url"]


class GitLab:
    ref = "refs/merge-requests/{}/head"

    def __init__(self, repo: str, number: int):
        project = urllib.parse.quote(repo, safe="")
        self.mr = f"projects/{project}/merge_requests/{number}"

    def head_and_base(self) -> tuple[str, str]:
        mr = json.loads(run("glab", "api", self.mr))
        require_open(mr["state"])
        return mr["sha"], mr["target_branch"]

    def comment(self, body: str) -> str:
        done = run(
            "glab", "api", "--method", "POST", f"{self.mr}/notes", "-f", f"body={body}"
        )
        return f"note {json.loads(done)['id']}"


def fetch(checkout: Path, ref: str) -> str:
    """The commit that origin has at `ref`; no ref of the checkout changes."""
    listed = git(checkout, "ls-remote", "origin", ref).splitlines()
    commits = {name: commit for commit, name in (line.split("\t") for line in listed)}
    if ref not in commits:
        raise ReviewError(f"origin has no {ref}")
    quiet = ("--quiet", "--no-tags", "--no-recurse-submodules", "--no-auto-maintenance")
    git(checkout, "fetch", *quiet, "--refmap=", "--no-write-fetch-head", "origin", ref)
    return commits[ref]


def release_heading(text: str, version: str) -> re.Match | None:
    """The changelog heading of `version`, in any of the forms of the fleet."""
    return re.search(
        rf"(?m)^## \\?\[?v?{re.escape(version)}(?![0-9A-Za-z.+-]).*$", text
    )


def release_section(text: str, heading: re.Match) -> str:
    """The lines from `heading` up to the next heading outside of a code fence."""
    lines = text[heading.start() :].splitlines()
    fence = ""
    for number, line in enumerate(lines):
        if mark := re.match(r"\s*(`{3,}|~{3,})", line):
            fence = "" if fence and mark[1].startswith(fence) else fence or mark[1]
        elif number and not fence and line.startswith("## "):
            lines = lines[:number]
            break
    return "\n".join(lines).rstrip()


def repeat_bump(scratch: Scratch, version: str, changelog: str | None) -> None:
    """Write the bump; `changelog` is that of the PR when the PR changes it."""
    script = str(SCRIPTS / "bump-version.sh")
    tree = str(scratch.tree)
    run("bash", script, "--repo", tree, version, "--apply", env=scratch.env)
    path = scratch.tree / CHANGELOG
    if not path.exists():
        return
    roll = (sys.executable, "-I", str(SCRIPTS / "roll-changelog.py"), str(path))
    options: list[str] = []
    if changelog is None:
        state = run(*roll, "--check-unreleased", env=scratch.env).strip()
        if state == "empty":
            return
        # With entries that wait, the roll was forgotten and has to show up.
        if state != "has-content":
            raise ReviewError(f"{CHANGELOG} cannot be rolled, its state is {state!r}")
    else:
        heading = release_heading(changelog, version)
        if heading is None:
            raise ReviewError(f"{CHANGELOG} changes, but has no heading for {version}")
        date = re.search(r"\d{4}-\d{2}-\d{2}", heading[0].partition(version)[2])
        options = ["--date", date[0]] if date else []
    for line in run(*roll, version, *options, env=scratch.env).splitlines():
        if line.startswith("WARNING"):
            print(visible(line), file=sys.stderr)


def compare(checkout: Path, base: str, head: str, version: str) -> tuple[str, str]:
    """(what differs, the new changelog section); the first is empty when equal."""
    starts = git(checkout, "merge-base", "--all", base, head).split()
    if len(starts) != 1:
        # Compared with one of them, a PR could drop what another one brought.
        raise ReviewError(f"the PR has {len(starts)} merge bases, so review it by hand")
    start = starts[0]
    with tempfile.TemporaryDirectory() as directory:
        scratch = Scratch(Path(directory, "bump"), checkout)
        before = scratch.git("rev-parse", f"{start}^{{tree}}").strip()
        proposed = scratch.git("rev-parse", f"{head}^{{tree}}").strip()
        if before == proposed:
            raise ReviewError("the PR changes no file: it is merged or empty")
        names = scratch.git(
            "diff", "--no-renames", "--name-only", "-z", before, proposed
        )
        changelog = None
        if CHANGELOG in names.split("\0"):
            changelog = scratch.git("show", f"{proposed}:{CHANGELOG}")
        scratch.git("checkout", "--quiet", "--detach", start)
        repeat_bump(scratch, version, changelog)
        scratch.git("add", "--all")
        repeated = scratch.git("write-tree").strip()
        difference = ""
        if repeated != proposed:
            options = ("--no-renames", "--stat=200", "--patch", repeated, proposed)
            difference = scratch.git("diff", *options) or "The trees differ."
    section = ""
    if changelog and (heading := release_heading(changelog, version)):
        section = release_section(changelog, heading)
    return difference, section


def visible(text: str) -> str:
    """The text with each control character except the line feed as an escape."""
    return "".join(c if c.isprintable() or c == "\n" else ascii(c)[1:-1] for c in text)


def comment_text(head: str, target: str, version: str, section: str) -> str:
    """The comment for a PR that equals the repeated bump."""
    scripts = (
        "`bump-version.sh` and `roll-changelog.py`" if section else "`bump-version.sh`"
    )
    return (
        f"Own review of {head} for a merge into `{target}`: I repeated the bump to "
        f"{version} with {scripts} on the commit it started from. All files at this commit are equal, modes included. No "
        "findings.\n\n"
        "Security: at this commit, the files hold what these scripts write and nothing "
        "else: version numbers, metadata that `.claude-plugin/plugin.json` takes from "
        "`plugin.json` and, where the changelog changes, its release section and link "
        "definitions. Changelog fragments that the section took over are deleted. "
        "Files that an earlier commit of the branch adds and a later one removes were "
        "not looked at."
    )


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--host", choices=("github", "gitlab"), required=True)
    parser.add_argument("--repo", required=True, metavar="OWNER/REPO")
    parser.add_argument("--checkout", type=Path, default=Path(), metavar="DIR")
    parser.add_argument("number", type=int)
    parser.add_argument("version", help="the version that the bump sets")
    parser.add_argument(
        "--post",
        metavar="SHA",
        help="write the comment, for the full head SHA that the run before printed",
    )
    args = parser.parse_args()
    version = args.version.removeprefix("v")
    if args.post is not None and not re.fullmatch(r"[0-9a-f]{40,64}", args.post):
        parser.error("--post needs the full head SHA that the run before printed")
    forge = {"github": GitHub, "gitlab": GitLab}[args.host](args.repo, args.number)
    try:
        head, target = forge.head_and_base()
        if args.post not in (None, head):
            raise ReviewError(f"the head is {head}, not {args.post}: read it again")
        base = fetch(args.checkout, f"refs/heads/{target}")
        fetched = fetch(args.checkout, forge.ref.format(args.number))
        if fetched != head:
            raise ReviewError(
                f"origin has {fetched} for this PR, {args.host} says {head}"
            )
        difference, section = compare(args.checkout, base, head, version)
        print(visible(f"{args.repo} {args.number} at {head} into {target}"))
        if difference:
            print("DIFFERENT from the repeated bump (- repeated, + in the PR):")
            print(visible(difference))
            return 1
        print(visible(section) or f"{CHANGELOG} does not change.")
        text = comment_text(head, target, version, section)
        print(f"\n{text}")
        if args.post:
            if forge.head_and_base() != (head, target):
                raise ReviewError(
                    f"it is no longer {head} into {target}: read it again"
                )
            print(f"\nposted: {forge.comment(text)}")
    except (ReviewError, KeyError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
