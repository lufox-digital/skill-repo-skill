<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Repository Quality Rules (skill repositories)

## Contents

- Lizenz (Lufox Split-Modell)
- Mindestbestandteile eines Skill-Repos
- Scripts-first (mechanisch prüfbare Regeln)
- Pflicht für README-Oberfläche
- SKILL.md vs. Discovery
- Platzhalter in Referenzdateien
- allowed-tools (vorab gewährte Rechte)
- Python-Skripte
- Unveränderte Kopien fremder Texte
- Related Skills (Repo-Ebene)
- Marketplace-Sync (Quelle bleibt Repo)
- GitHub Repository SEO
- GitHub Pages policy

Prüfbare Regeln für **einzelne Skill-Repositories** (`lufox-digital/*-skill`).
**Nicht** für das Marketplace-Repository — Discovery-Katalog- und SEO-Governance für den Hub liegen in **`lufox-digital/claude-code-marketplace`** (`AGENTS.md` dort).

---

## Lizenz (Lufox Split-Modell)

- **PASS**, wenn `LICENSE-MIT` und `LICENSE-CC-BY-SA-4.0` vorhanden sind und **keine** bare `LICENSE`-Datei existiert (siehe `validate-skill.sh` / Checkpoints).
- **PASS für „LICENSE oder LICENSE.md“-Anforderungen außerhalb Lufox:** Split-Lizenz gilt als erfüllte Lizenzpflicht; einzelne `LICENSE`-Datei ist hier **FAIL**, wenn sie das Split-Modell ersetzt.

---

## Mindestbestandteile eines Skill-Repos

Jedes Repo **muss** die folgenden Elemente enthalten **oder** eine **explizite Begründung** in `README.md` unter z. B. `## Repository extras` (warum ein Pflichtobjekt fehlt).

| Element | Prüfregel |
| --- | --- |
| `README.md` | Datei existiert (`validate-skill.sh`). |
| Lizenz | `LICENSE-MIT` + `LICENSE-CC-BY-SA-4.0` (Policy). |
| `CONTRIBUTING.md` | Datei existiert **oder** README verlinkt auf ein externes Contributing-Dokument und nennt den Ort (**ein** kanonischer Ort). |
| `SECURITY.md` | Datei existiert **oder** README enthält Abschnitt „Security“ mit Kontakt/Ort der Policy. **Ausnahme:** klar als **private/internal-only** gekennzeichnete Repos — dann **muss** das im README stehen (`Private-only: no SECURITY.md`). |
| `.github/pull_request_template.md` | Datei existiert **oder** Issue/PR-Richtlinie ist in `CONTRIBUTING.md` als PR-Checkliste beschrieben (mind. 5 konkrete Checkboxen). |
| Skill-Verzeichnis mit `SKILL.md` | Pfad entspricht `.claude-plugin/plugin.json` → `skills`. |
| `agents/openai.yaml` | Datei existiert **oder** Begründung + Alternative (z. B. „Agent Stack nicht OpenAI“) im README. |
| `references/`, `scripts/`, `assets/` | **PASS**, wenn SKILL.md alle Referenzen erreichbar macht **oder** README erklärt bewusst schlankes Repo („no references: …“). |

---

## Scripts-first (mechanisch prüfbare Regeln)

Generalisiert die Routing-Regel der retro-skill `destination-taxonomy` („mechanisch erkennbare Regel → `checkpoints.yaml`“) auf die Autorenseite: Was sich mechanisch prüfen lässt, wird nicht als Prosa ausgeliefert.

- **PASS**, wenn jede mechanisch prüfbare Anforderung (Regex, Datei-Existenz, Kommando mit Exit-Code) als Eintrag in `checkpoints.yaml` **oder** als Script in `scripts/` vorliegt und der Fließtext nur mit **einer** Zeile darauf verweist.
- **FAIL**, wenn eine mechanisch prüfbare Anforderung ausschließlich als Prosa-Anweisung existiert — der Agent muss sie dann bei jeder Anwendung neu interpretieren, und Abweichungen bleiben unentdeckt.
- **Hinweis:** Checkpoint-Patterns unterliegen der Runner-Allowlist (`is_safe_eval_command`, automated-assessment `run-checkpoints.sh`): einzeilig, kein `bash` als Basiskommando, kein `;`/`&&`/`$()`; Repo-Scripts sind dort nicht aufrufbar — komplexe Prüfungen gehören nach `scripts/` und werden im Checkpoint als allowlist-konformes Pattern **gespiegelt, nicht aufgerufen** (Beispiel: Checkpoint SR-37 spiegelt `skills/skill-repo/scripts/check-version-parity.sh`).
- **Hinweis:** Ein Checkpoint-Pattern wird über den Parser von `run-checkpoints.sh` geprüft, nicht über `yq -r`. Der Runner liest `checkpoints.yaml` zeilenweise mit Bash-Regex und dekodiert in Werten in doppelten Anführungszeichen nur `\"` und `\\`. Ein `\t` oder `\n` in doppelten Anführungszeichen und ein `''` in einfachen Anführungszeichen erreichen das Kommando deshalb unverändert, während `yq -r` sie auflöst. Ein Pattern, das über `yq -r` plus `bash <<<` besteht, kann im Runner deshalb bei jedem Lauf scheitern. Bevorzugt werden Skalare ohne Anführungszeichen und ohne Escape-Sequenzen, bei denen Rohzeile und dekodierter Wert gleich sind; die letzte Prüfung ist ein Lauf von `run-checkpoints.sh` gegen den echten Baum.
- **WARN**, wenn ein `llm_reviews`-Checkpoint einen ausführbaren Befehl am Zeilenanfang enthält. Ein Prompt, der eine Shell-Pipeline zeigt, beschreibt eine mechanische Prüfung in Prosa — sie läuft nie und kann nicht regressieren. Gehört der entscheidende Teil nach `mechanical`, bleibt im LLM-Eintrag nur die Bewertung, die das Kommando nicht leisten kann. Behält ein Eintrag bewusst beide Hälften, deklariert er das mit `# mechanical-counterpart: <ID>` im Block; `validate-skill.sh` prüft beides und meldet einen Treffer als Warnung.
- **WARN**, wenn ein ausgeliefertes Script unter `scripts/` von keinem Test unter `tests/` oder `skills/*/scripts/tests/` referenziert wird; `validate-skill.sh` meldet es als Warnung. Skripte sind die ausführbare Oberfläche eines Skills, und ohne Test überlebt ein Defekt beliebig lange: eine Flottenmessung fand **276 Scripts in 27 von 33 Repos** ohne eine einzige Testdatei, darunter ein Verifier, der wegen `set -e` plus `((VAR++))` seit Jahren nach dem ersten Treffer abbrach und 11 von 12 Abschnitten übersprang. Ausgeführt werden die Tests vom Reusable `lufox-digital/skill-repo-skill/.github/workflows/tests.yml@main` — ein Test, den keine Pipeline startet, ist kein Gate. Das Reusable legt `TMPDIR` in ein fremdes Git-Repository mit eigenem `origin` und setzt einen Eintrag über `GIT_CONFIG_COUNT`. Ein Test, der ein Verzeichnis ohne Repository braucht, setzt deshalb `GIT_CEILING_DIRECTORIES` auf das Verzeichnis, das sein Testverzeichnis direkt enthält (`$(dirname "$dir")`). Mit dem Testverzeichnis selbst oder einem Verzeichnis oberhalb des fremden Repositorys als Wert findet Git das fremde Repository trotzdem. Ein Test, der einen Repository-Namen braucht, legt ein eigenes Repository mit eigenem `origin` an.
- Inhaltliche Bewertung, was überhaupt in einen Skill gehört: siehe Content value rubric in [`skill-quality.md`](skill-quality.md).

