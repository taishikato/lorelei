# Lorelei

![CI](https://github.com/taishikato/lorelei/actions/workflows/ci.yml/badge.svg)

<img width="2560" height="1440" alt="Image" src="https://github.com/user-attachments/assets/5391ce6f-bdfd-4475-b0a9-42ac5d21923f" />

Lorelei is an open-source, local-first voice control layer for your Mac.
Hold `Control + Option` and speak to control your Mac, or hold `Control + Shift` to dictate cleaned-up text into any app.
Speech recognition runs on-device, and the transcript goes to [OpenAI Codex](https://developers.openai.com/codex) (`codex app-server`, gpt-6.1-terra) on your existing ChatGPT subscription.
No separate API bill, no cloud middleman of Lorelei's own.

While nobody talks to it, Lorelei is only an icon in the menu bar.
While it works, a small toolbar at the top of your screen shows what it does, and a waveform capsule sits next to your cursor while it listens.
There is no chat window to babysit.

## Modes

| Mode | Hotkey | What it does |
|------|--------|--------------|
| Desktop actions | Hold `Control + Option`, speak, release | Codex operates the Mac: opens apps, clicks UI, fills text, screenshots when needed |
| Dictate | Hold `Control + Shift`, speak, release | Raw transcript pastes into the frontmost app, then upgrades in place if still untouched |
| Edit | Select text, then hold `Control + Shift` and speak an instruction | Rewrites the selection in place (clipboard fallback if the selection moved) |
| Ask | Hold `Control + Option` and ask a question | Answers about the screen, or about the current selection without a screenshot |

See [Talking to Lorelei](#talking-to-lorelei) for the full reference, Stop / approval behavior, and kill-switch defaults.

## What it looks like

- Hold `Control + Option` and speak. A glass capsule with a live waveform appears next to your cursor while Lorelei listens.
- Release the key. Your words are transcribed fully on-device and sent to Codex immediately. No confirmation dialog.
- A glass capsule at the top-center of your screen shows live status during a run: `Listening…`, `Transcribing…`, the tool currently running, or `Needs approval`.
- Click the capsule to expand it: you see the live response stream, current tool activity, a Stop button, and approval buttons when Codex asks for one.
- The expanded toolbar is a chat-style conversation panel, which you open from the menu bar with **Agent > Open Agent Window…**: your requests and Lorelei's answers appear as message bubbles, and a text field at the bottom lets you type a request instead of speaking.
- Hover the latest user message between turns to edit it inline and resend, without repeating yourself out loud.
- Completion and failure are announced with a sound cue and a one-sentence spoken summary.

Example: say 'Open TextEdit and type hello world', and Lorelei foregrounds TextEdit, reads its accessibility tree, creates a document if needed, and types the text, narrating its progress in the toolbar stream.

## Requirements

| Requirement | Version |
|-------------|---------|
| macOS | 26 (Tahoe) or later, Apple Silicon |
| Xcode (to build) | 26 or later |
| Codex runtime | ChatGPT for macOS with its bundled Codex CLI, or Codex CLI 0.142.x or later |
| Codex auth | Sign in to ChatGPT, or run `codex login` for a standalone CLI |

Lorelei talks to `codex app-server` over stdio.
When ChatGPT.app is installed, Lorelei prefers its bundled Codex CLI so both apps use the same OpenAI-distributed runtime.
An explicitly configured executable remains the highest-priority choice, and PATH, Homebrew, npm, and nvm Codex installations remain supported fallbacks.
The official Computer Use integration additionally requires the ChatGPT-managed plugin described below.

## Install and run

### Download

Download the latest signed and notarized DMG from [GitHub Releases](https://github.com/taishikato/lorelei/releases/latest).
It installs without a Gatekeeper warning; drag Lorelei to Applications.
Lorelei can also check for updates from Settings -> General -> Check for Updates.

### Build from source

```bash
git clone https://github.com/taishikato/lorelei.git
cd lorelei
open Lorelei.xcodeproj
```

Build and run the `Lorelei` scheme from Xcode (`Cmd+R`).
Debug builds are signed with your Apple Development certificate so that macOS permission grants survive rebuilds; select your own team in Signing settings on first build.

### First-run setup

Fresh installs walk through a first-run onboarding flow: welcome -> permissions -> an optional first project.
Afterwards, permissions and settings live in the Lorelei Settings window, opened from the Lorelei icon in the menu bar.
The settings window also opens automatically if permissions go missing.

Lorelei needs these permissions and approvals, all granted to the single Lorelei app:

1. **Microphone** - to hear you.
2. **Accessibility** - to read UI trees and press buttons.
3. **Screen Recording** - for the screenshot fallback when an app exposes poor accessibility data.
4. **Screen Content Picker** - a one-time approval used by screen questions.

Each conversation is a session of an agent in a **project** (a folder) or in **General** (no folder).
A project's folder is Codex's working directory for file and shell commands; add projects in onboarding or in Settings under Agents & Projects.
General runs in your home folder and is meant for desktop tasks and questions.

### Talking to Lorelei

- Hold `Control + Option`, speak, release.
- Hold `Control + Shift`, speak, and release to dictate into the frontmost app.
  The raw transcript appears immediately, then Lorelei upgrades it in place when cleanup finishes only if the text is still untouched.
- Select text first and Lorelei switches to edit mode: hold `Control + Shift` and speak an instruction ('make this shorter', 'make it formal') and the selection is rewritten in place.
  If the selection changed while Codex was rewriting, the result lands on the clipboard instead.
- Commands like 'open …', 'click …', 'type …' become desktop actions.
- 'What's on my screen?' style questions capture the screen and answer.
  With text selected, questions like 'what does this mean?' are answered about the selection instead - no screenshot taken.
- Git and coding requests ('what changed?', 'update the readme') run in the selected project's folder; git status, diff, tests and edits ask you to select a project when General is selected.
- Prefer typing? Open the conversation panel from the menu bar with **Agent > Open Agent Window…**. It has a text field; press Return to send the message through the same pipeline as voice.
- Turn on **Conversation history** in Settings to save transcripts and answers to a local file (`~/Library/Application Support/Lorelei/history/`); the View button opens a history window with past conversations.
- Press **Stop** in the expanded toolbar to interrupt a run. The toolbar shows 'Stopping…' until Codex has ended the turn; anything you say meanwhile runs right after it.
- When Codex flags an action as risky, the toolbar auto-expands with Accept / Decline buttons and announces 'Needs approval'. That approval bridge is the only gate; routine commands run without confirmation.

To restore format-first dictation, run `defaults write dev.taishi.lorelei LoreleiDictationRawInsertFirstDisabled -bool true` and restart Lorelei.
To disable selection edit mode, run `defaults write dev.taishi.lorelei LoreleiEditModeDisabled -bool true` and restart Lorelei.
Electron apps (Slack, Claude, ChatGPT, VS Code, ...) keep their accessibility tree dormant by default; Lorelei enables it automatically (via Electron's `AXManualAccessibility`) the first time you dictate into one, so in-place cleanup and edit mode work there too.

## How it works

Lorelei transcribes your speech on the Mac and sends the text to a local `codex app-server` process.
Codex then acts through the Computer Use plugin or through Lorelei's own `lorelei.*` accessibility tools.
[ARCHITECTURE.md](ARCHITECTURE.md) describes the pipeline, and [SPEC.md](SPEC.md) describes the behavior in detail.

### Computer Use

Lorelei prefers the official Codex Computer Use plugin for desktop actions when ChatGPT.app is installed, Computer Use has been enabled there at least once, and the ChatGPT or Codex app is running, so its helper and macOS permissions are available.
Lorelei never bundles or redistributes the proprietary plugin; it only points Codex at the installation managed by ChatGPT.app.
If the plugin is absent or unavailable, Lorelei automatically falls back to its in-house `lorelei.*` accessibility tools.
You can force that fallback with `defaults write dev.taishi.lorelei LoreleiComputerUseDisabled -bool true` and re-enable automatic selection with `defaults delete dev.taishi.lorelei LoreleiComputerUseDisabled`.
During a Computer Use action, use the plugin's on-screen indicator or Esc, or Lorelei's Stop button, to interrupt the run.

## Contributing

Contributions are welcome under the [MIT License](LICENSE).
Start with [CONTRIBUTING.md](CONTRIBUTING.md).

## Known limitations

- **English only for now.** Japanese speech is currently mis-transcribed as English phonetics; ja-JP model installation and locale selection are planned follow-ups.
- One active turn at a time; you cannot run multiple requests concurrently.
- Apps with poor accessibility support depend on the screenshot fallback, which is slower and less precise.
- Official Computer Use availability depends on ChatGPT.app's managed plugin layout; Lorelei falls back automatically if discovery fails after an update.

## Privacy

- Audio never leaves your Mac; transcription is fully on-device.
- Transcripts, selected text, accessibility-tree text, and screenshots are sent to OpenAI through your Codex account, subject to its data controls.
- Release builds send anonymous usage stats (event names, counts, durations) to PostHog so I can see what's used; never transcripts, screen content, or file paths. Debug builds send nothing.

## Acknowledgements

Lorelei started from [farzaa/clicky](https://github.com/farzaa/clicky) codebase.
