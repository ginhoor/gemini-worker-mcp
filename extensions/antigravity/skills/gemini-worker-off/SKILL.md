---
name: gemini-worker-off
description: >-
  Disable Gemini Worker subagent relay forwarding for the current conversation
  (/gemini-worker-off) and return to direct host model responses.
---

# Disable Gemini Worker Relay (`/gemini-worker-off`)

1. Read `host_session_key` from the `[Gemini Worker Relay Context]` system message injected by the `PreInvocation` hook (fallback to `"default"` if absent).
2. Run:
   ```sh
   "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" relay-state off --session "<host_session_key>"
   ```
3. Confirm briefly that Gemini Worker relay mode is now disabled for this conversation.
