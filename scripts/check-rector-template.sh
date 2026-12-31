#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# check-rector-template.sh — run a shipped Rector config template with the
# newest Rector, in a small project made for the run.
#
# Usage: check-rector-template.sh TEMPLATE [PLACE] [PACKAGES]
#
#   TEMPLATE  the rector.php to check
#   PLACE     its path in the test project (default: rector.php)
#   PACKAGES  Composer packages, separated by spaces, installed without a
#             version limit (default: "rector/rector ssch/typo3-rector")
#
# Needs PHP 8.2 or newer, Composer and network access.
# Exit codes: 0 = the template runs, 1 = it does not, 2 = wrong call.

set -euo pipefail

if [[ $# -lt 1 || $# -gt 3 ]]; then
    echo "Usage: check-rector-template.sh TEMPLATE [PLACE] [PACKAGES]" >&2
    exit 2
fi
template="$1"
place="${2:-rector.php}"
read -ra packages <<<"${3:-rector/rector ssch/typo3-rector}"

if [[ ! -f "$template" ]]; then
    echo "ERROR: template not found: $template" >&2
    exit 2
fi
template="$(realpath "$template")"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# Rector keeps its cache in the temporary directory of the system.
mkdir "$work/tmp" "$work/project"
export TMPDIR="$work/tmp"
cd "$work/project"

mkdir Classes src Configuration Tests
cat >composer.json <<'EOF'
{
    "name": "example/rector-template-test",
    "type": "typo3-cms-extension",
    "require": {"php": "^8.2"},
    "autoload": {
        "psr-4": {"Example\\Extension\\": "Classes/", "Example\\Library\\": "src/"}
    },
    "autoload-dev": {
        "psr-4": {"Example\\Extension\\Tests\\": "Tests/"}
    }
}
EOF
example_class() { # example_class NAMESPACE
    cat <<EOF
<?php

declare(strict_types=1);

namespace $1;

final class Example
{
    public function greet(string \$name): string
    {
        return 'Hello ' . \$name;
    }
}
EOF
}
example_class 'Example\Extension' >Classes/Example.php
example_class 'Example\Library' >src/Example.php
cat >Tests/ExampleTest.php <<'EOF'
<?php

declare(strict_types=1);

namespace Example\Extension\Tests;

use Example\Extension\Example;
use PHPUnit\Framework\TestCase;

final class ExampleTest extends TestCase
{
    public function testGreet(): void
    {
        self::assertSame('Hello World', (new Example())->greet('World'));
    }
}
EOF
cat >Configuration/Icons.php <<'EOF'
<?php

declare(strict_types=1);

return [];
EOF
cat >ext_emconf.php <<'EOF'
<?php

$EM_CONF[$_EXTKEY] = [
    'title' => 'Example',
    'category' => 'misc',
    'state' => 'stable',
    'version' => '1.0.0',
    'constraints' => [
        'depends' => ['typo3' => '12.4.0-13.4.99'],
        'conflicts' => [],
        'suggests' => [],
    ],
];
EOF
cat >ext_localconf.php <<'EOF'
<?php

declare(strict_types=1);

defined('TYPO3') or die();
EOF
cat >phpstan.neon <<'EOF'
parameters:
    level: 5
EOF

if ! composer require --dev --no-interaction --no-progress --no-plugins --no-scripts -- "${packages[@]}"; then
    echo "BAD: Composer could not install ${packages[*]}" >&2
    exit 1
fi
echo "=== Installed versions ==="
composer show --direct --no-interaction --no-plugins

mkdir -p "$(dirname "$place")"
cp "$template" "$place"

echo "=== rector process --config $place --dry-run ==="
output="$work/output"
status=0
vendor/bin/rector process --config "$place" --dry-run --no-progress-bar >"$output" 2>&1 || status=$?
cat "$output"

reasons=()
# 0 = SUCCESS, 1 = FAILURE, 2 = CHANGED_CODE: with --dry-run, 2 says that Rector
# proposes changes. Read in rector/rector 2.9.8, src/Console/ExitCode.php and
# ProcessCommand::resolveReturnCode() in src/Console/Command/ProcessCommand.php.
if [[ "$status" -ne 0 && "$status" -ne 2 ]]; then
    reasons+=("exit code $status")
fi
for text in '[ERROR]' 'Undefined constant'; do
    if grep -qF -- "$text" "$output"; then
        reasons+=("the output holds \"$text\"")
    fi
done
# Rector warns about a deprecated set and exits with 0 or 2. The texts are in
# rector/rector 2.9.8:
#   src/Console/Notifier.php
#     The per-version PHP set "…" is deprecated and no longer contains any rules.
#     The "LevelSetList::UP_TO_PHP_*" sets are deprecated and no longer contain any rules.
#     The "naming" prepared set is deprecated, as it often causes …
#   src/Reporting/DeprecatedRulesReporter.php (arguments that switch a set on)
#     The "->withPreparedSets(…: true)" argument is deprecated and no longer applied.
#     The same for withAttributesSets() and withComposerBased().
if grep -qE '\[WARNING\] The .*(set( "[^"]*")? is|sets are|argument is) deprecated' "$output"; then
    reasons+=("Rector warns that a set is deprecated")
fi

if [[ ${#reasons[@]} -gt 0 ]]; then
    printf 'BAD: %s\n' "${reasons[@]}"
    exit 1
fi
echo "GOOD: the template runs (exit code $status)"
