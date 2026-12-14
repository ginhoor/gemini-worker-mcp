# `gemini-worker` — Native Antigravity Plugin for Gemini Worker MCP

Connects **Antigravity App (2.0)**, **Antigravity IDE**, and **`agy` CLI** to `/Applications/Gemini Worker.app` (official Gemini macOS desktop app via native Accessibility APIs — **zero reverse-engineered private APIs, zero cookie/token scraping, zero Python runtime dependencies**).

## What's Included

- **MCP Server (`mcp`) + SEP-1865 Live Panel**: Exposes all 10 standard tools plus the interactive **Gemini Worker** side panel (`ui://gemini-worker/panel.html`) showing real-time queue status, 5h/weekly usage bars, recent job history, and 2-step confirmed blocker recovery.
- **Quota-Saving `flash_lite` Relay Subagent (`agents/gemini-worker-relay.md`)**: Offloads MCP dispatch, `followup` continuation, and waiting/polling into an isolated ~2K `flash_lite` context so the primary conversation's flagship quota is preserved.
- **O(1) Native `PreInvocation` Hook (`hooks.json`)**: Runs the compiled Swift binary (`GeminiWorker relay-hook`) only at `invocationNum == 0` on root conversations, automatically reusing the idle relay `subagent_id` across turns when relay mode is enabled.
- **Slash Skills**:
  - `/gemini-worker-relay` — enable or switch relay mode (`task` / `chat`, model preset)
  - `/gemini-worker-off` — disable relay mode for the current conversation
  - `gemini-worker` — standard delegation & parallel multi-track workflow skill

## Install

Requires macOS 14+ with `/Applications/Gemini Worker.app` installed.

```sh
# Direct from GitHub
agy plugin install https://github.com/ginhoor/gemini-worker-mcp/tree/main/extensions/antigravity

# Or from a local clone
agy plugin install ./extensions/antigravity

# Or via the built-in CLI (installs Antigravity and/or Claude Code relay)
"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-plugin --target antigravity
```

Validate anytime with:

```sh
agy plugin validate --strict extensions/antigravity
```
