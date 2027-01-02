# Pure Go Intranet HTTP API Gateway (Phase 2)

> **Architecture Decision (Option 1)**: The HTTP API Gateway is implemented as an independent pure-Go module under [`gateway/`](../gateway) (`gemini-worker-gateway`), while Swift `Gemini Worker.app` remains dedicated to macOS Desktop Accessibility execution, SQLite WAL queue consumption, Google Flow MCP upstream orchestration, local CLI, and stdio MCP.

> **Opt-In & Personal Self-Use Boundary**: `gemini-worker-gateway` is **strictly opt-in** (never started by `Gemini Worker.app`), binds **loopback only** (`127.0.0.1` / `::1`), and supports **personal private Tailscale Tailnet (`tailscale serve`) only** — public internet exposure (`0.0.0.0`, `tailscale funnel`, public reverse proxies), multi-user sharing, or commercial reselling are strictly prohibited. All usage remains subject to Google / Gemini Terms of Service and your personal account quota limits.

## 1. Swift `APIGatewayServer.swift` Disposition

| Component | Status in P2 | Rationale |
| --- | --- | --- |
| `Gemini Worker.app` (Menu-Bar Desktop Runner + stdio MCP) | **Active / Unchanged** | Owns Accessibility UI automation, Google Flow upstream, SQLite WAL consumption, and non-`local` `# gemini-worker:run` fail-closed protection. Opens **zero** listening network ports by default. |
| `gateway/` (`gemini-worker-gateway`, pure Go) | **Primary P2 HTTP/SSE/Media Gateway** | Uses `net/http` (`http.Flusher` SSE + `http.ServeContent` native HTTP Range 206 streaming for 256 MiB+ videos), pure-Go `modernc.org/sqlite` dual-pool WAL access (read-only pool with `query_only=ON` = zero steady-state write locks), and graceful `SIGTERM` drain. |
| `App/APIGatewayServer.swift` (`GeminiWorker api-gateway`) | **Deprecated Legacy Phase 1 Fallback (Default Off)** | Retained temporarily behind explicit CLI invocation only so existing P1 tests and instant rollback stay intact during P2 soak. Never starts automatically, so `127.0.0.1:18489` never conflicts with `gemini-worker-gateway`. Planned for removal after P2 production soak. |

## 2. Security Baseline (100% P1 Inherited + P2 Hardening)

- **Loopback-Only Binding & Funnel Hard-Reject**:
  - Defaults to `127.0.0.1:18489`. Only `127.0.0.1`, `::1`, and `localhost` are accepted.
  - Non-loopback bindings (`0.0.0.0`, `[::]`, LAN/WAN IPs), `--allow-remote-bind`, `--funnel`, and `--tailscale funnel` fail closed at startup (exit code `1`).
  - Only private tailnet-only reverse proxying via `tailscale serve` is supported.
- **Anti-Spoofing Proxy Headers & Bounded `IPFail2Ban`**:
  - `X-Forwarded-For` and `X-Real-IP` are completely ignored by default.
  - Only when `--trust-proxy` is explicitly set **and** the TCP peer is loopback (`127.0.0.1` / `::1`), all `X-Forwarded-For` headers are merged in order and the **rightmost valid IP** is extracted (`X-Real-IP` is always ignored).
  - `IPFail2Ban` enforces `5` auth failures in `5 min` → `15 min` `403 ip_temporarily_banned`, with lazy expiry and a strict in-memory entry cap of **`4096`** to prevent OOM DoS.
