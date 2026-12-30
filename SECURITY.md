# Security Policy

## Scope & Threat Model

**Gemini Worker MCP** is a local-only macOS automation bridge between standard stdio MCP clients and the official **Gemini macOS desktop app** (`com.google.GeminiMacOS`).

### What Gemini Worker Does
- Runs locally with **zero network listeners by default** (SQLite queue + stdio JSON-RPC + Darwin notifications only; the optional `mcp-http` remote gateway is strictly opt-in via explicit CLI invocation and never started by the menu-bar app).
- Performs an optional read-only **GitHub Releases version check** (`GET https://api.github.com/repos/ginhoor/gemini-worker-mcp/releases/latest`, conditional `ETag`, every 24h, cached in `update.json` at `0600`) to notify users of new releases; sends zero telemetry or user data, never downloads or self-replaces binaries, strictly allowlists `https://github.com/ginhoor/gemini-worker-mcp/` release URLs, and can be disabled completely in Settings (`"check_for_updates": false`) or via `GEMINI_WORKER_NO_UPDATE_CHECK=1`.
- Uses macOS **Accessibility APIs** exclusively against `com.google.GeminiMacOS` windows to submit prompts, read responses, monitor usage limits, and optionally assist with command confirmation cards.
- Stores runtime state (`settings.json`, `queue.sqlite`, `rules.json`, `usage.json`, `ready.json`, optional `relays/` and `remote-mcp.json`) inside `~/Library/Application Support/Gemini Worker/` (`0700` dir / `0600` files) and logs inside `~/Library/Logs/Gemini Worker/` (`0700` dir / `0600` file).
- Treats all Gemini replies (`answer`) as **untrusted text** — callers must review outputs before executing commands or committing changes.

### Security Defaults & Guardrails
1. **Marked Local Scripts (`# gemini-worker:run`) Are Opt-In (`false` by Default)**:
   - Disabled by default to prevent indirect prompt injection from untrusted repositories from triggering local `/bin/zsh` execution.
   - Even if you enable *Auto-allow all Gemini cards (pass-through)*, local marked scripts remain gated behind a separate explicit opt-in toggle (`autoApproveMarkedScripts`).
   - Gemini inline command, permission, and extension cards perform **zero secondary content validation**: decisions belong strictly to the user (pass-through auto-allow when enabled, or native manual approval directly in Gemini.app with no secondary Worker popup when disabled). Structural UI boundaries still never click macOS system sheets or interactive question cards.
   - `SafeAttachmentReader` protected secret-path checks apply strictly to local `--attach` file reads, never to Gemini inline command cards.
   - Local script executions run in an isolated process group (`POSIX_SPAWN_SETPGROUP`) with bounded output capture and full process-group termination (`SIGTERM` → `SIGKILL`) on timeout.
2. **No Automatic Unblocking**:
   - `clear_blocker` requires explicit boolean `confirm_clear: true` (strictly validated as JSON boolean, rejecting numeric truthy values) and never clicks Send or approves macOS system permission sheets.
3. **No Automatic Resend on Ambiguity**:
   - If the worker crashes or is interrupted between pressing Send and observing confirmation, the job is marked `unconfirmed` and never automatically resent (`recover_answer` is strictly read-only).
4. **Symlink Escape Prevention**:
   - Task `project` paths are canonicalized (`resolvingSymlinksInPath()`) and re-verified against the attached Task folder both at plan time and immediately before dispatch.
5. **No Credential Scraping**:
   - Gemini Worker never reads Google cookies, OAuth tokens, or Keychain entries belonging to Gemini.app, and never patches or injects code into Gemini.app.

### Optional Hardened Remote HTTP MCP (`GeminiWorker mcp-http`)
- **Disabled by default**: the menu-bar app never starts an HTTP listener. Only when a user explicitly runs `GeminiWorker mcp-http serve` does it bind to `127.0.0.1` (refusing non-loopback hosts unless `--allow-remote-bind` is explicitly passed).
- Designed to be fronted by **Tailscale Serve** (private tailnet, recommended) or **Tailscale Funnel** (public HTTPS), with 8 defense-in-depth layers: 192-bit hidden path prefix (silent empty `404`), stateless HMAC-SHA256 expiring sub-tokens (`gwt1.`, optional CIDR binding + instant JTI revocation, permanent master keys rejected on URL query strings), sliding-window per-IP Fail2Ban (5 failures / 5 min → 15 min ban), strict `Origin` rejection against CSRF/DNS Rebinding, `512 KiB` body / `64` session / `16` concurrency caps, token-fingerprint-bound `Mcp-Session-Id` + `readonly` scope enforcement, idle auto-shutdown watchdog (default 60 min), and `0600` redacted audit logging. See [docs/CONTRACTS_AND_LIMITS.md](docs/CONTRACTS_AND_LIMITS.md) for the full contract.

### Optional Loopback / Private Tailnet Pure-Go HTTP API Gateway (`gemini-worker-gateway`, Phase 2, v4.1.0+)
- **Disabled by default & strictly loopback / private Tailnet only**: distributed as an opt-in standalone pure-Go (`CGO_ENABLED=0`) binary (`gemini-worker-gateway`), never auto-started by `Gemini Worker.app`. Binds strictly to loopback (`127.0.0.1`, `::1`, `localhost`; default port `18489`), unconditionally hard-rejects non-loopback binds (`0.0.0.0`, `::`, LAN/WAN), `--allow-remote-bind`, `--funnel`, and `--tailscale funnel`, and supports only personal private Tailscale Tailnet proxying via `tailscale serve`. Intended strictly for personal self-use under Google Terms of Service and personal quota limits—never for public exposure or multi-user reselling.
- **Salted HMAC-SHA256 digested keys & tenant isolation**: credentials (`gw_sk_<key_id>_<secret>`) are stored only as salted digests in `<dataDir>/api-keys.json` (`0600`, fail-closed `503 registry_corrupt` on corruption), rejected on URL query strings (`401`), guarded by CIDR allowlists, fine-grained scopes (`chat`, `images`, `videos`, `media`, `jobs:read`, `usage:read`), bounded `IPFail2Ban` (4096-entry cap), per-key RPM/concurrency/UTC-daily/daily-media quotas, and strict `404 job_not_found` cross-key isolation (including hiding `'local'` CLI/MCP jobs).
- **Zero-host-filesystem sandbox, media verification & redaction**: `mode="task"`, local paths/attachments/`file://`, SSRF URLs, `# gemini-worker:run` directives, and outbound private/gateway keys are hard-blocked (`400`); media downloads enforce manifest SHA-256 allowlisting, `O_NOFOLLOW`, and streaming digest verification; host filesystem paths and credentials are redacted from HTTP responses and `<dataDir>/api-gateway.log` (`0600`). See [docs/API_GATEWAY_P2.md](docs/API_GATEWAY_P2.md) (legacy Phase 1 Swift fallback documented in [docs/API_GATEWAY_P1.md](docs/API_GATEWAY_P1.md)).

## Reporting a Vulnerability

Please **do not** report security vulnerabilities through public GitHub issues.

Instead, use GitHub **Private Vulnerability Reporting** (Security tab → *Report a vulnerability*) or contact the maintainer directly via the email listed in git commit history. Include:
- Affected version (`GeminiWorker --version`)
- Reproduction steps and impact assessment
- Any suggested mitigation
