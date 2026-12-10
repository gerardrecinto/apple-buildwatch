# apple-buildwatch

![CI](https://github.com/gerardrecinto/apple-buildwatch/actions/workflows/ci.yml/badge.svg)
![License](https://img.shields.io/badge/license-MIT-lightgrey)

*New here? When a software build breaks, this tool reads the error log and guesses what kind of failure it was and who might own it.*

A Swift log classifier and triage CLI. It reads a failed `xcodebuild`, XCTest or `make` log, labels the failure with one of ten rule-based categories, shows the lines that matched, suggests a next step, and gives a rough guess at an owner. It is for people who triage broken CI builds.

Live demo of the rules in your browser: https://gerardrecinto.github.io/apple-buildwatch/

![demo](docs/assets/demo.gif)

## Try it

You need macOS 14 or later and a Swift 6 toolchain (Xcode 16 or later). The first build takes a few minutes. After that, each command runs in a second or two.

```bash
git clone https://github.com/gerardrecinto/apple-buildwatch.git
cd apple-buildwatch
swift run buildwatch analyze fixtures/xcodebuild-test-failure.log
swift run buildwatch analyze fixtures/make-linker-error.log --format markdown
swift test
```

The `fixtures/` folder holds small sample logs, so you can try it without a failing build of your own. To analyze your own log, replace the path.

## Example output

This is the output for the first fixture with owner lookup turned off. Branch and SHA come from whatever git checkout you run it in. Without `--owners off`, a fresh clone resolves the owner from this repository's own CODEOWNERS file, so `likely_owner` shows that owner instead of `Media`.

```text
$ swift run buildwatch analyze fixtures/xcodebuild-test-failure.log --owners off

buildwatch
status: failed
failure: test_failure
confidence: 91%
branch: main
sha: 773e9e4
likely_owner: Media
owner_confidence: medium
ownership_source: git-history heuristic
ownership_evidence: keyword "media" matched in: Sources/MediaPlaybackTests.swift

summary:
  XCTest or Swift Testing reported a product or test assertion failure.

suggested_action:
  Open the failing test, compare recent git changes, and confirm whether the failure reproduces locally.

evidence:
  line 3: Sources/MediaPlaybackTests.swift:88: error: -[MediaPlaybackTests testSegmentOrdering] : XCTAssertEqual failed
  line 4: Test Case '-[MediaPlaybackTests testSegmentOrdering]' failed (2.3 seconds).
  line 5: ** TEST FAILED **

stack_context:
  Sources/MediaPlaybackTests.swift:88 error: -[MediaPlaybackTests testSegmentOrdering] : XCTAssertEqual failed
```

Confidence is a fixed number attached to each rule. It is not a measured accuracy.

## What it does and does not do

It does:

- Match the log against ten ordered rules. The first rule with a matching line wins, and those lines are the evidence.
- Pull out stack frames, file and line, and git branch, SHA and changed files.
- Guess an owner from an override file, CODEOWNERS, or a filename keyword heuristic over the git history, and say `unknown` when nothing matches. Only the override file and CODEOWNERS are real ownership data. The keyword guess (for example, a file with "media" in its name maps to Media) is a heuristic and can be wrong.
- Print terminal text, Markdown or JSON.
- Compare two JSON reports and exit 1 when a build got worse, so CI can gate on it.

It does not:

- Use machine learning. The rules are regular expressions in `Sources/BuildWatch/LogClassifier.swift`.
- Upload your log anywhere. The CLI reads local files. The web demo runs the same rules in your browser and does not run the owner lookup.
- Know your team. The "likely owner" line is a guess. Without a CODEOWNERS file or override file it comes from a filename keyword match, so treat it as a hint about who to ask first.
- Replace a CI dashboard. It gives a first answer for one failed build.

## More

- [Runbook](docs/runbook.md)
- [Failure taxonomy](docs/failure-taxonomy.md)
- [Sample status report](docs/sample-status-report.md)

<details>
<summary>All commands</summary>

*`compare` checks whether a build got better, got worse, or stayed the same since last time.*

```bash
buildwatch analyze <log-path> [--format terminal|json|markdown] [--owners auto|off]
buildwatch run [--format terminal|json|markdown] [--owners auto|off] [--timeout seconds] [--max-log-bytes bytes] -- <command> [args...]
buildwatch compare <previous.json> <current.json> [--format terminal|json|markdown]
buildwatch simulate [--workers N]
buildwatch version
```

Examples:

```bash
buildwatch analyze fixtures/xcodebuild-test-failure.log --format markdown
buildwatch analyze fixtures/make-linker-error.log
buildwatch analyze fixtures/xcodebuild-test-failure.log --owners off
buildwatch run -- make test
buildwatch run --timeout 900 --max-log-bytes 2097152 -- xcodebuild test -scheme DemoApp
buildwatch simulate
buildwatch simulate --workers 1
buildwatch version

# Build-over-build diff: is last night's failure still the same one?
buildwatch analyze build.log --format json > today.json
buildwatch compare yesterday.json today.json
```

`compare` diffs two `analyze --format json` snapshots into one transition: `regressed` (newly failing), `resolved` (newly passing), `persisting` (same failure kind both times), `changed` (still red, different failure kind than last time), or `stable`. It also flags an owner change between the two runs. Exits 1 on `regressed`, so it drops into a CI gate the same way `run`'s exit-code passthrough does.

`run` stops a command after 3600 seconds by default and keeps at most the last 1048576 output bytes in memory. A timeout terminates the command and its process group, reports a timeout failure, and exits with status 124. When output exceeds the cap, the report says it was truncated and keeps the tail where build errors usually appear. Set `--timeout` and `--max-log-bytes` before `--` to adjust the limits.

</details>

## Install

#### Download binary (macOS)

The release binary is arm64 only (Apple silicon) and is not notarized, so macOS may block it on first run. Build from source if you are on an Intel Mac or do not want to bypass that check.

Releases through **v1.2.1** do not include checksums. Build from source below
until a newer release lists both `buildwatch-macos.zip` and `SHA256SUMS`.
Future releases made by this repository's release workflow publish both files.
For such a release, run this from a checkout of the repository:

```bash
printf 'Release tag with SHA256SUMS: '
read -r buildwatch_tag
scripts/install-release.sh "$buildwatch_tag"
```

The [binary installation guide](docs/BINARY_INSTALL.md) explains the checks and
what the checksum does and does not prove.

#### Build from source

```bash
git clone https://github.com/gerardrecinto/apple-buildwatch.git
cd apple-buildwatch
swift build -c release
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/buildwatch "$HOME/.local/bin/buildwatch"
"$HOME/.local/bin/buildwatch" version
```

Run from source:

```bash
swift run buildwatch analyze fixtures/xcodebuild-compiler-error.log
```

<details>
<summary>Failure categories</summary>

*These are the ten kinds of problem the tool can name. A flaky test is one that fails sometimes for no clear reason.*

| Category | Example signal |
|---|---|
| `compiler_error` | unresolved identifier, type mismatch, SwiftCompile failed |
| `linker_error` | undefined symbols, duplicate symbol, linker command failed |
| `test_failure` | XCTest assertions, `** TEST FAILED **`, or Swift Testing `✘` failure lines |
| `flaky_test_candidate` | async timeout or intermittent signal |
| `simulator_failure` | CoreSimulator failure or simctl boot timeout |
| `code_signing_failure` | provisioning profile or signing certificate |
| `missing_dependency` | no such module, package resolution failed |
| `timeout` | build or command timed out, SIGKILL |
| `network_failure` | artifact download or remote fetch failure |
| `infrastructure_failure` | disk full, xcode-select, DerivedData, worker pressure |

See [docs/failure-taxonomy.md](docs/failure-taxonomy.md).

</details>

<details>
<summary>Ownership resolution</summary>

*The tool makes its best guess at which team should fix the problem, and says so when it cannot tell.*

`buildwatch` tries to answer "who likely owns this failure," not just "what failed." It resolves an owner in this order, stopping at the first match:

1. **Explicit override**: an optional `.buildwatch-owners.json` file at the repo root, for teams that want to hardcode a friendly owner name for a path.
2. **CODEOWNERS**: `.github/CODEOWNERS`, `CODEOWNERS`, or `docs/CODEOWNERS` (checked in that order; the first one found is used). Patterns are matched against the failure's file path using real CODEOWNERS/gitignore glob semantics: `*`, `**`, anchored vs. unanchored patterns, and **last match wins** when multiple patterns match the same path.
3. **Git-history heuristic**: a lower-confidence fallback: a keyword match (e.g. "media", "network", "test") in the failure evidence or changed files, or, failing that, the directory of the first git-changed file.
4. **Unknown**: when nothing above matches. `buildwatch` reports `unknown` with `none` confidence rather than guessing.

Every resolution reports a `confidence` and an `evidence` trail explaining why:

| Confidence | Meaning |
|---|---|
| `high` | A file path directly matched an explicit override or a CODEOWNERS pattern. |
| `medium` | A keyword heuristic matched failure evidence, stack frames, or changed files. |
| `low` | No path or keyword match; fell back to the directory of the first git-changed file. |
| `none` | No evidence at all; owner is `unknown`. |

Use `--owners auto` (the default) for full resolution, or `--owners off` to skip the config/CODEOWNERS lookup and use only the heuristic fallback:

```bash
buildwatch analyze fixtures/xcodebuild-test-failure.log --owners auto
buildwatch analyze fixtures/xcodebuild-test-failure.log --owners off
```

`.buildwatch-owners.json` format:

```json
{
  "overrides": [
    { "pattern": "Sources/Media/**", "owner": "Media Platform Team" }
  ]
}
```

</details>

<details>
<summary>Feature list</summary>

- `xcodebuild` and XCTest log classification
- Makefile and linker error support
- stack trace and file-line extraction
- git branch, SHA, and changed-file context
- CODEOWNERS-aware ownership resolution with confidence and evidence
- `compare`: build-over-build diff between two JSON reports (regressed/resolved/persisting/changed), exits 1 on regression for CI gating
- Markdown, JSON, and terminal output
- build command wrapper for `make`, `xcodebuild`, or generic shell commands
- `simulate`: a model of a build scheduler. It runs 5 hardcoded sample jobs on a fixed worker pool and reports total time and critical path. It does not read your real builds and is not a distributed scheduler
- fixtures for compiler, linker, simulator, and test failures
- Swift XCTest coverage for the classifier, stack parser, and scheduler
- `version` command: prints build version and platform info

</details>

<details>
<summary>Architecture</summary>

```text
xcodebuild / make / saved CI log
          |
          v
BuildRunner or log file input
          |
          v
LogClassifier
  - compiled regular-expression rules
  - confidence scoring
  - failure category
          |
          +--> StackTraceExtractor
          +--> GitContextProvider
          +--> OwnerResolver
                 - .buildwatch-owners.json (explicit override)
                 - CODEOWNERS (glob match, last match wins)
                 - git-history heuristic (fallback)
          |
          v
ReportWriter
  - terminal
  - markdown
  - json
```

The repo also includes `SchedulerSimulation`, a model over 5 hardcoded sample jobs that demonstrates dependency and worker-pool scheduling.

</details>

<details>
<summary>Why this is different from a CI dashboard</summary>

This is not trying to be a dashboard. It is a build engineer's first-response tool. The useful output is a small answer:

- what failed
- why the tool thinks so
- where the evidence is
- who likely owns it
- what to do next

That makes it useful during handoffs, release readiness checks, and build failure triage.

</details>

## Development

```bash
swift build
swift test
```

The browser demo is built from the Swift rule table. To run its automated
sample, failure-recovery, keyboard, and accessibility checks in Chromium,
Firefox, and WebKit, install Node.js 22 or later and Python 3, then run:

```bash
npm ci
npx playwright install --with-deps
npm run test:site
```

## License

MIT

Optional paid help: [scoped reviews and setup](SUPPORT.md).