- **Multi-Key Salted HMAC-SHA256 Store (`api-keys.json`, 100% P1 Compatible)**:
  - Zero plaintext secrets on disk: `<dataDir>/api-keys.json` (`0600`) and `<dataDir>/api-keys.lock` (`0600` with `flock`) persist only a random 128-bit `salt` and `HMAC-SHA256(salt, secret)` compared in constant time (`hmac.Equal`).
  - Corrupt or unreadable `api-keys.json` fails closed (`503 registry_corrupt`) without ever falling back to stale cached keys.
  - **Scope Policy** (default least-privilege when `--scopes` is omitted: `chat,jobs:read,usage:read`):
    - `chat`: `/v1/chat/completions`, `POST /v1/jobs` (`kind=ask`), job cancel
    - `images`: `/v1/images/generations`, `POST /v1/jobs` (`kind=generate_image`), job cancel & own media download
    - `videos`: `/v1/videos/generations`, `POST /v1/jobs` (`kind=generate_video`), job cancel & own media download
    - `media`: P1 compatibility umbrella granting both `images` and `videos`
    - `jobs` / `local_jobs`: **loopback-only** local async job orchestration (`mode=task` with existing local `project`, Orca callbacks, `dry_run`, task `followup`, `cancel --force`, interactive `answer`, read-only `recover`, plus implies `jobs:read`). Any non-loopback peer, `X-Forwarded-For` / `Forwarded` / `Tailscale-User-*` proxied request, or non-`jobs` key calling `mode=task` or registering a `callback` is unconditionally rejected with **`403 Forbidden`**.
    - `jobs:admin`: explicit **loopback-only** operator scope for cross-key inspection (`GET /v1/jobs?all=true`) and management (never granted by default).
    - `jobs:read` / `read`: job list/get/long-poll & own media download (`read` also grants `usage:read`)
    - `usage:read`: `GET /v1/usage`
    - A `chat`-only key calling `/v1/images/generations` or `/v1/videos/generations` is unconditionally denied with **`403 insufficient_scope`**.
  - Enforces per-key `allowed_cidrs`, `rpm_limit`, `max_concurrent_jobs`, `daily_job_quota`, atomic UTC `daily_media_quota` (`429 key_quota_exceeded` + `Retry-After`), and optional per-key `require_callback` (`true` rejects `/v1/jobs` and `/v1/jobs/{id}/followup` with `400 callback_required` unless an explicit/inherited `callback` or explicit `no_callback: true` is present; see [`deploy/api-keys.example.json`](../deploy/api-keys.example.json)).
- **Zero-Existence-Side-Channel Tenant Isolation (`404`)**:
  - Every job query, list, long-poll, cancel, `X-Gemini-Parent-Job-Id` follow-up, and media download filters strictly on `owner_key_id`.
  - Cross-key access and local CLI/MCP jobs (`owner_key_id = 'local'`) always return **`404 job_not_found`** identically to nonexistent job IDs.
- **Scoped Idempotency & Replay Disconnect Safety**:
  - Scoped to `<key_id>:<sha256(endpoint:idempotency_key)>`.
  - Reusing an `Idempotency-Key` with a different canonical payload returns **`409 idempotency_key_conflict`**.
  - When an idempotent replay connection disconnects early, it **never** cancels the original caller's shared in-flight job.
- **Hard-Blocked Dangerous Capabilities & Outbound Redaction**:
  - Blocks `mode=task`, `kind=task`, `project`, `folder`, `attachments`, `output_dir`, `file://`, external/intranet HTTP(S) SSRF URLs, `# gemini-worker:run` / `# gemini-ax:run` (all case/whitespace variants), and outbound credentials (`gw_sk_`, `gwk_`, `gwt1.`, PEM private keys).
  - Outbound responses and errors redact `_gw_sk_` / `gw_sk_` (including trailing `-` variants) and space-containing macOS paths (`/Users/.../Application Support/...`).
  - Rotating audit log (`<dataDir>/api-gateway.log`, `0600`) strips all control characters (preventing log injection) and never writes plaintext keys, `Authorization` headers, or Base64 image payloads.