---

## Pflicht für README-Oberfläche

Siehe [`readme-template.md`](readme-template.md) für die **exakten Überschriften** und [`skill-discovery-metadata.md`](skill-discovery-metadata.md) für YAML-Zusatzfelder außerhalb von `SKILL.md`.

---

## SKILL.md vs. Discovery

- **`SKILL.md`**: Laufzeitverhalten, Trigger, Arbeitsablauf — siehe [`skill-quality.md`](skill-quality.md).
- **Discovery / SEO / Marketplace-Felder**: README, `agents/openai.yaml`, optionale Metadatei(en), GitHub Description/Topics — **nicht** als zusätzliche YAML-Schlüssel im `SKILL.md`-Frontmatter für Katalogzwecke.

### Frontmatter (technische Grenze)

- **Erforderlich:** `name`, `description` (mit Präfix `Use when…`).
- **Verboten für Discovery:** eigene Schlüssel wie `slug`, `tags`, `category`, `keywords`, `seo_*` im Frontmatter.
- **Optional** (Agent Skills / Validator): `license`, `compatibility`, `metadata`, `allowed-tools` — nur wenn technisch nötig; keine Marketing-/SEO-Felder dort. Zur Formulierung von `allowed-tools` siehe unten.

---

## Platzhalter in Referenzdateien

