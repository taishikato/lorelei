# Contributing

Thanks for helping with Lorelei.
This guide covers how to build, test, and land changes without tripping the project's sharp edges.

## Build and test

[AGENTS.md](AGENTS.md#build-and-test) has the build and test commands.
It is written for coding agents, and its rules apply to people too.
You can also open the Xcode project and use the `Lorelei` scheme.

## Before you change code

- Read the [code rules](AGENTS.md#code) and the [test rules](AGENTS.md#tests).
  Several of them prevent a crash or the loss of the user's macOS permissions.
- Read [SPEC.md](SPEC.md) for the current behavior, and [ARCHITECTURE.md](ARCHITECTURE.md) before you change a protocol or add a `lorelei.*` tool.
- When your change alters a fact in a document, update that document in the same PR.
  [AGENTS.md](AGENTS.md#where-project-knowledge-goes) says where each kind of fact goes.

## Pull requests

- Add tests for new behavior in the same style as neighboring suites.
- Keep CI green.
  For a change in behavior, also run the tests 3 times locally.
- Prefer small, reviewable diffs.

## Good first areas

Good starter work usually looks like:

- Docs fixes and clarifications in any document
- New scripted-fake tests around an existing seam
- Small UI polish in the toolbar / settings surfaces

Browse open issues on GitHub for labeled starter tasks rather than assuming a specific issue is free.
If nothing fits, open an issue describing the change before a large PR.