- **SQLite WAL Steady-State Zero Write Locks**:
  - Separate read-only pool (`mode=ro&_pragma=query_only(ON)&_pragma=busy_timeout(8000)`) and serialized single-connection writer (`BEGIN IMMEDIATE`).
  - Steady-state startup performs zero DDL or `PRAGMA user_version` writes once schema `user_version = 2` is present.

## 3. Endpoints

### P1 Compatible Endpoints
- `GET /healthz` — Unauthenticated liveness probe (`{"ok": true}`).
- `GET /v1/health` — Authenticated sanitized runner & queue status (zero host paths).
- `GET /v1/models` — Lists `gemini-thinking`, `gemini-pro`, `gemini-fast`, `gemini-auto`, `gemini-image`, `gemini-video`, plus configured custom models.
- `GET /v1/usage` — Per-key quota usage (`jobs_used_today`, `media_jobs_used_today`, etc.) + sanitized `usage.json` windows (`raw_texts` stripped).
- `POST /v1/chat/completions` — Mode A stateless multi-turn transcript, Mode B `X-Gemini-Parent-Job-Id` continuation, optional inline Base64 vision inputs, and SSE (`stream: true`) with `12s` `: keepalive` heartbeats and disconnect cancellation.
- `POST /v1/jobs` — Async job submission (`kind`: `ask`, `generate_image`, `generate_video`, or loopback `jobs`-scoped `mode`: `task` | `chat` with `project`, `thinking`, `request_id`, `timeout`, `dry_run`, optional Orca `callback`, and optional `no_callback: true`) returning `202 Accepted` (or `200 OK` for `dry_run: true` / completed replay with `replayed: true`), including `callback_configured` and `callback_inherited`.
- `GET /v1/jobs` — Tenant-isolated job listing (`?limit=1..100&state=...`; loopback `jobs:admin` supports `?all=true`).
- `GET /v1/jobs/{job_id}` — Status/result with bounded long-polling (`?wait=0..45` or `?wait_seconds=0..45`), live runtime telemetry (`blocked_reason`, `awaiting_approval`, `awaiting_question`, `question_sha256`), `result_path` (loopback `jobs` scope only), `callback_status`, and sanitized relative `media` URLs.
- `POST /v1/jobs/{job_id}/followup` — Same-conversation follow-up on a completed job (`prompt`, `request_id`, `timeout`, `dry_run`, optional `callback`, optional `no_callback: true`; task follow-ups require direct loopback + `jobs` scope). When `callback` is omitted and `no_callback` is not `true`, automatically inherits the parent job's callback routing target into a brand-new independent `pending` callback record for the child job (`callback_configured: true`, `callback_inherited: true`, subject to tenant isolation and loopback + `jobs` scope). Passing both `callback` and `no_callback: true` returns `400 Bad Request`.
- `DELETE /v1/jobs/{job_id}` & `POST /v1/jobs/{job_id}/cancel` — Tenant-isolated cancellation (`POST` accepts optional `{"force": true}` for direct loopback `jobs`-scoped keys).
- `POST /v1/jobs/{job_id}/answer` — Direct loopback + `jobs`-scoped remote answer for an interactive Gemini question card (`choice` | `text` | `dismiss`, optional `expected_question_sha256`).
- `POST /v1/jobs/{job_id}/recover` — Direct loopback + `jobs`-scoped read-only recovery for `unconfirmed` or `done` conversations (never resends prompts).

