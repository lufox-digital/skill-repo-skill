<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Architecture

## Overview

skill-repo-skill defines the standard structure for all Lufox skill repositories. It provides reusable CI workflows, validation tooling, migration scripts, and templates consumed by 29+ skill repos.

## Components

### Skill Definition

`skills/skill-repo/SKILL.md` contains the AI skill instructions for creating and maintaining skill repositories.

### Reusable CI Workflows

Located in `.github/workflows/`, these are called by other skill repos via `uses: lufox-digital/skill-repo-skill/.github/workflows/<name>.yml@main`:

- **`validate.yml`** -- Main validation pipeline. Runs structure checks, frontmatter validation, licensing, metadata consistency, markdown/YAML lint, the composer.json schema (`composer validate`), ShellCheck, Python lint (ruff check, ruff format, ty check), checkpoint schema validation, and the command allowlist of the assessment runner (`validate-checkpoints.sh` of automated-assessment-skill at `main`): a `type: command` checkpoint that the runner would refuse fails the job. For a pull request that changes `.claude-plugin/plugin.json` or `hooks/hooks.json`, it also runs `claude plugin validate --strict` of the newest Claude Code release.
- **`release.yml`** -- Triggered on `v*` tags. Validates tag matches `plugin.json` version, packages each skill standalone and full plugin with checksums. Fails when a skill's `SKILL.md` references a path the archive does not carry.
- **`pr-quality.yml`** -- PR quality gates (auto-approve coordination, etc.).
- **`harness-verify.yml`** -- Verifies AGENTS.md / harness consistency.
- **`eval-validate.yml`** -- Validates skill evaluation files. On a pull request it also resolves the base branch's copy of the `evals.json` and requires `samples` on every eval that is new or whose assertions changed (retro-skill#92); untouched evals and push builds are unaffected.
- **`validate-agents.yml`** -- Validates `AGENTS.md` content.
- **`dependency-audit.yml`** -- Composer audit, SAST, dependency review.
- **`npm-pack-smoke.yml`** -- Verifies the npm tarball ships the right files.
- **`ci-python.yml`** -- Reusable Python lint/test pipeline.
- **`tests.yml`** -- Runs a skill repo's own suite under `tests/` and `skills/*/scripts/tests/`: shell, Python, and PHP (PHP toolchain and `composer install` only when the PHP glob matches). Reports whether a repo shipping scripts (`skills/*/scripts/`, a root `scripts/`, `skills/*/checker/`) ran any test at all; fatal only when the caller sets `require_tests`. The three legs run with `TMPDIR` inside a scratch repository that has an `origin`, and with one `GIT_CONFIG_COUNT` entry, so a test that expects no repository around its temporary directory, or no inherited `GIT_CONFIG_COUNT`, fails in CI.
- **`rector-template.yml`** -- Runs the Rector config template that a skill ships (input `template`) with the newest Rector, in a test project made for the run (`scripts/check-rector-template.sh`). It fails when Rector ends with an exit code other than 0 or 2, or reports an error, an undefined constant or a deprecated set. The caller runs it on a schedule, because a Rector release changes nothing in the calling repository; inputs `target`, `packages` and `php-version` adapt the project.

The jobs of `tests.yml`, `validate.yml` and `eval-validate.yml` skip on a push by `github-merge-queue[bot]`, because the `merge_group` run tested the same commit. In a repository with a merge queue, a caller that runs on `push` therefore needs `merge_group` as well; every other push runs the jobs.

Auto-merge for Dependabot/Renovate PRs is delegated to `lufox-digital/.github/.github/workflows/auto-merge-deps.yml@main` via the local caller `auto-merge-deps.yml` (template-managed); it is **not** hosted in this repo.

#### Caller workflow pattern

Each consuming skill repo needs a thin caller workflow. Example for validation:

```yaml
# .github/workflows/validate.yml
name: Validate
on:
  push:
    branches: [main]
  pull_request:
  merge_group:
jobs:
  validate:
    uses: lufox-digital/skill-repo-skill/.github/workflows/validate.yml@main
```

