# Insert dictated and edited text by paste

Accepted 2026-07-14 for dictation, and extended to replacements and edits on 2026-07-17.

Lorelei puts the text on the clipboard, sends Command+V to the target app, and restores the clipboard.
To replace text, it first selects the range through accessibility and checks that the selection reads back as the expected text.

## Considered options

- Write the text through accessibility.
  Rich editors in Electron apps report success and keep the old text.
  Reading the value back does not help, because Chrome can return a stale value after a write that worked.
- Type the text as key events.
  Input methods corrupt it, Japanese ones in particular.
  Command+V is one key command, so it does not have this problem.
- Choose a method per app.
  Paste works in native, browser and Electron editors, so a list of apps would add upkeep and no benefit.

## Consequences

- The text is on the clipboard for a moment, where a clipboard manager can record it.
- The user can move the selection between the check and the paste.
- A log line that says an edit was applied does not prove that it was.
  Check the result on the screen when you change this path.
- `lorelei.set_text` still writes through accessibility, because Codex reads the field again after the write.