### Local Orca Callback Wakeups, Result Persistence & Zero-MCP `job` CLI
- **Sidecar State Store (`<dataDir>/gateway-callbacks.sqlite`, `0600` + WAL)**: Persists callback registrations and delivery state (`pending` / `delivering` / `delivered` / `failed`, `attempts`, `last_error`, `result_path`, `notified_event`) without altering Swift `queue.sqlite`. Automatically recovers interrupted `delivering` / `pending` callbacks on gateway restart.
- **Result Persistence (`<dataDir>/job-results/<job_id>.md`, `0600`)**: Atomically writes full untruncated output to disk. Answers `<= 8 KiB` are inlined inside `[Untrusted Gemini Worker Output] ... [/Untrusted Gemini Worker Output]` boundaries; answers `> 8 KiB` include a UTF-8 safe preview plus exact `result_path` (0 truncation loss).
- **Zero-Command-Injection Delivery**: Executes `--orca-bin` (default `$ORCA_CLI_COMMAND` or auto-detected `orca`) strictly via `exec.CommandContext` fixed argv (`orchestration send --from plugin:gemini-worker-gateway --to ... --type handoff --subject ... --body-file <0600-temp>`), deleting the temp body file immediately afterward. Retries failures with bounded backoff (`2s`, `10s`, `30s`).
- **Least-Privilege Local Key & Zero-MCP Client**:
  ```sh
  # Mint a loopback-only least-privilege key for local Orca / agent scripts
  # Pass --require-callback to enforce explicit/inherited callback or --no-callback on /v1/jobs & followup
  ./gemini-worker-gateway key create \
    --key-id local-orca \
    --label "Local Orca Orchestrator" \
    --scopes "jobs,usage:read" \
    --cidr "127.0.0.1/32,::1/128" \
    --daily-media-quota 0 \
    --require-callback
  # Save printed api_key to ~/.config/gemini-worker/local-gateway.key (chmod 600)

  # Zero-MCP CLI usage (outputs compact JSON; never puts API key in argv)
  ./gemini-worker-gateway job submit --mode task --project /abs/path/to/repo --prompt "Audit module" --dry-run --no-callback
  ./gemini-worker-gateway job submit --mode task --project /abs/path/to/repo --prompt "Audit module" \
    --request-id audit-001 --callback-bot ops --callback-item 42
  ./gemini-worker-gateway job status <job_id> --wait 30
  # Followup automatically inherits the parent's callback (override with --callback-*, or opt out with --no-callback)
  ./gemini-worker-gateway job followup <job_id> --prompt "Apply fix"
  ./gemini-worker-gateway job followup <job_id> --prompt "Apply fix" --callback-bot ops --callback-chat new
  ./gemini-worker-gateway job answer <job_id> --choice 1 --expected-question-sha256 <hash>
  ./gemini-worker-gateway job recover <job_id>
  ./gemini-worker-gateway job cancel <job_id> --force
  ```

### P2 Multimodal, Google Flow UDS IPC v1 & Streaming Media Endpoints
- **Resident Google Flow UDS IPC v1 Integration (Zero Per-Job MCP Subprocess Spawn)**:
  - Both `gemini-worker-gateway` (Go `net.Dial("unix", worker.sock)`) and `Gemini Worker.app` (`App/GoogleFlowUpstream.swift`) talk directly to `google-flow-mcp`'s resident `0600` Unix Domain Socket (`GOOGLE_FLOW_WORKER_SOCK`, default `~/Library/Application Support/Google Flow Worker/worker.sock`), waking the daemon on demand via `google-flow-mcp ensure-worker` without implicitly launching Chrome.
  - `provider=auto` automatically falls back **once** to Gemini App when Flow UDS is unavailable, blocked, or out of credits (never re-submitting `unconfirmed` jobs to prevent double charging).
  - Read-only `GET /v1/health` and `GET /v1/usage` expose a sanitized `upstream_flow` snapshot (via live UDS `GET /v1/health` when `worker.sock` is active, or local read-only `credits.json` + `ready.json` otherwise — never spawning `ensure-worker` or Chrome).
