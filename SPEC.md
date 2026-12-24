# Lorelei spec

This document records how Lorelei behaves now, with the short reason that keeps a rule from being undone.
[ARCHITECTURE.md](ARCHITECTURE.md) says how the code is built, [README.md](README.md) is the user guide, and [docs/adr/](docs/adr/) holds the reasons behind decisions that are hard to reverse.
When a change alters a rule here, update the rule in the same PR.

## 1. Voice input

### 1.1 Shortcuts

- Hold Control+Option, speak, and release to send a command.
- Hold Control+Shift, speak, and release to dictate, or to edit the selected text (4).
- Only one recording runs at a time.
  Dictation does not start while a command turn or an approval is active, or while an earlier dictation is still being cleaned up or pasted.
  A command can start during that cleanup.
- While a shortcut is held, Lorelei polls the live modifier keys every 0.25 seconds.
  macOS disables the event tap when the main thread stalls, and the key-up it drops would otherwise leave Lorelei listening.

### 1.2 Speech recognition

- Recognition runs on the Mac with Apple's SpeechAnalyzer and `DictationTranscriber`, and audio never leaves the Mac ([ADR 0002](docs/adr/0002-recognize-speech-on-device.md)).
- The locale is the system's when `DictationTranscriber` supports it, and otherwise `en-US` or, when that is missing too, a locale it does support.
- Only English is supported.
  Japanese speech has come out as English words that sound alike ([issue 8](https://github.com/taishikato/lorelei/issues/8)).
- `DictationTranscriber` takes no key terms, so Lorelei cannot bias it toward a name.

## 2. Commands

### 2.1 Routing

`LoreleiCommandRouter` sends each command to the first route that matches, in this order.
The matching is English only.

| Order | Command | Route |
| --- | --- | --- |
| 1 | Contains a phrase such as 'what's on my screen', 'screenshot' or 'explain that', or ends with 'what is this' or 'is this right' | Screen question (2.4) |
| 2 | Contains 'status' | `git status` in the project |
| 3 | Contains 'diff', 'changes' or 'changed' | `git diff` in the project |
| 4 | Asks to run tests | Answers 'No test command configured.' |
| 5 | Starts with a question word, with a helper verb such as 'is', 'does' or 'isn't', or with 'do', 'don't' or 'have' and a pronoun, such as 'do you' | Codex, read-only |
| 6 | Has a word such as 'open', 'click', 'type', 'search' or 'browser' near the start | Desktop action (3) |
| 7 | Has a word such as 'fix', 'write', 'delete', 'install' or 'rename' near the start | Codex, workspace write |
| 8 | Anything else | Codex, read-only |

- Questions are matched before actions, so 'how do I delete this branch' runs read-only.
- 'Do', 'don't' and 'have' also start commands, such as 'do a google search', so they need a pronoun after them to count as a question.
  Known limit: 'do the updates fix it' gets workspace write, and 'have the browser tests finished' becomes a desktop action.
- An opening such as 'Lorelei,', 'please' or 'can you' is removed first, so 'can you open Notes' is an action.
  'Can't you open Notes' is a question and runs read-only.
- A command that matches nothing runs read-only.
- Without a selected project, `git status`, `git diff`, the test command and workspace writes ask for one.
  General runs in the home folder, which must never become writable through a voice command.

### 2.2 Turns

- A command starts at once, with no confirmation from Lorelei ([ADR 0003](docs/adr/0003-run-commands-without-confirmation.md)).
- Every turn runs on the model pinned in `CodexAppServerModel.turnModel`.
- Once Codex has started a turn, new speech or typed text steers it.
  Before that, and during a git command, the new words replace the running command.
- When a steer fails, its words start a new turn, unless the user has switched sessions.
- A command turn that runs for 300 seconds is interrupted.
- Typed text and speech take the same path.
- Editing the latest message sends it as a new message, because a Codex thread cannot rewind.
  The panel rewrites the old message only when nothing has answered it.

### 2.3 Stop

- Stop interrupts the turn and keeps the Codex process.
  The toolbar shows 'Stopping…' until the turn ends.
- Before Codex has started the turn, Stop closes the connection to Codex instead.
- From the moment of Stop, Lorelei refuses the turn's approval requests and its own `lorelei.*` tool calls.
- A command given after Stop waits for the stopped turn and then runs on the same connection.
- When the turn has not ended after 5 seconds, or the interrupt cannot be sent, Lorelei restarts Codex.
- Known limit: Codex calls Computer Use directly, so those calls can continue until Codex handles the interrupt.

### 2.4 Screen and selection questions

- With text selected in the frontmost app, the question is answered from the selection, and no screenshot is taken.
  The selection goes to Codex inside a fence that marks it as data, not instructions.
- A selection that is only white space, or longer than 8000 UTF-16 units, counts as no selection.
- With no selection, Lorelei captures the screen that holds the cursor, sends it with the question, and deletes the image file after the turn, also when the turn could not start.

### 2.5 Approvals

- Codex decides what needs an approval, and Lorelei shows each request of the current command turn with **Accept** and **Decline**.
  Lorelei never reuses an answer for a later request ([ADR 0006](docs/adr/0006-show-every-approval-request.md)).
- An accepted request for permissions lasts until the turn ends, because Lorelei grants it to Codex for the turn.
- Lorelei declines a request without showing it when the turn was stopped or replaced, and in dictation and edit turns, which need no tools.
- A new command that replaces the turn declines the request that is waiting.
- Speech during a pending approval does not hide the buttons once the steer is sent.

## 3. Desktop actions

- A desktop turn uses OpenAI's Computer Use plugin when the plugin is installed and the ChatGPT or Codex app is running ([ADR 0004](docs/adr/0004-prefer-official-computer-use.md)).
  Otherwise it uses the `lorelei.*` tools.
  Lorelei does not announce the change, because the turn works either way.
- The turn's Codex sandbox is read-only, so a shell command can write files only after the user accepts an approval.
- The prompt forbids driving the UI through shell commands or AppleScript.
- When Codex gives a bundle identifier, only the app with that identifier is matched or opened.
  Known limit: when that app is not installed, a URL in the same call still opens in the default browser.
- Otherwise a running app matches when its name equals the requested name or ends with it as whole words, so 'Safari' does not match Safari Technology Preview.
- An app that is not running is opened by its exact file name.
  A name that contains 'chrome' also tries Google Chrome.

## 4. Dictation and edit

### 4.1 Dictation

- The raw transcript is pasted into the app that was in front when the shortcut was pressed, and Codex cleans it up afterwards.
  Waiting for the cleanup made dictation too slow ([measurements](docs/investigations/dictation-latency.md)).
- The cleaned text replaces the raw text only when the raw text still ends exactly at the caret, unchanged.
  Otherwise the raw text stays.
- Codex is told to remove filler words, to fix punctuation, line breaks and clear recognition errors, and to keep the meaning and the language.
- The frontmost app's bundle identifier picks a style hint for email, chat, and code editors or terminals.
  An unknown app gets no hint.
- When the focused element clearly takes no text, or Command+V cannot be sent, the text stays on the clipboard and Lorelei says 'Copied to clipboard'.

### 4.2 Edit

- When text is selected as the shortcut is pressed, the speech is an instruction for that text.
- A selection longer than 8000 UTF-16 units is not edited.
  The speech is dictated instead, and the paste replaces the selection.
- The result replaces the selection only when the selected text still reads the same.
  Otherwise the result goes to the clipboard.
- The time limit for cleanup and edits is 10 seconds plus 1 second for each 100 characters, up to 60 seconds.

### 4.3 How text reaches other apps

- Dictation and edits land through the clipboard and Command+V, and the earlier clipboard is restored after a paste.
  Accessibility calls read the field and select the text to replace, and they never write the text ([ADR 0005](docs/adr/0005-insert-text-by-paste.md)).
- `lorelei.set_text` writes through accessibility values.
- Lorelei never types text character by character, because Japanese input methods corrupt it.
  Codex is told not to type text outside ASCII through Computer Use for the same reason.
- Electron apps keep their accessibility tree off until asked, so dictation, edits and selection questions turn it on when a read of the focused element fails ([investigation](docs/investigations/electron-accessibility.md)).
  The first replacement after an app launches can fail while the tree is built.

## 5. Agents, projects and sessions

- A session belongs to one agent and one project, or to General, which has no folder.
- A session keeps its Codex thread, so its conversation comes back after a restart.
- An agent's instructions are sent only when its session starts a new thread.
- When Codex says that a stored thread is gone, the turn starts a new thread and the panel says so.
  Any other failure keeps the stored thread, so a passing error never costs a conversation.
- Switching sessions interrupts the turn that is running.
- The last active agent cannot be archived.
- Agents, projects and sessions are stored in `~/Library/Application Support/Lorelei/agents.json`.

## 6. Feedback

- While nothing runs, Lorelei shows only its icon in the menu bar, so that it takes no room on the screen.
  Its menu opens the conversation panel, the history and the settings, and picks the project.
  Opening Lorelei again opens the conversation panel, because a full menu bar can hide the icon.
- During a run the toolbar at the top of the screen shows the state, and a capsule beside the cursor shows the waveform while Lorelei listens.
  A command opens the conversation panel, which stays open until the user closes it, so that the answer can be read.
- Lorelei plays no sound effects.
  The screen shows the state, and an approval request opens the panel.
- Lorelei speaks the first sentence of a result, up to 120 characters.
  **Read responses aloud** makes it speak the whole answer.
- Pressing Control+Option ends the speech.

## 7. Settings

These switches have no control in Settings.
Set one with `defaults write dev.taishi.lorelei <key> -bool true`.

| Key | Effect |
| --- | --- |
| `LoreleiComputerUseDisabled` | Desktop turns always use the `lorelei.*` tools |
| `LoreleiDictationRawInsertFirstDisabled` | Dictation waits for cleanup and pastes once |
| `LoreleiEditModeDisabled` | Selected text no longer turns dictation into an edit |

Codex is found in this order: the `codexExecutablePath` default, the ChatGPT or Codex app, `PATH`, Homebrew, and nvm.

## 8. Privacy

- Transcripts, accessibility text, selected text and screenshots go to OpenAI through the user's own Codex account.
- **Conversation history** is off by default.
  When it is on, messages are appended to `~/Library/Application Support/Lorelei/history/history.jsonl`, and the oldest are dropped once the file passes 5 MB.
- Release builds send PostHog event names with counts, durations, statuses and coarse labels, such as the category of the app.
  They never send transcripts, answers, screen content or file paths, and debug builds send nothing.
- **Check for Updates** asks GitHub for the latest release only when the user clicks it.
  Lorelei never downloads or installs an update.