Example for auto-merge:

```yaml
# .github/workflows/auto-merge-deps.yml
name: Auto-merge dependency PRs
on:
  pull_request_target:
permissions: {}
jobs:
  auto-merge:
    uses: lufox-digital/.github/.github/workflows/auto-merge-deps.yml@main
    permissions:
      contents: write
      pull-requests: write
```

### Validation Scripts

- `skills/skill-repo/scripts/validate-agent-evidence.py` -- Validates hash-bound ATIF/Claude run evidence within the working directory; separates skill routing, recorded tool execution, and independent outcomes. Contract: `skills/skill-repo/references/agent-evidence.md`; regressions: `tests/agent-evidence.py`.
- `skills/skill-repo/scripts/validate-skill.sh` -- Core validation: SKILL.md structure, frontmatter, licensing (split model), composer.json/plugin.json metadata consistency.
- `skills/skill-repo/scripts/check-before-push.sh` -- Validator, markdownlint, ruff and ty on the files of a checkout before a push, in their newest versions; `validate.yml` does the same for ruff and ty. It downloads the tools and changes no file of the checkout.
- `skills/skill-repo/scripts/migrate-licensing.sh` -- Migrates repos from single LICENSE to split licensing (LICENSE-MIT + LICENSE-CC-BY-SA-4.0).

#### What `validate-skill.sh` checks

`validate-skill.sh` checks:

- SKILL.md exists (root or `skills/*/SKILL.md`), has valid frontmatter, name format, description prefix, body line count (error above 500 lines, warning above 300)
- Markdown files that an agent reads besides `SKILL.md` (listed in the item on agent-run Python scripts, without `commands/`) and those under a skill's `templates/`, except files named `SKILL.md`: a **warning** when a file uses `${CLAUDE_SKILL_DIR}` before a note with the words `Base directory for this skill` (`repository-quality-rules.md`, section "Platzhalter in Referenzdateien")
- Required files: `README.md`, `LICENSE-MIT`, `LICENSE-CC-BY-SA-4.0`, `.gitignore`; with `LICENSE_MODEL=declared` or `--license-model=declared` (internal repositories; the argument is for the pre-commit hook, `args: [--license-model=declared]`) any licence file (`LICENSE*`, `LICENCE*`, `COPYING*`) instead of the two split files (none at all is a warning), and composer.json may declare any licence
- No stale `LICENSE` file alongside `LICENSE-MIT`
- A release path: `.github/workflows/release.yml` on GitHub; on GitLab, a `.gitlab-ci.yml` whose tag pipeline creates the Release: through the `claude-code-skill` CI component, the `ci-components/release` component or a job with `release:tag_name` (no `release.yml` there)
- No `composer.lock` committed
- Agent-run Python scripts: an error for a documented start that lets uv execute a `.venv` interpreter of the session's directory (a plain `uv run` or a direct start of a shipped `.py` in `SKILL.md`, every other Markdown file of the skill except `evals/`, `tests/`, `templates/` and its developer files, `commands/`, and `agents/`, `assets/`, `reference/`, `references/` and `workflows/` of the plugin root) and for a `Bash(uv run …)`, `Bash(uv:*)` or `Bash(uv *)` grant in `allowed-tools` of a skill with `scripts/`; the accepted forms are in `skills/skill-repo/references/repository-quality-rules.md`, section "Python-Skripte"
- `third-party-copies.json` (when present): directories with unmodified third-party texts. The findings on documented Python starts and on the placeholder note in their Markdown files do not count, and the output names each directory after `EXEMPT:`; a declaration that is incomplete, names a whole skill, a whole `references/` directory or a directory below the root `agents/` or `commands/`, covers a `SKILL.md` or a link, or is reached through a link elsewhere (except a hidden link such as `.claude/skills` to `skills/` or `.claude/skills/<name>` to `skills/<name>`) is an error, an entry that leaves out no finding a **warning** (`repository-quality-rules.md`, section "Unveränderte Kopien fremder Texte")
- No Python bytecode committed (`*.pyc`, `*.pyo`, anything under a `__pycache__/` directory) — a **warning**, read from the git index, so an untracked cache on disk is no finding
- `composer.json`: type, license SPDX, name matches repo, skill plugin dependency, skill path exists
- `package.json` (when present): an error when the placeholder version `0.0.0-source` lacks the boolean `"private": true`; a `package.json` that does not parse is a **warning**
- `plugin.json`: name matches SKILL.md, skills is array, paths exist, `author.url` is `https://www.lufox.de` (or `https://www.netresearch.de` while the fleet is renamed)
- `README.md`: a **warning** without a company reference (`Lufox`, or `Netresearch` while the fleet is renamed); **warnings** (errors with `STRICT_README=1`, or `true`/`yes`) if required level-2 sections from `skills/skill-repo/references/readme-template.md` are missing (`What this skill solves`, `Why this is a skill (model delta)`, `Use when`, `Expected outputs`, `Context requirements`, `Example prompts`, `Related skills`, `Installation`, `Contributing`, `License`); a **warning** for a static `img.shields.io/badge/version-` badge, which no release step updates (the live form is `img.shields.io/github/v/release/lufox-digital/<repo>?sort=semver`)
- `checkpoints.yaml` presence in the skill directory — **warning** only, never fails; suppress by adding a line `Checkpoints: none (justified — <reason>)` to `SKILL.md` or `README.md` for skills that are not suitable per the add-checkpoints skill's suitability criteria (e.g. purely conceptual skills)