- `POST /v1/images/generations` (`images` / `media` scope):
  - Supports `provider=auto|flow|gemini`, `aspect_ratio` / standard `size`, `response_format=url|b64_json`, sync default (`200 OK`) or `async: true` (`202 Accepted`).
  - Google Flow extensions: `flow_model` (`nano-banana-3` | `nano-banana-2.1` | `nano-banana-2-lite`), `resolution` (`1K` | `2K`), `thinking` (`low` | `medium` | `high`), `download_quality` (`original` | `1k` | `2k` | `4k` | `8k`), `n` (`1..4`), `max_credits` (`0..10000`).
  - Inline Base64 `reference_images`: strict PNG/JPEG/WebP magic-byte validation, max `8 MiB` per image / `16 MiB` total / max `4` images; hard-rejects `file://` and HTTP(S) URLs; stages into `<dataDir>/gateway-staging/<job_id>/` (`0700`/`0600`) and cleans up automatically on error, cancel, completion, or background terminal GC.
  - Enforces atomic UTC `daily_media_quota` (`429` when exhausted).
  - Returns safe relative gateway paths `/v1/jobs/{job_id}/media/{sha256}.{png|jpg|webp}`.
- `POST /v1/videos/generations` (`videos` / `media` scope):
  - Default asynchronous **`202 Accepted`**; supports `provider=auto|flow|gemini`, `aspect_ratio=16:9|9:16`, `format=video|gif`, `duration` (`3..15` for Flow; `10|15` for Gemini), and inline Base64 `start_frame` / `end_frame` / `reference_images` with identical magic-byte/size/sandbox protections.
  - Google Flow extensions: `flow_model` (`omni` | `veo-lite` | `veo-lite-lp`), `resolution` (`360p` | `720p`), `download_quality` (`original` | `gif` | `360p` | `720p` | `1080p` | `4k`), `n` (`1..4`), `max_credits` (`0..10000`). When `start_frame` (and optional `end_frame`) is supplied on Flow, automatically routes to UDS `POST /v1/jobs/animate`.
  - Completed jobs expose `progress`, `estimated_credits`, `credits_after`, `exports[]`, `blocked_reason`, and `/v1/jobs/{job_id}/media/{digest}.mp4` + `/v1/jobs/{job_id}/media/{previewDigest}.preview.png`.
- `POST /v1/jobs/{job_id}/export` (`videos` scope for video jobs, `images` scope for image jobs):
  - Enqueues secondary high-resolution / upscaled exports (`clip_index`, `quality`: `720p|1080p|4k|8k|gif|original|1k|2k`, optional tenant-scoped `request_id` / `Idempotency-Key`, optional `wait_seconds=0..30`) on an owned completed Flow job.
  - Enforces strict `owner_key_id` isolation (`404` on foreign jobs), `max_concurrent_jobs`, `daily_job_quota`, `daily_media_quota`, per-job cap (`max_exports_per_job=16`), `longGate` concurrency isolation, and local `output_dir`/path blocking (`400`), ingesting completed exports content-addressed into the source job's whitelisted media manifest for Range 206 download via `GET /v1/jobs/{job_id}/media/{filename}`.
- `GET` / `HEAD /v1/jobs/{job_id}/media/{filename}`:
  - Enforces `owner_key_id` (`404` on foreign jobs), strict filename regex (`^[0-9a-f]{64}(\.preview)?\.(png|jpg|webp|mp4|gif)$`), raw/encoded traversal refusal, SHA-256 manifest whitelist membership, `O_NOFOLLOW` + non-symlink directory checks, and streaming SHA-256 content verification.
  - Streams via Go `http.ServeContent` with native **HTTP Range 206** (single range, suffix range, `416` on invalid range), `X-Content-Type-Options: nosniff`, and strict `Content-Type` whitelist (`image/png`, `image/jpeg`, `image/webp`, `video/mp4`, `image/gif`).
- **Google Flow Error Mapping (All Sanitized)**: `429 credits_exhausted` (with `credits_reset_text`), `503 flow_blocked` / `flow_unavailable` / `flow_uds_unavailable`, `422 credit_cap_exceeded` / `unsupported_export` / `invalid_request`, `409 idempotency_conflict` / `busy`.

## 4. Prebuilt Release Archive, Source Build, CLI & Operations Templates

