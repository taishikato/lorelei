# Lorelei

Lorelei is an open-source macOS app that lets you control a Mac by voice.
You hold a shortcut and speak, speech recognition runs on the Mac, and Codex (`codex app-server`) acts on the transcript, through the Computer Use plugin or Lorelei's own desktop tools.
It needs macOS 26 or later, and it is written in Swift and SwiftUI.

Read [SPEC.md](SPEC.md) before you change how Lorelei behaves, and [ARCHITECTURE.md](ARCHITECTURE.md) before you change how it is built.

## Where project knowledge goes

Project knowledge lives in this repository's Markdown documents, not in the memory of one agent or tool.
Write each fact in the one place this table names, in the same PR as the change it describes.
Before you finish a task, name each fact that a later agent would need and could not find in the code, and write it where the table says.

| Kind of fact | Where it goes |
| --- | --- |
| How Lorelei behaves now, with the short reason that keeps a rule from being undone | `SPEC.md` |
| How the code is built: the pipeline, the protocols that tests replace, how to add a tool | `ARCHITECTURE.md` |
| Why a hard-to-reverse decision was made, and what it rejected | `docs/adr/NNNN-<slug>.md` |
| A procedure to repeat | `docs/runbooks/<task>.md` |
| What an investigation or a measurement found, with its date and versions | `docs/investigations/<subject>.md` |
| The current state of work that spans several PRs and may be public | `docs/topics/<topic>/BRIEF.md` |
| How to install and use Lorelei | `README.md` |
| How an outside contributor sends a change | `CONTRIBUTING.md` |
| A rule for the whole repository | The sections below |
| Anything not ready to be public | `plans/`, which git ignores |

- This repository is public.
  Product direction that is not announced, research on other products, drafts and raw measurements stay in `plans/`.
  When one of them settles, write its conclusion for public readers in the place the table names.
- Update a document in place, so that each fact lives in one place.
  When two documents state the same fact, keep it where the table says and replace the other copy with a link.
- Write an ADR only for a decision that is hard to reverse, surprising without its context, and a choice between real options.
  Number ADRs in order, and link the ADR from the `SPEC.md` rule it explains.
  When a decision changes, write a new ADR and mark the old one as superseded by it.
- A fact that fits no row is probably not worth writing down.
  Do not add dated note files or a folder for general notes.
- Git history and PR descriptions record what changed, so no document here is a changelog.
- `docs/` is an allowlist in `.gitignore`.
  Specs and plans that a tool writes to `docs/superpowers/` are local drafts, so never add them with `git add -f`.
- Keep agent instructions in this file.
  Do not add a `CLAUDE.md`, `.claude/CLAUDE.md` or `CLAUDE.local.md`, because Claude Code then reads that file instead of this one.
  Claude Code reads `AGENTS.md` from version 2.1.277.
- Do not put a Markdown file inside `Lorelei/` or `LoreleiTests/`, because Xcode adds every file there to the target.

### Local plans

`plans/` exists only in the owner's main checkout.
From any worktree, this command prints its path:

```bash
echo "$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")/plans"
```

If that folder exists, read its `README.md` before you plan product work.
If it does not exist or you cannot read it, go on without it.

## Build and test

```bash
xcodebuild -project Lorelei.xcodeproj -scheme Lorelei -configuration Debug \
  -derivedDataPath DerivedData build

xcodebuild test -project Lorelei.xcodeproj -scheme Lorelei -destination 'platform=macOS' \
  -derivedDataPath DerivedData \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 60

swift scripts/check-docs.swift
```

- CI (`.github/workflows/ci.yml`) runs the tests and the document check on every PR.
- Run the document check after you change a document or move a file.
  It fails on a link to a file that is missing or that git ignores.
- Before you merge a change in behavior, run the tests 3 times locally to catch flaky ones.
- If a test is flaky, fix it, even when your change did not cause it.
  Widen a tight timer margin, or give the fake a clock or a signal that the test controls.
  Do not add a retry.
- To try a command without speaking, follow [debug a build](docs/runbooks/debug-a-build.md).

## Tests

- The tests need no real Codex process, microphone or macOS permission.
  Speech recognition, the App Server connection and desktop actions are protocols that the tests replace, for example with `FakeCodexAppServerTransport`.
- A fake that waits must suspend, on a continuation or a gate such as `Arrival` or `SleepGate`.
  Never poll with `try? await Task.sleep` in a loop that ignores cancellation: it spins in a cancelled task and can stop the whole suite on CI ([investigation](docs/investigations/ci-test-stall.md)).
- Tests run inside the app, so guard code that shows a window or makes a sound with `UnitTestHost.isActive`.
- A suite that touches `UserDefaults` uses its own suite name and calls `removePersistentDomain`.
- New behavior gets tests in the style of the suites around it.
  A routing change extends the matrix in `CommandRouterTests`.

## Code

- Wrap every SwiftUI button and menu action in `deferredAction { ... }`.
  An action that removes its own view crashes in `MainActor.assumeIsolated`.
- Set `sizingOptions = []` on every `NSHostingView`, and never let SwiftUI size a window ([investigation](docs/investigations/swiftui-window-sizing-crash.md)).
- Put text into other apps by paste, or through accessibility values in `lorelei.set_text`.
  Never type it character by character, because Japanese input methods corrupt it (`SPEC.md` 4.3).
- Never change the bundle identifier `dev.taishi.lorelei`.
  Every macOS permission belongs to it.
- Xcode picks up new files under `Lorelei/` and `LoreleiTests/` by itself, so do not edit `project.pbxproj` to add one.
- Analytics carry counts, durations, statuses and coarse labels, and never transcripts, conversation text, screen content or file paths.
  `LoreleiAnalyticsTests` pins the event names, so update it when you add an event.
- Do not add a confirmation before a voice command ([ADR 0003](docs/adr/0003-run-commands-without-confirmation.md)).

## Working in this repository

- The stop-time review gate (`/codex:setup`) is enabled.
- Write commit messages in English, with one logical change in each commit.
  End them with the Co-Authored-By trailer of the agent.
- Use the plain dash '-', never an em dash or an en dash, and ' for quotes in prose and UI text.
- After a Codex CLI upgrade, follow [the upgrade runbook](docs/runbooks/upgrade-codex-cli.md).
- To release, follow [the release runbook](docs/runbooks/release.md).
