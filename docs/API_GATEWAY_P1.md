# Opt-In Local OpenAI & Async Jobs HTTP API Gateway (Phase 1)

> **Default-Off Invariant**: `Gemini Worker.app` (menu-bar scheduler) and `GeminiWorker mcp` (stdio MCP) open **zero listening network ports**. The Phase 1 HTTP API Gateway runs **only** when explicitly started via `GeminiWorker api-gateway` and binds strictly to loopback (`127.0.0.1` or `::1`, default port `18489`).

## 1. Scope & Security Guardrails

Phase 1 bridges standard OpenAI-compatible HTTP clients and asynchronous polling workflows onto Gemini Worker's local SQLite WAL queue (`queue.sqlite`) under a strict **chat-only, zero-host-filesystem** boundary:

- **Loopback-Only Binding**: Accepts only `127.0.0.1`, `localhost`, or `::1`. Any attempt to pass `0.0.0.0`, `::`, LAN/WAN addresses, `--allow-remote-bind`, `--tailscale`, or `--funnel` is rejected at startup.
- **No Automatic GUI Launch**: HTTP requests execute with `allowLaunch = false` and never invoke `/usr/bin/open` to launch desktop apps.
- **Multi-Key Digested Credentials (`api-keys.json`)**:
  - Keys use the format `gw_sk_<key_id>_<32B_base64url>` (`key_id` matches `^[a-z0-9][a-z0-9-]{1,23}$`; `"local"` is reserved for local CLI/MCP jobs).
  - Plaintext secrets are returned **once** at creation time; disk storage (`<dataDir>/api-keys.json`, mode `0600`) persists only a 128-bit random `salt` and `HMAC-SHA256(salt, secret)`.
  - Supports scopes (`chat`, `media`, `jobs:read`, `usage:read`), IPv4/IPv6 CIDR allowlists (`X-Forwarded-For` is ignored by default; pass `--trust-proxy` only behind a local loopback reverse proxy to trust the rightmost valid IP), optional TTL expiry, instant revocation, and per-IP Fail2Ban (`5` auth failures in `5 min` → `15 min` `403 ip_temporarily_banned`, bounded in-memory table with lazy expiry).
  - Passing credentials in URL query parameters (`?api_key=`, `?token=`, etc.) is unconditionally rejected (`401 invalid_api_key`).
- **Tenant Isolation (`404 job_not_found`)**:
  - `queue.sqlite` adds `owner_key_id TEXT NOT NULL DEFAULT 'local'` (migrated idempotently in place for existing databases).
  - Local CLI and stdio/remote MCP jobs remain tagged `owner_key_id = 'local'` and are invisible to all HTTP API keys.
  - Cross-key reads, cancellations, and `parent_job_id` continuations always return `404 job_not_found` so callers cannot probe foreign job IDs.
- **Hard-Blocked Capabilities on HTTP Gateway**:
  - `mode = "task"`, `kind = "task"`, `project`, `folder`, `output_dir`, `attachments`, and `file://` URLs return `400 forbidden_parameter`.
  - Protocol execution directives (`# gemini-worker:run`, `# gemini-ax:run`) return `400 forbidden_directive` on input, and the desktop approval monitor (`GeminiAX` / `GeminiMenu` / `ApprovalRules`) also hard-blocks local script interception/execution for any non-`local` (`owner_key_id != 'local'`) conversation even if `autoRunMarkedScripts` is enabled locally.
  - Outbound prompts containing private keys or Worker credentials (`gw_sk_...`, `gwk_...`, `gwt1....`, PEM blocks) return `400 secret_in_prompt`.
  - Host filesystem paths, internal conversation IDs, and raw `usage.json` lines are stripped from all HTTP responses and `<dataDir>/api-gateway.log` (`0600`).

## 2. CLI Quick Start

```sh
WORKER="/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker"

# 1. Issue a per-caller API key (save the printed gw_sk_... secret immediately)
"$WORKER" api-key create \
  --key-id local-dev \
  --label "Local OpenAI SDK" \
  --scopes "chat,jobs:read,usage:read" \
  --rpm 30 \
  --max-concurrent 2 \
  --daily-quota 200 \
  --ttl 30d

# 2. List or revoke keys (never prints salt or secret digest)
"$WORKER" api-key list
"$WORKER" api-key revoke local-dev

# 3. Start the loopback-only HTTP gateway (prints startup JSON to stderr)
"$WORKER" api-gateway --host 127.0.0.1 --port 18489
```

