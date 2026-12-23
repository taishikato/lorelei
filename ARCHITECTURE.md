# Architecture

Lorelei is a voice-first macOS desktop assistant.
Hold a hotkey, speak, and on-device speech recognition hands the transcript to Codex (`codex app-server`), which drives the desktop through the Computer Use plugin or Lorelei's in-process `lorelei.*` dynamic tools.

This document orients contributors to the runtime pipeline, the three test seams, and the intentional extension point.
It is grounded in the code; if a detail is not here, prefer reading the named types over guessing.

## Pipeline

```
[hotkey hold] ──→ cursor capsule: liquid glass + live waveform
      │ release
      ▼
SpeechAnalyzer / DictationTranscriber (on-device STT, macOS 26)
      │ final transcript
      ▼
LoreleiCommandRouter (screen question / git / desktop action / Codex)
      │
      ▼
codex app-server subprocess (JSON-RPC 2.0 over stdio, model pinned in CodexAppServerModel)
      │ streams deltas, tool calls, approval requests → glass toolbar
      │ dynamic tool calls
      ▼
Lorelei.app executes in-process via lorelei.* tools:
  lorelei.foreground_app     bring an app or URL onscreen (handles Spaces)
  lorelei.desktop_snapshot   read the AX tree; elements get [eN] ids
  lorelei.desktop_action     press / focus / raise / open / select / showMenu by id
  lorelei.set_text           set text via AX values (IME-safe for non-ASCII)
  lorelei.screenshot         PNG fallback when the AX tree is not enough
```

Hotkey capture and the floating UI live in the companion / toolbar layer.
`BuddyDictationManager` owns the listen → transcribe path through a `BuddyTranscriptionProvider`.
Dictation and edits do not pass through the router: `SystemDictationController` owns them, with its own app-server process.
`CompanionManager` owns turn routing into Codex and the dynamic-tool handler that answers App Server tool calls.

## Three seams

Production code depends on protocols so tests never need a real microphone, a real `codex` process, or granted TCC permissions.

| Seam | Abstracts | Production implementation | Test stand-in |
|------|-----------|---------------------------|---------------|
| `BuddyTranscriptionProvider` | Streaming speech-to-text backends | `SpeechAnalyzerTranscriptionProvider` | No dedicated `Fake*` provider type today; factory coverage lives in `SpeechAndStoresTests`, and streaming-session fakes such as `RecordingTranscriptionSession` appear where audio plumbing is under test |
| `CodexAppServerTransporting` | JSON-RPC line transport over stdio | `CodexAppServerStdioTransport` | `FakeCodexAppServerTransport` (and related scripted transports in `LoreleiTests/TestSupport.swift`) |
| `DesktopActionExecuting` | AX snapshot, element actions, text setting, screenshots | `AXDesktopActionExecutor` | `FakeDesktopActionExecutor` |

New behavior that touches one of these surfaces should stay behind the protocol and extend the existing scripted-fake style.

## Dynamic tools: the extension point

The `lorelei.*` App Server dynamic tools are the extension point for desktop capability.
Add a tool here instead of building a plugin system ([ADR 0001](docs/adr/0001-run-desktop-tools-in-the-app.md)).

Declaration, routing, and execution:

1. **Declare** a `CodexAppServerDynamicToolSpec` (name + `lorelei` namespace + JSON Schema) in the matching suite:
   - Desktop AX tools: `CodexAppServerDesktopToolSuite.toolSpecs()`
   - Foreground / Spaces: `CodexAppServerDesktopForegroundTool.spec`
2. **Register** a new suite in `CompanionManager`, both in `runCodexAppServerTurnOnce`, which command turns use, and in `dynamicToolSpecsResolver`.
   A tool added to an existing suite needs no change here.
   Codex takes tools only when a thread starts, so an existing session never sees a new tool.
3. **Route and execute** in the `dynamicToolHandler` closure:
   - `foreground_app` → `CodexAppServerDesktopForegroundTool.handle`
   - other `lorelei.*` desktop tools → `CodexAppServerDesktopToolSuite.handle`, which calls into `DesktopActionExecuting`

Qualified names Codex sees are `lorelei.<tool>` (for example `lorelei.desktop_snapshot`).

A tool call from a turn that was stopped or replaced must change nothing.
The handler gets `isTurnCurrent`, and it asks again right before each change to the desktop.

## Desktop actions

`ComputerUsePluginLocator` finds the Computer Use plugin that the ChatGPT app installed, and `CompanionManager` adds its MCP server when a thread starts or resumes, and its skill to each desktop turn.
The `lorelei.*` tools are always registered.
`CodexAppServerDesktopForegroundTool` handles `foreground_app`, and `AXDesktopActionExecutor` does the work of the others.
`SPEC.md` 3 has the rules, and [ADR 0004](docs/adr/0004-prefer-official-computer-use.md) has the reasons.

## Text input

- **Dictation and edits.** `AXDictationTextReplacer` and `AXDictationSelectionEditor` select the text to replace and check the selection.
  `DictationPasteInserter` then pastes.
- **`lorelei.set_text`.** `AXDesktopActionExecutor` writes the accessibility value of the field.

`SPEC.md` 4.3 has the rules, and [ADR 0005](docs/adr/0005-insert-text-by-paste.md) has the reasons.

## Windows

AppKit owns the size of every window.
A SwiftUI view that sizes its window crashes the app, so read [the investigation](docs/investigations/swiftui-window-sizing-crash.md) before you add a window or a panel.
