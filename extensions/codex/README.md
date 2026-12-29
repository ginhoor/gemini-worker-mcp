# `gemini-worker` — Native Codex Relay Extension

Connects **Codex CLI / Codex App** to `/Applications/Gemini Worker.app` with an isolated low-reasoning relay subagent, native `UserPromptSubmit` hook, and toggle skills so large primary conversation contexts are never re-billed on Gemini polling loops.

## What's Included

- **Custom Codex Subagent Role (`~/.codex/agents/gemini-worker-relay.toml`)**:
  - Automatically discovered by Codex (`spawn_agent(agent_type="gemini-worker-relay", fork_turns="none", ...)`).
  - Pins `model_reasoning_effort = "low"` and runs with `fork_turns="none"` (isolated context without inheriting full parent conversation history).
  - Leaves `model` unset by default so it works cleanly across all Codex accounts and providers; you can optionally uncomment `model = "..."` in `~/.codex/agents/gemini-worker-relay.toml` with a fast slug from `codex debug models`.
- **Native `UserPromptSubmit` Hook (`~/.codex/hooks.json`)**:
  - Non-destructively merges a single `GeminiWorker relay-hook --harness codex` entry into `~/.codex/hooks.json` (preserving all existing hooks such as Orca or custom user hooks).
  - O(1) fail-open when relay is inactive (`{}`); emits Codex-native `hookSpecificOutput` (`hookEventName: "UserPromptSubmit"`, `additionalContext`) when active or when invoking `$gemini-worker-relay` / `/gemini-worker-relay`.
  - Automatically skips subagent turns (`agent_type` / parent thread metadata present) so relay subagents never recurse.
  - Instructs the primary agent to wake an existing idle relay subagent via `followup_task` (Codex's native wake tool, rather than `send_message` which does not wake idle Codex agents).
- **Skills (`~/.codex/skills/`)**:
  - `gemini-worker-relay` (`$gemini-worker-relay` / `/gemini-worker-relay`) — enable or switch relay mode (`task` / `chat`, model preset)
  - `gemini-worker-off` (`$gemini-worker-off` / `/gemini-worker-off`) — disable relay mode for the current Codex session

## Install & Uninstall

Requires macOS 14+ with `/Applications/Gemini Worker.app` installed and MCP connected (`GeminiWorker connect codex --write`).

```sh
# Install Codex relay role, skills, and UserPromptSubmit hook (non-destructive merge)
"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-plugin --target codex

# Cleanly remove only Gemini Worker's files and hooks.json entry
"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-plugin --target codex --uninstall
```

## Notes & Native Codex Boundaries

1. **Hook Trust Prompt**: Codex persists hook trust hashes in `~/.codex/config.toml` (`[hooks.state."..."]`). The installer intentionally never modifies `config.toml` or bypasses Codex's trust gate—on first interactive run after installation, approve/trust the new `UserPromptSubmit` hook in Codex when prompted.
2. **MCP Prerequisite**: Ensure `gemini_worker` MCP is configured in `~/.codex/config.toml` (`GeminiWorker connect codex --write`) and synced with `GeminiWorker sync-skills`.
3. **Safety Boundaries**: `clear_blocker` is never called without explicit user confirmation; `unconfirmed` jobs are never resent (read-only `recover_answer` only); Gemini responses are always treated as untrusted external output for independent verification.
