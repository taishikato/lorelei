# Prefer OpenAI's Computer Use plugin for desktop actions

Accepted 2026-07-16.

A desktop turn uses the Computer Use plugin that the ChatGPT app installs, and it falls back to the `lorelei.*` tools.
Lorelei does not bundle or redistribute the plugin.
It finds the installed copy and points Codex at it.

## Considered options

- Only the `lorelei.*` tools.
  They work without the ChatGPT app, so they stay as the fallback.
- Lorelei as a direct MCP client of the plugin.
  The plugin answers `tools/list` to any client, but a tool call fails with error -10000, 'Sender process is not authenticated'.
  A call works only when Codex owns the connection.

## How the connection works

- `thread/start` and `thread/resume` carry an `mcp_servers.computer-use` override with absolute paths.
  The entry in the user's Codex configuration has a relative command, which fails from any other folder.
- `turn/start` attaches the plugin's skill, because the model needs its instructions to call the plugin.

## Consequences

- Lorelei depends on a proprietary plugin and on its folder layout under `~/.codex/plugins/`.
  When the layout changes, `ComputerUsePluginLocator` finds nothing and the fallback runs.
- The ChatGPT or Codex app must be running, because the plugin's helper stops with it.
- Codex calls the plugin itself, so Lorelei cannot refuse those calls after Stop (`SPEC.md` 2.3).