## 3. Endpoints

### 3.1 `GET /healthz` & `GET /v1/health`

- `GET /healthz` (unauthenticated liveness probe): returns `200 {"ok": true}` with zero internal state.
- `GET /v1/health` (Bearer key required): returns sanitized scheduler health (`status`, `version`, `runner_online`, `paused`, `gemini_app_ready`, `blocker_code`, `flow_upstream.circuit_open`, and global + per-key active queue counts) without exposing host paths.

### 3.2 `GET /v1/usage`

Requires `usage:read` scope. Returns:
- `key_usage`: caller's `key_id`, `date_utc`, `rpm_limit`, `active_jobs`, `max_concurrent_jobs`, `jobs_used_today`, `daily_job_quota`, `media_jobs_used_today`, and `daily_media_quota`.
- `upstream_gemini`: sanitized cached `usage.json` windows (`percent_used`, `percent_remaining`, `reset_text`, `credits_remaining`, `quota_exhausted`) without triggering GUI window reloads.

### 3.3 `GET /v1/models`

Lists Phase 1 chat models plus any `custom_models` configured in `settings.json`:

| OpenAI Model ID | Aliases Accepted | Gemini Desktop Tier |
| --- | --- | --- |
| `gemini-thinking` | `thinking`, `neon`, `argon` | Thinking / deeper analysis (`neon`) |
| `gemini-pro` | `pro`, `carbon` | Pro / code & complex reasoning (`carbon`) |
| `gemini-fast` | `fast`, `hydrogen`, `helium` | Fast / everyday tasks (`hydrogen`) |
| `gemini-auto` | `auto`, `flash-lite` | Automatic tier selection (`auto`) |

Phase 2 media models (`gemini-image`, `gemini-video`) and media endpoints (`/v1/images/generations`, `/v1/videos/generations`) return `400 unsupported_in_p1` in Phase 1.

### 3.4 `POST /v1/chat/completions`

Requires `chat` scope.

- **Multi-Turn Modes**:
  - **Mode A (Default Stateless Transcript)**: When no parent job ID is supplied, `system`/`developer` instructions and prior `user`/`assistant` turns are assembled into a structured transcript (`[System Instructions]`, `[Conversation History]`, `[Current User Turn]`) in a fresh `chat` session (capped at `24,000` characters; exceeding returns `400 context_length_exceeded`).
  - **Mode B (Stateful Continuation)**: Supply `X-Gemini-Parent-Job-Id: <job_id>` (or body `"x_gemini_parent_job_id"`) referencing a completed `done` job owned by the **same API key** to continue inside the existing Gemini conversation. Duplicate consecutive prompts are automatically disambiguated; branching an already-continued parent job returns `409 conversation_already_branched`.
- **Streaming (`stream: true`)**:
  - Immediately emits HTTP `200 text/event-stream` (`X-Gemini-Job-Id: <job_id>`) and an initial `role: "assistant"` handshake chunk.
  - Emits `: keepalive <ISO8601> state=<queued|starting|sending|running>\n\n` SSE comment heartbeats every `--keepalive-seconds` (default `12s`) while waiting for Gemini desktop completion.
  - Splits completed Markdown on lossless UTF-8 character boundaries (~`1024` chars/chunk), followed by a final `finish_reason` (`"stop"` or `"length"` when `incomplete == true`) chunk carrying heuristic `usage` and `x_gemini` metadata, ending with `data: [DONE]\n\n`.
- **Explicit Unsupported vs Tolerated Parameters**:
  - `tools`, `functions`, `tool_choice` (except `"none"`), `function_call`, or `tool` role messages → `400 tools_not_supported`.
  - `n != 1`, `audio`, non-text `modalities`, or `response_format` other than `{"type": "text"}` → `400 unsupported_parameter`.
  - Standard OpenAI sampling knobs (`temperature`, `top_p`, `max_tokens`, `seed`, `stop`, `presence_penalty`, `frequency_penalty`, `user`, `reasoning_effort`, etc.) are accepted without error and listed in `x_gemini.ignored_parameters`.
