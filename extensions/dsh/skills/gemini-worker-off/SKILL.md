---
name: gemini-worker-off
description: >-
  关闭当前 DSH 会话的省额中继转发，恢复由主模型直接回复。
  Disable Gemini Worker subagent relay forwarding for the current DSH session
  (/gemini-worker-off) and return to direct host responses.
---

# Disable Gemini Worker Relay (DSH)

1. If the DSH Cordis plugin is loaded, `/gemini-worker-off` disables relay mode for the current DSH session directly.
2. When invoked as a skill fallback, run:
   ```sh
   "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" relay-state off --session "<session_key>"
   ```
   (use `"default"` if no explicit session key is present).
3. Confirm briefly that Gemini Worker relay mode is now disabled for this DSH session.