### 4.1 Prebuilt Release Archive (`gemini-worker-gateway-vX.Y.Z-macos.zip`, Recommended)

Starting in **`v4.1.0`**, each GitHub Release ships a standalone Universal 2 (`arm64` + `x86_64`, `CGO_ENABLED=0`, ad-hoc signed) companion archive alongside `Gemini-Worker-vX.Y.Z-macos.zip`, both verified by the release's `SHA256SUMS.txt`:

```text
gemini-worker-gateway-v4.1.0-macos/
├── gemini-worker-gateway                                       # Universal 2 pure-Go binary
├── deploy/
│   ├── gateway-ctl.sh                                          # Loopback/tailnet-only lifecycle helper
│   └── io.github.ginhoor.gemini-worker-gateway.plist.template  # LaunchAgent template (unloaded by default)
└── docs/
    └── API_GATEWAY_P2.md                                       # This reference
```

Quick start after downloading `gemini-worker-gateway-v4.1.0-macos.zip` and `SHA256SUMS.txt`:

```sh
# 1. Verify archive integrity (if you downloaded both zips, or check the matching line)
shasum -a 256 -c SHA256SUMS.txt --ignore-missing

# 2. Extract and clear macOS download quarantine
unzip gemini-worker-gateway-v4.1.0-macos.zip
cd gemini-worker-gateway-v4.1.0-macos
xattr -dr com.apple.quarantine ./gemini-worker-gateway

# 3. Verify version & self-check
./gemini-worker-gateway version
./gemini-worker-gateway check

# 4. Issue a personal API key (plaintext printed once to stdout; save immediately)
./gemini-worker-gateway key create \
  --key-id dev-mac \
  --label "Personal Dev Machine" \
  --scopes "chat,images,videos,jobs:read,usage:read" \
  --daily-media-quota 30

# 5. Start loopback-only gateway (deploy/gateway-ctl.sh auto-detects ./gemini-worker-gateway)
bash deploy/gateway-ctl.sh start --host 127.0.0.1 --port 18489
bash deploy/gateway-ctl.sh status

# 6. Optional: expose ONLY to your private Tailscale Tailnet (never Funnel / public internet)
# Access over https://<your-mac>.ts.net from your own tailnet devices (start with --trust-proxy)
bash deploy/gateway-ctl.sh stop
bash deploy/gateway-ctl.sh start --host 127.0.0.1 --port 18489 --trust-proxy
bash deploy/gateway-ctl.sh tailscale-serve on --port 18489

# Optional: render LaunchAgent plist template for review before launchctl bootstrap
bash deploy/gateway-ctl.sh render-plist --out /tmp/io.github.ginhoor.gemini-worker-gateway.plist
```

### 4.2 Build from Source & Key Management CLI

```sh
# Build pure-Go binary from repo checkout (CGO_ENABLED=0, injects VERSION via -ldflags)
bash deploy/gateway-ctl.sh build

# Manage API keys (plaintext printed once to stdout)
./gateway/bin/gemini-worker-gateway key create \
  --key-id dev-mac \
  --label "Dev Mac" \
  --scopes "chat,images,videos,jobs:read,usage:read" \
  --daily-media-quota 30
./gateway/bin/gemini-worker-gateway key list
./gateway/bin/gemini-worker-gateway key rotate dev-mac
./gateway/bin/gemini-worker-gateway key revoke dev-mac

# Run loopback-only gateway
./gateway/bin/gemini-worker-gateway serve --host 127.0.0.1 --port 18489

# Render LaunchAgent plist template (review before loading via launchctl)
bash deploy/gateway-ctl.sh render-plist --out /tmp/io.github.ginhoor.gemini-worker-gateway.plist

# Optional tailnet-only reverse proxy (Tailscale Funnel is hard-refused)
bash deploy/gateway-ctl.sh tailscale-serve on --port 18489
```
