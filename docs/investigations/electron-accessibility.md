# Why Lorelei turns on accessibility in Electron apps

Probed on 2026-07-16 and 2026-07-17, on macOS 26.5.2.

In Claude, ChatGPT, Slack and Cursor, the read of the focused element failed with `kAXErrorNoValue`.
Chrome's address bar and TextEdit gave every value and accepted every change that Lorelei needs.
Chrome and Electron share an engine, so the engine was not the limit.
Electron keeps the accessibility tree off until an assistive app asks for it.

Setting `AXManualAccessibility` to true on the app turned the tree on.
Claude, Cursor and Slack then gave the same values as Chrome.
ChatGPT was only seen failing right after the change, and its later state was not recorded.

## What to know when you change this

- The tree was not ready 150 ms after the change, and it was ready by the next probe, 5 seconds later.
  `AXAccessibilityWaker` tries again once and does not loop, so the first replacement in an app can fail.
- The app keeps its tree on until it quits, which costs it some work.
  Lorelei turns it on only after a read fails, never for every app.
- A write that reports success can leave the text unchanged in these apps ([ADR 0005](../adr/0005-insert-text-by-paste.md)).

Run the probe again with the URLs in [debug a build](../runbooks/debug-a-build.md).
