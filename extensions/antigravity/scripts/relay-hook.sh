#!/bin/sh
# O(1) native PreInvocation hook dispatcher for Gemini Worker Relay.
# Fails open with {} if Gemini Worker.app is not yet installed.
BIN="/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker"
if [ ! -x "$BIN" ]; then
  BIN=$(command -v gemini-worker 2>/dev/null || true)
fi
if [ -n "$BIN" ] && [ -x "$BIN" ]; then
  exec "$BIN" relay-hook
fi
printf '{}\n'
exit 0