- **Response Extensions (`x_gemini`)**:
  - Reports `job_id`, `requested_model`, `actual_model`, `model_downgraded` (`true` when Gemini desktop silently falls back to a lower model tier), `usage_estimated: true`, and optional `ignored_parameters`.

### 3.5 Asynchronous Jobs (`/v1/jobs`)

- `POST /v1/jobs` (`chat` scope): Submits `{"kind": "ask", "model": "gemini-thinking", "prompt": "...", "parent_job_id": null, "timeout_seconds": 600}` and returns `202 Accepted` immediately with `job_id`, `queue_position_for_key`, `global_queue_depth`, and `poll_after_seconds`.
- `GET /v1/jobs?limit=20&state=done` (`jobs:read` scope): Lists jobs owned by the caller's API key only.
- `GET /v1/jobs/{job_id}?wait_seconds=0..30` (`jobs:read` scope): Fetches job status and `answer`; when `wait_seconds > 0`, performs event-driven long-polling via `QueueWakeupWaiter`. Because per-key RPM applies to every authenticated endpoint, prefer long-polling (`wait_seconds=15..30`) over tight short-polling loops.
- `POST /v1/jobs/{job_id}/cancel` or `DELETE /v1/jobs/{job_id}` (`chat` scope): Immediately cancels a `queued` job (releasing `max_concurrent_jobs` concurrency quota, without refunding `daily_job_quota`) or writes `<job_id>.cancel` for cooperative stop on an in-flight job. Terminal jobs (`done`, `error`, `unconfirmed`) return `409 job_not_cancellable`.

## 4. Scoped Idempotency, Quotas, Timeouts & Client Disconnects

- **Per-Key Idempotency**: Passing `Idempotency-Key: <token>` (or `"idempotency_key"`) scopes deduplication to `<key_id>:<sha256(endpoint:idem_key)>` and verifies the canonical request SHA-256. Identical retries replay the existing job (`X-Idempotent-Replayed: true`) without double-charging quotas; modified payloads with the same key return `409 idempotency_key_conflict`.
- **Rate, Concurrency & Upstream Quota Protection**:
  - Sliding-window per-key RPM (`429 rate_limit_exceeded`, `x_limit_kind: "rpm"`, `Retry-After`) covers **all authenticated endpoints** (not only job creation; unauthenticated `/healthz` is excluded). For asynchronous workflows, prefer `GET /v1/jobs/{job_id}?wait_seconds=15..30` long-polling instead of rapid short-polling to conserve RPM budget.
  - Atomic per-key active job ceiling (`429 rate_limit_exceeded`, `x_limit_kind: "max_concurrent_jobs"`).
  - Atomic per-key UTC daily job ceiling (`429 key_quota_exceeded`, `Retry-After` until next UTC midnight) counts every job created by the key in the current UTC day, **including canceled jobs** (preventing high-frequency submit-and-cancel abuse); canceling a job frees its concurrency slot but does **not** refund `daily_job_quota`.
  - Upstream Gemini `usage.json` exhaustion circuit breaker (`429 upstream_quota_exhausted`) and paused/blocked Worker preflight (`503 worker_paused` / `503 gemini_ui_blocked`).
- **Wait Timeout vs Client Disconnect**:
  - If a synchronous `/v1/chat/completions` wait exceeds `--wait-timeout` (default `300s`, overridable downwards via `x_wait_timeout_seconds`), the gateway returns `504 gateway_timeout` with `error.x_job_id` and `X-Gemini-Job-Id` so callers can switch to `GET /v1/jobs/{job_id}` without resubmitting.
  - If the caller closes the TCP socket while waiting (`poll` + `MSG_PEEK` EOF detection), `queued` jobs are automatically canceled (`error = "client_disconnected"`) within `< 1s` to release concurrency slots, and `running` jobs receive a cooperative `.cancel` signal (Jobs in `starting`/`sending` are never interrupted mid-AX keystroke). Pass `X-Cancel-On-Disconnect: false` to keep jobs running after disconnect.
