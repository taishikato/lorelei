# Run the desktop tools inside the app, as App Server dynamic tools

Accepted 2026-07-02.

Codex reaches Lorelei's desktop tools as `lorelei.*` dynamic tools, on the JSON-RPC connection that already carries the turn.
Lorelei.app runs each call in its own process, so macOS grants Accessibility and Screen Recording to one app.

## Considered options

- An MCP server as a small command-line program that forwards calls to the app over a local socket.
  This was the first design.
  It adds a second process and a socket protocol, and it does nothing that a dynamic tool on the existing connection cannot do.
- A separate plugin system for desktop tools.
  It is deferred, because a new tool in the existing suite covers every need so far.

## Consequences

- Dynamic tools are an experimental App Server field, so a Codex upgrade can change them.
  Follow [the upgrade runbook](../runbooks/upgrade-codex-cli.md).
- Codex accepts dynamic tools only when a thread starts, and restores them itself when the thread resumes.
- The bundle identifier `dev.taishi.lorelei` must never change, because every macOS permission belongs to it.