### Release Tooling

- `skills/skill-repo/scripts/bump-version.sh` / `check-version-parity.sh` / `sync-plugin-manifest.sh` -- Single-repo version surfaces: bump, parity check, manifest projection.
- `skills/skill-repo/scripts/roll-changelog.py` -- Shape-aware CHANGELOG rollover (all six fleet heading shapes, fence-aware, fails on a no-op roll).
- `skills/skill-repo/scripts/fleet-release-github.sh` -- Fleet release driver for the public GitHub org; shared host-neutral engine in `fleet-release-common.sh` (private-host fleets vendor the engine and ship their own driver in their own infrastructure), the fleet is discovered from the org at survey time, with exceptions in `fleet-exclude-github.txt`. Flow and guarantees: `skills/skill-repo/references/release-discipline.md`.
- `skills/skill-repo/scripts/review-bump-pr.py` -- Repeats a bump on the commit it started from and compares all files with the head of the PR or MR. On request it posts the result as a comment with the head SHA.

### Templates

`skills/skill-repo/templates/` provides starter files for bootstrapping new skill repos (README, licenses, workflows, composer.json).

### Git Hooks

The local hooks are those in `.pre-commit-config.yaml`; `.envrc` installs them for direnv users. The hooks this repository offers to others (`.pre-commit-hooks.yaml`) start `scripts/run-hook.sh`, which runs the check script from `main` and falls back to the copy of the pinned `rev` when it cannot load it. Consumers therefore need no pull request per release. A release that changes a hook definition in `.pre-commit-hooks.yaml` (not only a comment) or `scripts/run-hook.sh` is the exception: raise `allowedVersions` for this package in lufox-digital/renovate-config after it, because Renovate offers no other version, and update repositories without that preset by hand. A release tag that differs from the version in `plugin.json` is caught by the release workflow, which stops before building or publishing.

## Data Flow

```
Consuming skill repo
  -> calls validate.yml (reusable workflow)
    -> sparse-checks out validation tools from this repo
    -> runs validate-skill.sh against the calling repo
    -> runs markdown lint, YAML lint, ShellCheck, ruff, ty
    -> reports results as CI annotations
```

## Licensing Model

All public skill repos use split licensing. Internal repositories (GitLab, visibility `internal` or `private`) keep the licence their author chose; the GitLab CI component runs the validator with `LICENSE_MODEL=declared` there.
- Code (scripts, workflows, configs) -> MIT
- Content (skill definitions, docs, references) -> CC-BY-SA-4.0
- SPDX expression: `(MIT AND CC-BY-SA-4.0)`
