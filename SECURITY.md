# Security Policy

## Scope & Threat Model

**Gemini Worker MCP** is a local-only macOS automation bridge between standard stdio MCP clients and the official **Gemini macOS desktop app** (`com.google.GeminiMacOS`).

### What Gemini Worker Does
- Runs locally with **zero network listeners** (SQLite queue + stdio JSON-RPC + Darwin notifications only).
- Uses macOS **Accessibility APIs** exclusively against `com.google.GeminiMacOS` windows to submit prompts, read responses, monitor usage limits, and optionally assist with command confirmation cards.
- Stores runtime state (`settings.json`, `queue.sqlite`, `rules.json`, `usage.json`, `ready.json`) inside `~/Library/Application Support/Gemini Worker/` (`0700` dir / `0600` files) and logs inside `~/Library/Logs/Gemini Worker/` (`0700` dir / `0600` file).
- Treats all Gemini replies (`answer`) as **untrusted text** — callers must review outputs before executing commands or committing changes.

### Security Defaults & Guardrails
1. **Marked Local Scripts (`# gemini-worker:run`) Are Opt-In (`false` by Default)**:
   - Disabled by default to prevent indirect prompt injection from untrusted repositories from triggering local `/bin/zsh` execution.
   - Even if you enable *Auto-allow all Gemini command cards*, local marked scripts remain gated behind a separate explicit opt-in toggle (`autoApproveMarkedScripts`) and always respect `reviewCommands`.
   - Local script executions run in an isolated process group (`POSIX_SPAWN_SETPGROUP`) with bounded output capture and full process-group termination (`SIGTERM` → `SIGKILL`) on timeout.
2. **No Automatic Unblocking**:
   - `clear_blocker` requires explicit boolean `confirm_clear: true` (strictly validated as JSON boolean, rejecting numeric truthy values) and never clicks Send or approves macOS system permission sheets.
3. **No Automatic Resend on Ambiguity**:
   - If the worker crashes or is interrupted between pressing Send and observing confirmation, the job is marked `unconfirmed` and never automatically resent (`recover_answer` is strictly read-only).
4. **Symlink Escape Prevention**:
   - Task `project` paths are canonicalized (`resolvingSymlinksInPath()`) and re-verified against the attached Task folder both at plan time and immediately before dispatch.
5. **No Credential Scraping**:
   - Gemini Worker never reads Google cookies, OAuth tokens, or Keychain entries belonging to Gemini.app, and never patches or injects code into Gemini.app.

### Optional External Service Notice (Jev)
- The optional **Jev** command-review integration (`App/JevReview.swift`, adapted from `vorojar/gemini-ax`) is **disabled by default** (`jevEnabled = false`). Only when explicitly enabled by the user with a local `TYPESAFE_API_KEY` does it send unmatched command strings to `https://api.typesafe.ai/v1/systemone` for safety scoring.

## Reporting a Vulnerability

Please **do not** report security vulnerabilities through public GitHub issues.

Instead, use GitHub **Private Vulnerability Reporting** (Security tab → *Report a vulnerability*) or contact the maintainer directly via the email listed in git commit history. Include:
- Affected version (`GeminiWorker --version`)
- Reproduction steps and impact assessment
- Any suggested mitigation
