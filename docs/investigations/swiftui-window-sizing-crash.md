# Why no SwiftUI view sizes a window

Lorelei crashed several times on macOS 26.5.2 on 2026-07-16 and 2026-07-17, right after a small message panel appeared or a window opened.

## Cause

`NSHostingView` can set its window's size limits from the SwiftUI content.
It does so inside the window's `updateConstraints` pass.
When the measurement changes the SwiftUI state, the view marks the same window's constraints as needing an update, and AppKit throws an exception.
`preferredContentSize` on `NSHostingController` crashed in the same way.

## Rules

- Set `sizingOptions = []` on every `NSHostingView`, and give the window its size yourself.
- Do not use `NSHostingController` for a window.
- For a window that must fit its content, use `WindowFittingHostingView`.
  It measures after layout and resizes the window on the next pass of the run loop.
- For a panel that only shows text, use AppKit, as `DictationHUD` does.
  With sizing off, `NSHostingView` gave the text widths that were too narrow.

## A wrong turn

One fix put the default options back on the two overlay views, because the waveform had stopped showing with `[]`.
The crash returned.
The waveform was missing for another reason: a plain `NSWindow` stays behind another app's full-screen window.
A non-activating `NSPanel` shows there, and `OverlayWindow` is one for that reason.
