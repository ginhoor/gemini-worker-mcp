# `gemini-worker` — Native DSH (DeepSeek Harness) Relay Extension

Connects **DeepSeek Harness (`dsh`)** to `/Applications/Gemini Worker.app` and the local loopback HTTP gateway (`http://127.0.0.1:18489`) using DSH's native **Cordis plugin runtime** (`systemPrompt.context` + `commands.register`) and filesystem skills—with zero `gemini_worker` stdio MCP schema overhead.

## What's Included

- **Native Cordis Plugin (`~/.dsh/local-plugins/gemini-worker-relay/`)**:
  - `index.mjs` — Cordis entrypoint mounted non-destructively in `~/.dsh/cordis.patch.yml` inside a managed marker block (`# >>> gemini-worker-relay >>>` ... `# <<< gemini-worker-relay <<<`), preserving all existing user patches.
  - `relay-core.mjs` — O(1) dynamic `ctx.systemPrompt.context(...)` provider (`interpolate: false`) and `/gemini-worker-relay` / `/gemini-worker-off` slash command handlers:
    - Strictly matches the current DSH session ID against `~/Library/Application Support/Gemini Worker/relays/<session_key>.json` with **zero implicit `default` fallback**.
    - Zero subprocess overhead when relay mode is off.
    - Automatically skips subagent sessions (`delegationDepth > 0`) so relay subagents never recurse.
    - When active, injects DSH-native HTTP-gateway delegation guidance (`subagent(name="gemini-worker-relay", ...)`, waking idle relay subagents via `send_message`, bounded long-poll `status --wait`, provenance badge `⟨Gemini·<mode>·<model>·job:<8-char>⟩`, and strict safety guardrails).
  - `gateway-client.mjs` — Zero-dependency loopback-only (`127.0.0.1` / `::1`) HTTP client for `gemini-worker-gateway` (`submit`, `followup`, `status` with `?wait_seconds=...`, `cancel`, `recover`, `answer`, `list`, `healthz`) with fail-closed `0600` key loading (`~/.config/gemini-worker/local-gateway.key`), default `no_callback: true` when no explicit `callback` is supplied (compatible with `require_callback: true` gateway keys), and zero-secret-leak redaction.
- **Filesystem Skills (`~/.dsh/skills/`)**:
  - `gemini-worker-relay` — skill-level relay configuration & local HTTP gateway delegation protocol (works immediately even before restarting a running DSH profile).
  - `gemini-worker-off` — disable relay mode for the current DSH session.

## Install & Uninstall

Requires macOS 14+ with `/Applications/Gemini Worker.app` and local `gemini-worker-gateway` running on `http://127.0.0.1:18489` with a `0600` API key file at `~/.config/gemini-worker/local-gateway.key`. No `gemini_worker` stdio MCP entry in `~/.dsh/cordis.patch.yml` is required.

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
4. **Safety Boundaries**: Loopback-only (`127.0.0.1` / `::1`); fail-closed on missing or world/group-readable key files; `clear_blocker` is never called without explicit user confirmation; `unconfirmed` jobs are never resent (read-only `recover` only); Gemini responses are always treated as untrusted external output for independent verification.
