#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
"""Every lock file Renovate refreshes without a waiting time limits its own age.

renovate.json exempts the pip-compile refresh from minimumReleaseAge, because
Renovate reads no release date for it and would hold the pull request forever.
That is safe only while uv itself leaves out younger versions, which the
command in the header of each file has to say.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    config = json.loads((REPO_ROOT / "renovate.json").read_text(encoding="utf-8"))
    patterns = [p.strip("/") for p in config["pip-compile"]["managerFilePatterns"]]
    locks = [
        path
        for path in sorted((REPO_ROOT / ".github/requirements").iterdir())
        if any(re.search(p, path.relative_to(REPO_ROOT).as_posix()) for p in patterns)
    ]
    failures = [
        f"{path.name}: the header has no --exclude-newer=P3D"
        for path in locks
        if " --exclude-newer=P3D "
        not in path.read_text(encoding="utf-8").splitlines()[1]
    ]
    if len(locks) < 2:
        failures.append(f"expected at least 2 lock files, found {len(locks)}")
    exempt = [
        (rule.get("matchManagers"), rule.get("matchUpdateTypes"))
        for rule in config["packageRules"]
        if rule.get("minimumReleaseAge", "unset") is None
    ]
    if exempt != [(["pip-compile"], ["lockFileMaintenance"])]:
        failures.append(f"only the pip-compile refresh may be exempt, found {exempt}")
    for failure in failures:
        print(f"FAIL {failure}")
    if not failures:
        print(f"lock-minimum-age: {len(locks)} lock files checked")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