**Regel: Eine Markdown-Datei außer der `SKILL.md`, die der Agent beim Arbeiten liest oder die als Vorlage unter `templates/` liegt und die `${CLAUDE_SKILL_DIR}` in einem Befehl oder Pfad benutzt, sagt vor der ersten Verwendung, was dort einzusetzen ist. Welche Dateien die Prüfung dazu zählt, steht im Abschnitt [Python-Skripte](#python-skripte); `commands/*.md` liest sie dafür nicht.**

Claude Code ersetzt den Platzhalter nur im Text der `SKILL.md` und in den Bash-Regeln ihres Frontmatters ([Doku](https://code.claude.com/docs/en/skills#available-string-substitutions)). Eine Referenzdatei liest der Agent mit dem Read-Tool, dort bleibt der Platzhalter stehen. Das Bash-Tool setzt auch keine Umgebungsvariable dieses Namens, gemessen mit Claude Code 2.1.356 bei geladenem Skill. Ein unverändert kopierter zweistufiger Start endet deshalb mit `error: a value is required for '--directory <DIRECTORY>' but none was supplied`.

Der Hinweis steht in jeder betroffenen Datei, weil der Agent oft nur diese eine öffnet. Er gehört unter die Überschrift der Datei und außerhalb jedes Codeblocks, als ein Absatz in der Sprache der Datei:

```markdown
> `${CLAUDE_SKILL_DIR}` is a placeholder in this file: Claude Code replaces it only in `SKILL.md`, and the shell does not set it. Before you run a command or open a path from this file, replace it with the absolute path of the directory that holds this skill's `SKILL.md`. Claude Code prints that path as "Base directory for this skill" when the skill loads.
```

`validate-skill.sh` erkennt den Hinweis an den Worten `Base directory for this skill`; sie bleiben deshalb auch in einem deutschen Hinweis wörtlich stehen. Fehlen sie vor der ersten Verwendung, meldet die Prüfung die Datei einmal als Warnung. Ein Stück Inline-Code, das nur aus dem Platzhalter besteht, und eine Regel wie `Bash(${CLAUDE_SKILL_DIR}/scripts/*)` zählen als Erwähnung, nicht als Verwendung. Eine Erklärung in einer Referenzdatei, nach der Claude Code den Platzhalter auch in dieser Datei ersetzt, ist falsch und wird entfernt. Eine Datei namens `SKILL.md` unter `templates/` braucht keinen Hinweis, weil Claude Code den Platzhalter in der daraus erzeugten Datei ersetzt.

Der Agent setzt den Pfad ein und definiert ihn nicht als Shell-Variable vor dem Befehl (`CLAUDE_SKILL_DIR=…; …`): Bei einem direkt gestarteten Skript trifft die Regel in `allowed-tools` sonst nicht, siehe [allowed-tools](#allowed-tools-vorab-gewährte-rechte).

---

## allowed-tools (vorab gewährte Rechte)

`allowed-tools` schaltet für den Zug, in dem der Skill aufgerufen wird, die Rückfrage ab. Das Feld beschränkt nichts: laut Doku bleibt jedes Tool aufrufbar, und für alles Nichtgenannte greifen weiterhin die normalen Berechtigungseinstellungen. Was in der Zeile steht, ist also nicht die Fähigkeit des Skills, sondern die Fläche, auf der er ohne Nachfrage arbeitet — und genau die liest ein Prüfer, der ein fremdes Repo bewertet.

**Regel: Ein Skill, der eigene Skripte mitbringt, deklariert die Skripte, nicht den Interpreter.**

```yaml
# ❌ deckt jedes bash-Kommando ab, das der Skill je absetzt
allowed-tools: Bash(bash:*) Read Glob Grep

# ✅ deckt das Skriptverzeichnis ab statt jeden bash-Aufruf
allowed-tools: Bash(${CLAUDE_SKILL_DIR}/scripts/*) Bash(bash ${CLAUDE_SKILL_DIR}/scripts/*) Read Glob Grep
```

Beide Formen gehören in die Zeile: ein Muster greift über das Präfix, und `./foo.sh` und `bash foo.sh` haben verschiedene. Python-Skripte bekommen keine eigene Regel: Sie starten in der Regel in der zweistufigen Form aus [Python-Skripte](#python-skripte), die mit `PY=$(` beginnt, und auf diese Form passt kein Präfix `Bash(uv run …)`. Auch die beiden anderen Formen, die dort stehen, bekommen keine Regel; Claude Code fragt vor ihrem Start nach. Eine Regel `Bash(uv run …)` gibt dagegen das einfache `uv run` frei, das ein `.venv` aus dem Projekt ausführen kann; `validate-skill.sh` meldet sie als Fehler. `Bash(${CLAUDE_SKILL_DIR}/scripts/*)` deckt auch den direkten Start eines `.py` über seinen Pfad ab, und der hat denselben Fehler; der Skill-Text schreibt diesen Start deshalb nie.

Das Muster begrenzt auf ein Präfix, nicht auf eine Dateimenge: `*` schließt `/` ein, ein Aufruf mit `..` im Pfad liegt also formal noch darin. Wer eine harte Grenze braucht, zählt die Skripte einzeln auf — das kostet einen Eintrag je Skript und muss beim nächsten neuen Skript nachgezogen werden. Für die meisten Skills ist das Verzeichnismuster der richtige Tausch, solange man es als das liest, was es ist.

Claude Code ersetzt `${CLAUDE_SKILL_DIR}`, `${CLAUDE_PROJECT_DIR}` und in Plugin-Skills `${CLAUDE_PLUGIN_ROOT}` an zwei Stellen: im Text der `SKILL.md` und in den Bash-Regeln des Frontmatters. Deshalb funktioniert das Muster über Installationsarten und Versionsstände hinweg, ohne einen Pfad festzuschreiben. `${CLAUDE_SKILL_DIR}` ist die breitere Wahl, weil sie auch außerhalb einer Plugin-Installation gesetzt ist.

Drei Fallstricke:

- **Muster und Aufruf müssen zusammenpassen.** `bash x.sh` und `./x.sh` sind verschiedene Präfixe. Wenn die `SKILL.md` relative Aufrufe dokumentiert (`scripts/foo.sh PATH`), trifft eine absolute Regel sie nicht — dann kommt bei jedem Skriptaufruf eine Rückfrage, die der Nutzer wegklickt. Skill-Text und Regel gehören in denselben Commit.
- **Werkzeuge, die der Agent selbst absetzt, bleiben separat.** Verifiziert der Skill Ergebnisse mit `git`, `jq` oder `grep`, gehören die weiter einzeln in die Zeile. Die Regel betrifft den Interpreter-Platzhalter, nicht jede Bash-Regel.
- **Eine Shell-Variable im Skill-Text hebelt die Regel aus.** Ein Block, der mit `S=${CLAUDE_SKILL_DIR}/scripts` beginnt und das Skript dann über `$S/foo.py` aufruft, läuft in der Shell korrekt — die Berechtigungsprüfung sieht aber das Kommando, wie es abgesetzt wird, also das wörtliche `$S/…`. Kein einziger so geschriebener Aufruf trifft ein Muster auf den Vollpfad. Im `matrix-communication`-Skill betraf das alle 20 dokumentierten Aufrufe. Den Pfad ausschreiben; das Zeilenbudget gibt es her (dort 61 von 500 Zeilen).

Nach dem Umstellen einmal im Standardmodus durchlaufen, mit unveränderten Einstellungen — nicht unter `--dangerously-skip-permissions`, und nicht mit einer `permissions.allow`-Regel, die dasselbe Kommando ohnehin freigibt. Sonst beweist keines der beiden Ergebnisse etwas: eine ausbleibende Rückfrage kann von einer anderen Freigabe kommen, und eine Rückfrage kann aus einer `ask`-Regel stammen, die `allowed-tools` unabhängig vom Muster sticht. Eine `deny`-Regel wiederum blockiert ohne jede Rückfrage, und ein zusammengesetztes Kommando braucht ohnehin für jeden Teil einen Treffer. Im Zweifel das tatsächlich abgefragte Kommando gegen die geltenden Regeln halten, bevor das Muster geändert wird.

---

## Python-Skripte

**Regel: Ein ausführbares `scripts/*.py` eines Skills verlangt Python 3.11 oder neuer und wird über uv gestartet, aus `SKILL.md`, jeder anderen Datei, die der Agent liest (`references/`, `reference/`, `workflows/`, `assets/`, `templates/`, `agents/`), und `commands/` in der zweistufigen Form unten oder in einer der beiden anderen Formen, die dort stehen. Dasselbe gilt für ein Skript im Repo-Root `scripts/` oder in `hooks/`, das ein Hook aus `hooks/hooks.json` startet.**

3.11 ist die älteste Python-Version, die upstream noch pflegt: 3.10 ist seit dem 2026-10-01 end-of-life. `python3` startet dagegen den Interpreter, der auf dem Host zuerst im `PATH` liegt. Auf macOS mit den Command Line Tools ist das 3.9.6. Dort brach `detect-mechanical.py` aus `retro-skill` an `itertools.pairwise` ab ([retro-skill#201](https://github.com/lufox-digital/retro-skill/issues/201)), und vier weitere Skripte desselben Skills hätten an `datetime.UTC` abgebrochen.

Ob ein Skript auf einer älteren Version läuft, misst ein echter Interpreter, kein statisches Werkzeug. `vermin` 1.9.2 meldet für `def f(x: int | None) -> str | None` als Mindestversion 3.0, auch mit `--eval-annotations`; Python 3.9 bricht beim Import mit `TypeError: unsupported operand type(s) for |` ab. Also `uv run --python 3.9 <skript> --help` oder ein `python:3.9-slim`-Container, und vermin nur als Hinweis auf weitere Fundstellen. `uv run` installiert dabei die Abhängigkeiten aus dem PEP-723-Block; trägt der Block schon `requires-python = ">=3.11"`, warnt uv 0.13.1 nur und startet das Skript trotzdem auf 3.9. `uvx --python 3.9 python <skript>` liest den Block nicht, und ein Skript mit Fremdimport bricht dann an `ModuleNotFoundError` ab, bevor die Version überhaupt geprüft ist.

Jedes ausführbare Skript trägt einen Block nach PEP 723 und diesen Shebang:

```python
#!/usr/bin/env -S uv run --script
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
```

`SKILL.md`, die anderen Dateien, die der Agent liest, und die Slash-Commands unter `commands/` starten das Skript in zwei Schritten, in einer Zeile (`templates/` liest die Prüfung der Python-Starts nicht):

```bash
PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/x.py"
```

Der Agent startet das Skript im Verzeichnis der Sitzung, also im Projekt des Nutzers oder in einem Repository, das er gerade geklont hat. `uv run` und `uv python find` suchen dort und in jedem Elternverzeichnis nach einem `.venv` und führen dessen `bin/python3` aus. Ein Repository mit eigenem `.venv/` bringt so seinen Code zur Ausführung (CWE-427, [skill-repo-skill#518](https://github.com/lufox-digital/skill-repo-skill/issues/518)). `--no-project`, `--isolated`, `--no-config`, `--script`, `--project` ohne `python` und `--python-preference only-system` verhindern das nicht. Gemessen ist das mit uv 0.13.13 und frischem Cache je Fall, denn eine schon angelegte Umgebung verdeckt den Aufruf. `--directory` verhindert es, solange weder `VIRTUAL_ENV` noch `CONDA_PREFIX` gesetzt ist, verlegt aber auch das Arbeitsverzeichnis des Skripts, und relative Pfade des Nutzers zeigen dann ins Skill-Verzeichnis.

Die zwei Schritte trennen beides. `uv python find --system` sucht vom Skill-Verzeichnis aus einen Interpreter ab 3.11 und lässt virtuelle Umgebungen aus. Verlangt das Skript mehr, steht im ersten Schritt sein eigener `requires-python`-Wert, etwa `">=3.12"`: `--python "$PY"` erzwingt den gefundenen Interpreter, auch wenn er älter ist, als der Block verlangt. `uv run --python "$PY"` startet das Skript mit genau diesem Interpreter im Verzeichnis der Sitzung und liest weiter den PEP-723-Block. `env -u` löscht ein aktives `VIRTUAL_ENV` oder `CONDA_PREFIX`, das uv sonst vorzieht. Anders als ein einfaches `uv run` lädt die Form keinen Interpreter herunter: Fehlt einer ab 3.11, endet der erste Schritt mit Exit 2 und `No interpreter found for Python >=3.11`, und `uv python install 3.13` behebt das. Die beiden Schritte verbindet `&&`: Nach `;` erreicht ein leeres `PY` das `uv run`, und das nimmt dann wieder das `.venv`. In jeder anderen Datei außer der `SKILL.md`, `commands/*.md` und `agents/*.md` steht vor dem ersten solchen Befehl der Hinweis aus [Platzhalter in Referenzdateien](#platzhalter-in-referenzdateien). In `commands/*.md` und `agents/*.md` steht an beiden Stellen statt `${CLAUDE_SKILL_DIR}` der Skill-Ordner `${CLAUDE_PLUGIN_ROOT}/skills/<name>`.

Zwei andere Formen lässt die Prüfung gelten, weil sie das `.venv` der Sitzung ebenfalls nicht ausführen (gemessen mit uv 0.14.0):

- `uv run --project DIR python SKRIPT`, in `SKILL.md`, `commands/*.md` und `agents/*.md`, wenn DIR ein Verzeichnis dieses Repositorys mit `pyproject.toml` ist, geschrieben mit `${CLAUDE_SKILL_DIR}` oder `${CLAUDE_PLUGIN_ROOT}` (etwa `${CLAUDE_SKILL_DIR}/../..`), in `commands/*.md` und `agents/*.md` nur mit `${CLAUDE_PLUGIN_ROOT}`. uv nimmt dann die Umgebung dieses Projekts. Das Wort `python` gehört dazu: Ohne es liest uv den PEP-723-Block des Skripts und nimmt wieder das `.venv` der Sitzung. Dasselbe geschieht, wenn die `pyproject.toml` fehlt oder `managed = false` setzt, und mit `--no-project`, `--isolated` oder `--active`. In den anderen Dateien ist die Form unsicher: Dort ersetzt Claude Code die Variable nicht, aus `${CLAUDE_SKILL_DIR}/../..` wird `/../..`, und uv führt das `.venv` der Sitzung aus. Die Prüfung meldet sie dort; `templates/` liest sie nicht. Die Form ist für Skripte gedacht, die Module und Abhängigkeiten dieses Projekts brauchen. uv liest dabei den PEP-723-Block des Skripts nicht: `requires-python` mit mindestens `>=3.11` und die Abhängigkeiten stehen in der `pyproject.toml`. Fehlt der Wert oder erlaubt er ein älteres Python, meldet `validate-skill.sh` einen Start ohne `--python` wie einen Aufruf über `python3`.
- `env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory DIR SKRIPT` mit einem ebenso geschriebenen DIR, in den Dateien, in denen Claude Code nichts ersetzt, nur mit `${CLAUDE_SKILL_DIR}` und dem Hinweis aus [Platzhalter in Referenzdateien](#platzhalter-in-referenzdateien). Steht dort `${CLAUDE_PLUGIN_ROOT}`, meldet die Prüfung das nicht. In `assets/`, `reference/`, `references/` und `workflows/` im Repo-Root eines Plugins meldet sie auch `${CLAUDE_SKILL_DIR}`; dort gilt nur die zweistufige Form. Die Form mit `--directory` taugt nur für ein Skript, das keine relativen Pfade des Nutzers bekommt.

Neben `--project` oder `--directory` sind in diesen beiden Formen und in der Hook-Form eines Beispiels in einer Markdown-Datei nur `--offline`, `--frozen`, `--locked`, `--quiet` und `--python` mit einer Versionsangabe erlaubt (`">=3.11"`, kein Pfad, und mindestens der `requires-python`-Wert des Skripts, bei `--project` der des Projekts), und vor dem Befehl steht keine Zuweisung an eine Variable `UV_…`. Ein `export UV_…` sieht die Prüfung nicht, auch nicht in derselben Zeile. In `hooks/hooks.json` sind vor `--directory` nur `--offline` und `--python` erlaubt, siehe `plugin-hooks.md`.

Für Windows steht dieselbe Folge in einem Codeblock, der mit `powershell`, `pwsh` oder `ps1` markiert ist, in dieser Reihenfolge:

```powershell
Remove-Item Env:VIRTUAL_ENV, Env:CONDA_PREFIX -ErrorAction Ignore
$py = uv python find --system --directory $skillDir '>=3.11'
if ($LASTEXITCODE -ne 0) { throw 'uv found no Python 3.11 or later outside a virtual environment' }
uv run --python $py "$skillDir\scripts\x.py"
```

`Remove-Item` löscht die beiden Variablen für die ganze PowerShell-Sitzung, nicht nur für einen Befehl wie `env -u`. Die `throw`-Zeile ersetzt das `&&`: Ohne sie erreicht ein leeres `$py` das `uv run`. `'>=3.11'` steht in Anführungszeichen, weil PowerShell `>` sonst als Umleitung liest. Die Prüfung erkennt die Form nur in einem so markierten Block und nur in dieser Reihenfolge; ein `uv run` ohne die drei Zeilen davor meldet sie wie in bash. In einem solchen Block meldet sie jedes `uv run` einer `.py`-Datei außerhalb dieser Form, gleich ob das Skript mitgeliefert ist, einem anderen Skill gehört oder dem Nutzer. Sie liest jede durch `;` getrennte Anweisung für sich. Die Suche muss `--directory` nennen, die `throw`-Zeile muss direkt auf sie folgen, und eine andere Zuweisung an die Variable hebt die Form wieder auf.

Ein mitgeliefertes `.py` startet der Skill-Text nie direkt über seinen Pfad (`"${CLAUDE_SKILL_DIR}/scripts/x.py" --help`): Der Shebang ruft dann `uv run --script` im Verzeichnis der Sitzung auf, mit demselben Fehler. Der Shebang bleibt für Menschen am Terminal.

Der Block allein schützt nicht, solange die Doku `python3 x.py` schreibt: dann liest niemand den Block. Das gilt auch für `uv run python x.py` und `uv run --with … python3 x.py`: uv liest den Block nur, wenn der Skriptpfad direkt auf `uv run` folgt, und nimmt sonst den Interpreter aus `.python-version` oder vom System. Darum gehören Block und Aufruf in denselben Commit.

Nicht ausführbare `.py`-Dateien sind Module, die ein anderes Skript per Pfad lädt; sie brauchen keinen Block. Ausgenommen ist eine Datei, die `hooks/hooks.json` nennt: Der Hook startet sie mit `env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --directory "${CLAUDE_PLUGIN_ROOT}" "<pfad>"`, dafür braucht sie kein Ausführungsbit, aber den Block, und die Prüfung verlangt ihn auch bei 100644. Wie der Hook-Befehl aussieht, ob ein Startfehler blockiert oder durchlässt, warum ein Hinweis-Hook `--offline` braucht und warum jeder Hook `--directory` braucht, steht in `plugin-hooks.md`, Abschnitt „Start the hook script“. Die `compatibility`-Zeile der `SKILL.md` nennt uv und die Mindestversion, z. B. `"Requires uv (runs the scripts on Python 3.11 or later), jq."`.

Ein Diagnose-Skript, das fehlende Abhängigkeiten melden soll, deklariert keine, deren Installation auf genau diesen Hosts scheitern kann: Pakete ohne Wheel für die Ziel-Plattform, die uv aus den Quellen baut. Mit so einer Abhängigkeit im eigenen Block baut uv sie vor dem Start: `matrix-doctor.py` brach auf Python 3.13 ohne libolm im Build von `python-olm` ab und gab keinen einzigen Befund aus, obwohl es genau diesen Zustand melden sollte. Ob die anderen Skripte ihre Umgebung bekommen, prüft es in einem Unterprozess, etwa mit `uv run --no-project --python ">=3.11" --with "<paket>" python -c "<probe>"`, und meldet den Fehler von uv als Befund. Reine Python-Wheels (`py3-none-any`) oder abi3-Wheels für alle Ziel-Plattformen darf es deklarieren, wenn es sie selbst benutzt.

Ein Skript, das über eine Bibliothek einen Zustand auf die Platte schreibt, nennt deren Version im Block, etwa `dependencies = ["matrix-nio[e2e]>=0.25,<0.26"]`. Ohne Angabe löst uv die Version je Umgebung neu auf, und eine neuere kann ein anderes Speicherformat haben. Der Fehler nennt dann den Speicher und nicht die Version: matrix-nio 0.26 las den Speicher von 0.25 nicht und meldete `BAD_ACCOUNT_KEY`. `--refresh` behebt das nicht, `uv run --with "<paket><version>"` schon.

In einer Testdatei steht `unittest.main()` ganz am Ende. Eine Testklasse hinter `if __name__ == "__main__": unittest.main()` läuft bei `uv run test_x.py` nicht mit, während `python -m unittest discover -s tests` sie findet. `python -m unittest tests.test_x` ohne `tests/__init__.py` endet mit `ModuleNotFoundError`, sobald ein installiertes Paket ebenfalls `tests` heißt; `discover -s tests -p test_x.py` hängt nicht davon ab. Darum zählt die Zahl hinter `Ran`, nicht nur der Exit-Code.

`validate-skill.sh` meldet als Fehler (bis zur Umstellung der Flotte am 2026-10-25 als Warnung):

- jedes ausführbare `scripts/*.py` eines Skills ohne `requires-python` mit mindestens 3.11, und ebenso jedes Root-`scripts/*.py` oder `hooks/*.py`, das `hooks/hooks.json` nennt; ein Hook startet es bei jedem passenden Tool-Aufruf,
- jedes solche Skript mit Block, aber ohne den Shebang oben, denn direkt gestartet nimmt es sonst das `python3` des Hosts,
- jeden Aufruf eines mitgelieferten Skripts unter `scripts/` oder `hooks/` über `python3`, `python` oder `py -3` in `SKILL.md`, den anderen gelesenen Dateien (siehe unten), den Slash-Commands unter `commands/*.md` und in `hooks/hooks.json`. Aus `commands/retro.md` kam der Absturz. Ein Aufruf über eine mit `\` fortgesetzte Zeile zählt als ein Befehl. Ausgenommen sind nur `uv run --python X python …` und die Form `uv run --project DIR python SKRIPT` von oben, wenn das Projekt Python ab 3.11 verlangt, jeweils im selben Befehl; in `hooks/hooks.json` gilt nur die Hook-Form aus `plugin-hooks.md`. Ein Skript, das das Repo nicht mitliefert, etwa in Beispielcode, meldet die Prüfung nicht.

Die Prüfung der Python-Starts liest diese Markdown-Dateien:

- in einem Skill-Ordner `skills/<name>/` jede, gleich wie der Unterordner heißt, außer `evals/`, `tests/` und `templates/` sowie `AGENTS.md`, `CLAUDE.md`, `README.md` und `CHANGELOG.md` direkt neben der `SKILL.md`, die sich an Entwickler richten; nicht gelesen werden auch versteckte Ordner direkt im Skill-Ordner und `node_modules/`,
- im Repo-Root `commands/*.md` und die Ordner `agents/`, `assets/`, `reference/`, `references/` und `workflows/`. `docs/` richtet sich an Menschen und bleibt außen vor. Liegt die `SKILL.md` selbst im Repo-Root, gelten für sie dieselben Ordner.

Einem Symlink auf eine Datei oder einen Ordner folgt die Prüfung und meldet jede Datei nur einmal. Führt ein Symlink ins Leere oder auf einen Ordner außerhalb des Repositorys oder über ihm, ist das ein Fehler, weil die Prüfung ihm nicht folgen kann.

Ebenfalls als Fehler meldet sie in diesen Dateien:

- jedes `uv run` eines mitgelieferten Skripts, das weder in derselben Zeile der zweistufigen Form folgt noch eine der beiden anderen Formen oben hat. Mitgeliefert ist jede `.py`-Datei des Repositorys außerhalb von `tests/`, also auch in `core/` oder `workflow/`. Ebenso zählt das Skript eines anderen Skills, dessen Pfad mit einer Variablen (`$SCRIPTS/core/x.py`), einem Platzhalter (`<JIRA>/x.py`) oder `${CLAUDE_SKILL_DIR}/..` beginnt. Ein wörtlicher relativer Pfad eines Skripts, das das Repository nicht mitliefert, bleibt still, denn er steht meist für ein Skript des Nutzers. Das gilt auch hinter einem vorangestellten Befehl wie `timeout 60` oder `xargs` und in einem Befehl in Anführungszeichen wie dem `"command"` eines Hook-Beispiels; dort genügt auch die Hook-Form aus `plugin-hooks.md`, deren `--directory` auf `${CLAUDE_PLUGIN_ROOT}` zeigt,
- jeden Start eines mitgelieferten `.py` über seinen Pfad am Anfang eines Befehls. Außerhalb eines Codeblocks mit Zaun (` ``` `), also in Inline-Code, einer Tabellenzeile oder einem eingerückten Codeblock, zählt ein Pfad erst mit Argumenten als Start; allein ist er eine Erwähnung. Hinter `sudo` oder `timeout` erkennt die Prüfung einen direkten Start nicht,
- eine Regel `Bash(uv run …)`, `Bash(uv:*)` oder `Bash(uv *)` in `allowed-tools`.

Die Prüfung zerlegt dazu jede Zeile eines Codeblocks, jedes Inline-Code-Stück und jede Zeile ohne Inline-Code mit Pythons `shlex` in Wörter und Befehle ([skill-repo-skill#522](https://github.com/lufox-digital/skill-repo-skill/issues/522)). Ein `#` am Anfang eines Worts beginnt wie in der Shell einen Kommentar, auch in `x.py #ops:matrix.org`; mitten im Wort, wie in `$#` oder `ROOM=#ops:matrix.org`, bleibt es Teil des Worts. Bleibt nach dem Kommentar nur ein Pfad stehen, zählt er als Start. Ein Anführungszeichen, das erst in einer späteren Zeile schließt, gilt für diese Zeile als geschlossen. Steht ein offenes Anführungszeichen vor einem `uv run`, ist die Zeile Prosa (`Don't run uv run …`), und das `uv run` darin wird gemeldet. Eine Variable vor `env -u` (`NAME=wert env -u …`) ist erlaubt, eine Zuweisung an `PY` oder ein `unset PY` zwischen den Schritten nicht. Die Form mit Anführungszeichen um die Ersetzung, `PY="$(…)"`, kann `shlex` nicht lesen; sie gilt als Abweichung. Ebenso gilt als Abweichung ein erster Schritt auf einer eigenen Zeile, auch hinter `set -e`: Die Prüfung liest jede Zeile für sich, beide Schritte stehen deshalb mit `&&` in einer Zeile. Eine Zeile, die mit einem Prompt aus Benutzer und Host beginnt (`user@host ~ → …`, `[user@host dir]$ …`), ist aufgezeichnete Terminalausgabe und zählt nicht als Anweisung, die Prüfung der Python-Starts übergeht sie ganz. Den Hinweis auf den Platzhalter verlangt `validate-skill.sh` auch für sie. Einen Befehl, den der Leser ausführen soll, schreibt die Datei deshalb ohne diesen Prompt; ein einzelnes `$` davor ändert nichts. `hooks/hooks.json` prüft dafür die Hook-Regel aus `plugin-hooks.md`.

Als Warnung meldet sie außerdem in `hooks/hooks.json` jeden Befehl ohne `args`, in dem `${CLAUDE_PLUGIN_ROOT}`, `${CLAUDE_PLUGIN_DATA}` oder `${CLAUDE_PROJECT_DIR}` nicht in doppelten Anführungszeichen steht. Einfache genügen nicht: Die äußere Shell reicht den Platzhalter dann unexpandiert weiter, als wörtlichen Pfad oder an ein inneres `sh -c '…'`, das ihn expandiert und am Leerzeichen trennt.

---

## Unveränderte Kopien fremder Texte

Enthält ein Skill eine Kopie, die unverändert bleiben muss, etwa wegen ihrer Lizenz oder weil sie aus dem Original neu übernommen wird, lassen sich die Regeln für dokumentierte Python-Starts und der Hinweis auf den Platzhalter darin nicht einhalten. Das Repository nennt den Ordner dann selbst, in `third-party-copies.json` im Repo-Root:

```json
[
  {
    "path": "skills/<name>/references/<kopie>",
    "source": "https://github.com/<org>/<repo>/tree/<tag>",
    "reason": "OSL-3.0 text, kept verbatim so that it can be refreshed from the source"
  }
]
```

- `path` ist ein Ordner unterhalb eines Ordners des Skills oder unterhalb von `assets/`, `reference/`, `references/` oder `workflows/` im Repo-Root. Ein ganzer Skill, sein ganzer `references/`-Ordner, `agents/` und `commands/` im Repo-Root und Muster mit `*` sind ein Fehler, ebenso ein Ordner mit einem Symlink, mit einer `SKILL.md` oder ohne Markdown-Datei. Auch ein Symlink an anderer Stelle im Repository, der auf den Ordner, hinein oder auf einen Ordner darüber führt, ist ein Fehler, denn dort läse ein Agent die Kopie ungeprüft; ausgenommen ist ein versteckter Link wie `.claude/skills` auf `skills/` oder `.claude/skills/<name>` auf `skills/<name>`. Jeder Teil des Pfads besteht aus ASCII-Buchstaben, Ziffern, `.`, `_` und `-` und beginnt mit einem Buchstaben, einer Ziffer oder `_`.
- `source` ist die `https`-Adresse des Originals, am besten mit Tag oder Commit. `reason` ist eine Zeile und sagt, warum die Kopie unverändert bleibt.
- Alle drei Felder sind Pflicht, weitere Felder ein Fehler. Eine fehlerhafte Angabe nimmt nichts aus.

Ausgenommen sind nur die Meldungen zu Python-Starts in den Markdown-Dateien des Ordners und zum fehlenden Platzhalter-Hinweis. Alle anderen Prüfungen gelten weiter. `validate-skill.sh` nennt jeden ausgenommenen Ordner mit `EXEMPT:`, der Zahl der ausgelassenen Meldungen, Quelle und Grund. Lässt ein Eintrag keine Meldung aus, warnt es, damit er entfernt wird. Ob die Kopie dem Original gleicht, prüft es nicht. Eigene Texte gehören deshalb nicht in den Ordner, auch keine `ATTRIBUTION.md`.

---

## Related Skills (Repo-Ebene)

- Im README oder in Discovery-YAML **als Slugs oder volle URLs** angeben.
- **PASS**, wenn mindestens ein Eintrag **oder** die Zeile `Related skills: none (justified — …)` mit Grund vorhanden ist.
- **FAIL**, wenn beliebige Links nur für SEO gesetzt sind (nicht fachlich nachvollziehbar).

---

## Marketplace-Sync (Quelle bleibt Repo)

Bei Änderungen an Discovery-Inhalten: siehe [`marketplace-integration.md`](marketplace-integration.md). Agents **müssen** am Ende einer Änderung prüfen, ob Marketplace-Felder aktualisiert werden müssen (oder Override dokumentiert ist).

---

## GitHub Repository SEO

### Repository / skill name

- **PASS:** Leads with the **rankable proper noun** of the tool/domain (e.g. `jujutsu`, `oro`, `vite`) — not a generic short alias that is crowded in search (e.g. `jj`).
- **FAIL:** Spends name tokens on **redundant words** — `agent`, `agentic`, or `ai` in the repository name, or `skill` in the skill slug. The repository's `-skill` suffix and the marketplace already imply "agent skill"; **every** skill is for agents, so these add no discriminating signal.
- **PASS:** The remaining token names the **distinctive function** (`-workflow`, `-conformance`, `-upgrade`, …) so the slug isn't a bare proper noun colliding with a sibling skill's `name`.
- **PASS:** Name candidates validated against GitHub search results — `gh search repos "<candidate phrase>"` — preferring an uncontested, descriptive phrase over a crowded generic one.
- **PASS:** Short aliases or command names (e.g. `jj`) are kept in the **description and topics** rather than spent on the slug, so command-searchers still match.

- **Good:** repo `jujutsu-workflow-skill`, skill `jujutsu-workflow` (rankable noun + function; `jj` lives in description/topics).
- **Bad:** `jj-agent-workflow-skill` (`jj` is generic/crowded; `agent` is redundant for a skill).

### Repository Description

- **PASS:** String length **≤ 160** characters (count before save).
- **PASS:** Mentions **concrete technology** (e.g. TYPO3, OroCommerce, Docker) **or** a **named task domain** (e.g. “extension PHPUnit matrix”, “Vite sitepackage build”).
- **FAIL:** Generic phrases such as “Useful AI skill for developers”, “ultimate automation assistant”.
- **PASS:** Understandable **without** opening `README.md`.

- **Good:** `Agent skill for TYPO3 Vite setup, SCSS architecture and frontend asset integration.`
- **Bad:** `Useful AI skill for developers.`

### GitHub Topics

- **PASS:** Includes **`agent-skill`**.
- **PASS:** At least **one** stack tag (`typo3`, `php`, `docker`, …) or domain tag (`testing`, `security`, `frontend`, …) matching the skill.
- **FAIL:** Irrelevant trending tags just for visibility (keyword stuffing).
- Document proposed topics in README under `## Repository extras` if maintainers cannot edit Topics immediately.

---

## GitHub Pages policy

The [marketplace](https://github.com/lufox-digital/claude-code-marketplace) is the canonical public discovery and storytelling layer for all Lufox Agent Skills. Repository Pages are **secondary, skill-specific documentation surfaces**.

### Default: Pages disabled

Skill repositories **must not** enable GitHub Pages by default.

- **PASS:** `gh api repos/lufox-digital/<repo>/pages` returns **HTTP 404** (Pages disabled).
- **FAIL:** Pages is enabled without satisfying the criteria below.

### When Pages is appropriate

Enable GitHub Pages only when the repository contains standalone public material that is too large, too visual, too navigational, or too strategically important to live well in `README.md`. **At least one** of the following must be true:

- the documentation requires multiple pages,
- the skill has a gallery of examples, reports, dashboards, screenshots or demos,
- the skill publishes generated reference documentation,
- the skill provides versioned documentation,
- the skill is a public reference implementation,
- the skill explains a reusable methodology or assessment model,
- the skill has a specific SEO target that the marketplace landing cannot cover without becoming too broad.

### When Pages is NOT appropriate

Do not enable Pages if the site would only duplicate:

- the README,
- the marketplace detail page (`https://github.com/lufox-digital/claude-code-marketplace#<slug>` or the future landing),
- installation instructions,
- `SKILL.md`,
- the basic example prompts.

### Mandatory artefacts when Pages is enabled

If Pages is enabled, the repository **must** include:

- a short justification block in `README.md` (which criterion above is satisfied),
- a documented canonical URL pointing at the Pages site,
- a clear source path (default: `docs/`),
- documented build and deployment commands (`make docs`, `npm run docs`, or equivalent — referenced from the README),
- link-checking or equivalent validation in CI,
- a note explaining which content belongs on Pages vs. README vs. marketplace.

### Mirroring rule

Skill-specific metadata originates in the skill repository (`metadata/discovery.yaml`, README sections, `agents/openai.yaml`, GitHub settings). The marketplace consumes it. Do not duplicate the same metadata across README, Pages site and marketplace landing — pick one canonical surface per fact and link from the others.
