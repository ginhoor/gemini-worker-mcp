# `gemini-worker` — Native DSH (DeepSeek Harness) Relay Extension

Connects **DeepSeek Harness (`dsh`)** to `/Applications/Gemini Worker.app` using DSH's native **Cordis plugin runtime** (`systemPrompt.context` + `commands.register`) and filesystem skills—without fabricating non-existent external shell hook formats.

## What's Included

- **Native Cordis Plugin (`~/.dsh/local-plugins/gemini-worker-relay/`)**:
  - Mounted non-destructively in `~/.dsh/cordis.patch.yml` inside a managed marker block (`# >>> gemini-worker-relay >>>` ... `# <<< gemini-worker-relay <<<`), preserving all existing user patches.
  - Registers `/gemini-worker-relay` and `/gemini-worker-off` native slash commands via `ctx.commands.register(...)` (when `commands` is active in the profile).
  - Registers an O(1) dynamic `ctx.systemPrompt.context(...)` provider (`interpolate: false`) that reads `~/Library/Application Support/Gemini Worker/relays/<session_key>.json` directly in-process:
    - Zero subprocess overhead when relay mode is off.
    - Automatically skips subagent sessions (`delegationDepth > 0`) so relay subagents never recurse.
    - When active, injects DSH-native delegation guidance (`subagent(name="gemini-worker-relay", ...)`, waking idle relay subagents via `send_message`, zero-token `GeminiWorker watch`, and safety guardrails).
- **Filesystem Skills (`~/.dsh/skills/`)**:
  - `gemini-worker-relay` — skill-level relay configuration & delegation protocol (works immediately even before restarting a running DSH profile).
  - `gemini-worker-off` — disable relay mode for the current DSH session.

## Install & Uninstall

Requires macOS 14+ with `/Applications/Gemini Worker.app` installed and the `gemini-worker-project` MCP adapter configured in `~/.dsh/cordis.patch.yml` (see `GeminiWorker connect dsh`).

```sh
# Install DSH skills, local Cordis plugin, and non-destructive cordis.patch.yml entry
"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-plugin --target dsh

# Cleanly remove only Gemini Worker Relay's skills, local-plugin dir, and cordis.patch.yml marker block
"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-plugin --target dsh --uninstall
```

## Notes & Native DSH Boundaries

1. **Profile Restart for Cordis Plugin**: Filesystem skills (`~/.dsh/skills/`) are watched live, while `~/.dsh/cordis.patch.yml` plugin entries take effect the next time a DSH profile (`web`, `headless`, `acp`) boots.
2. **No Static `~/.dsh/agents/*.toml` Directory**: Unlike Codex or Claude Code, DSH manages subagents dynamically through `subagent` (`@deepseek-ai/dsh-tool-subagent`, `provider: "spawn"`) and `send_message` / `list_agents` (`@deepseek-ai/dsh-tool-subagent-control`), enabled in `standard` / `ptc` presets and `headless` profile.
3. **Subagent Model Selection Policy**: Passing explicit `provider` / `model` to DSH's `subagent` tool requires `modelSelection: true` and an authorized route in the session's policy (`list_subagent_models`). When omitted or unauthorized, the subagent safely inherits the session's configured default route (e.g., `deepseek-flash`).
4. **Safety Boundaries**: `clear_blocker` is never called without explicit user confirmation; `unconfirmed` jobs are never resent (read-only `recover_answer` only); Gemini responses are always treated as untrusted external output for independent verification.
