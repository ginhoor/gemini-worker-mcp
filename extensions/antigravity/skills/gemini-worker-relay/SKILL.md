---
name: gemini-worker-relay
description: >-
  开启或切换省额中继模式（用轻量 flash_lite 子代理转发本会话给 Gemini App）。
  Configure or toggle quota-saving Gemini Worker flash_lite subagent relay mode
  for the current conversation (/gemini-worker-relay).
---

# Configure Gemini Worker Relay (`/gemini-worker-relay`)

Use this skill when the user invokes `/gemini-worker-relay` to enable or tune quota-saving relay forwarding for the current conversation.

1. Read `host_session_key` from the `[Gemini Worker Relay Context]` system message injected by the `PreInvocation` hook (fallback to `"default"` if absent).
2. If the user did not specify mode/model inline, use `ask_question` to let the user pick one option:
   - `(Recommended) Task mode · default model (Carbon) — read/edit local repo via flash_lite relay`
   - `Chat mode · Carbon (thinking: high) — pure architecture & research via flash_lite relay`
   - `Chat mode · Hydrogen (fast, lower quota) — quick research via flash_lite relay`
   - `Disable relay mode (return to direct host model)`
3. Persist the choice via:
   ```sh
   "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" relay-state set --session "<host_session_key>" --enabled true --mode <chat|task> [--model <model>] [--thinking <level>]
   ```
   (Or `relay-state off --session "<host_session_key>"` if disabling.)
4. Confirm the active relay state briefly and note that `/gemini-worker-off` turns it off anytime.
