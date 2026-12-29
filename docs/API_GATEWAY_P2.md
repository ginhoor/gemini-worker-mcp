# Pure Go Intranet HTTP API Gateway (Phase 2)

> **Architecture Decision (Option 1)**: The HTTP API Gateway is implemented as an independent pure-Go module under [`gateway/`](../gateway) (`gemini-worker-gateway`), while Swift `Gemini Worker.app` remains dedicated to macOS Desktop Accessibility execution, SQLite WAL queue consumption, Google Flow MCP upstream orchestration, local CLI, and stdio MCP.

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
    - `jobs:read` / `jobs` / `read`: job list/get/long-poll & own media download (`read` also grants `usage:read`)
    - `usage:read`: `GET /v1/usage`
    - A `chat`-only key calling `/v1/images/generations` or `/v1/videos/generations` is unconditionally denied with **`403 insufficient_scope`**.
  - Enforces per-key `allowed_cidrs`, `rpm_limit`, `max_concurrent_jobs`, `daily_job_quota`, and atomic UTC `daily_media_quota` (`429 key_quota_exceeded` + `Retry-After`).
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
- `POST /v1/jobs` — Async job submission (`kind`: `ask`, `generate_image`, `generate_video`) returning `202 Accepted`.
- `GET /v1/jobs` — Tenant-isolated job listing (`?limit=1..100&state=...`).
- `GET /v1/jobs/{job_id}` — Status/result with long-polling (`?wait=0..30` or `?wait_seconds=0..30`) and sanitized relative `media` URLs.
- `DELETE /v1/jobs/{job_id}` & `POST /v1/jobs/{job_id}/cancel` — Tenant-isolated cancellation.

### P2 Multimodal & Streaming Media Endpoints
- `POST /v1/images/generations` (`images` / `media` scope):
  - Supports `provider=auto|flow|gemini`, `aspect_ratio` / standard `size`, `response_format=url|b64_json`, sync default (`200 OK`) or `async: true` (`202 Accepted`).
  - Inline Base64 `reference_images`: strict PNG/JPEG/WebP magic-byte validation, max `8 MiB` per image / `16 MiB` total / max `4` images; hard-rejects `file://` and HTTP(S) URLs; stages into `<dataDir>/gateway-staging/<job_id>/` (`0700`/`0600`) and cleans up automatically on error, cancel, completion, or background terminal GC.
  - Enforces atomic UTC `daily_media_quota` (`429` when exhausted).
  - Returns safe relative gateway paths `/v1/jobs/{job_id}/media/{sha256}.png`.
- `POST /v1/videos/generations` (`videos` / `media` scope):
  - Default asynchronous **`202 Accepted`**; supports `provider=auto|flow|gemini`, `aspect_ratio=16:9|9:16`, `format=video|gif`, `duration`, and inline Base64 `start_frame` / `end_frame` / `reference_images` with identical magic-byte/size/sandbox protections.
  - Completed jobs expose `/v1/jobs/{job_id}/media/{digest}.mp4` and `/v1/jobs/{job_id}/media/{previewDigest}.preview.png`.
- `GET` / `HEAD /v1/jobs/{job_id}/media/{filename}`:
  - Enforces `owner_key_id` (`404` on foreign jobs), strict filename regex (`^[0-9a-f]{64}(\.preview)?\.(png|mp4|gif)$`), raw/encoded traversal refusal, SHA-256 manifest whitelist membership, `O_NOFOLLOW` + non-symlink directory checks, and streaming SHA-256 content verification.
  - Streams via Go `http.ServeContent` with native **HTTP Range 206** (single range, suffix range, `416` on invalid range), `X-Content-Type-Options: nosniff`, and strict `Content-Type` whitelist (`image/png`, `video/mp4`, `image/gif`).

## 4. Build, CLI & Operations Templates

```sh
# Build pure-Go binary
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
