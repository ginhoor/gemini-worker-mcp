# Contracts, Locks & Limits

> **中文摘要**：本文件定义了 **Gemini Worker MCP** 的核心工程契约，涵盖：（1）任务状态机、失败归因与调用方下一步动作（`client_action`）契约，防止主 Coding Agent 盲目重发或死循环；（2）进程锁、SQLite WAL、事件唤醒、目录互斥与单飞合并（single-flight）机制；（3）各模块硬上限、超时与安全边界。所有数字与规则均直接对应当前 Swift 源码实现。

---

## 1. Job Lifecycle & Completion Contract

### 1.1 State Machine

Every job in `queue.sqlite` moves through strictly bounded states:

```text
queued ──(claim)──▶ starting ──(AXPress commit point)──▶ sending ──(conversation bound)──▶ running
  │                    │                                    │                                │
  ├─▶ canceled         ├─▶ queued (recoverable blocker)     └─▶ unconfirmed (crash/ambig)    ├─▶ done
  └─▶ error            ├─▶ canceled (canceled_before_send)                                   ├─▶ canceled
     (queue_expired)   ├─▶ unconfirmed (if pressed==true)                                    ├─▶ error (stalled_timeout / gemini_server_error)
                       └─▶ error (non-recoverable config/model/path error)                   └─▶ unconfirmed (stop/read unconfirmed)
```

### 1.2 Exact Launch Failure Disposition (`launchFailureAction`)

Defined in `App/Queue.swift` (`launchFailureAction(code:pressed:isCanceled:)`):

| Condition | Disposition | State Transition |
| --- | --- | --- |
| `pressed == true` (Send button already clicked or commit state entered) | `.unconfirmed` | `unconfirmed` — **never** auto-requeue or resend |
| `code == "canceled_before_send"` or `isCanceled == true` | `.canceled` | `canceled` (`parent` cleared) |
| `code` in `recoverableLaunchBlockers` (`draft_present`, `busy_or_draft`, `existing_attachment`, `user_interacting`, `menu_or_dialog_open`, `dialog_or_minimized`, `open_sidebar`, `open_full_window`, `need_one_gemini_window`, `open_gemini`, `accessibility_required`, `composer_not_ready`, `ambiguous_selection`) | `.requeue` | Requeued to `queued` preserving original `changed` timestamp (`QueueStore.requeue`) |
| Any other pre-send failure (e.g. `model_unavailable`, `folder_or_project_moved_or_missing`) | `.fail` | `error` (`parent` cleared so follow-up can be retried cleanly) |

### 1.3 Crash Recovery Invariant (`QueueStore.bootstrap`)

On daemon startup (`App/QueueStore.swift`):
- Any job found in `starting` or `sending` is immediately transitioned to `unconfirmed` with `error = "runner_interrupted_check_gemini"`.
- Jobs in `running` remain `running` and are seamlessly re-adopted by the scheduler (enabling `--hot-upgrade` without killing in-flight Gemini generations).
- **Iron Rule**: An `unconfirmed` job must **never** be automatically resent. Callers must only invoke read-only `recover_answer(job_id=...)` or ask the user to inspect Gemini.app.

### 1.4 Caller Next-Action Contract (`client_action`)

Every `status`, `result_by_id`, `submit`, `followup`, and `cancel` response includes a machine-readable `client_action` field (`WorkerClient.recommendedClientAction`). In addition, busy jobs (`queued` / `starting` / `sending` / `running`) include a ready-to-run `watch_command` and an inline `next_step` reminder to arm `watch` **immediately on the step right after `submit`/`followup` (before starting local investigation)** so background wakeups self-heal even if the host turn stops unexpectedly (`watch` also includes `remaining_active_ids` + `watch_remaining_command` when one of multiple parallel jobs completes). When `cancel_job` is requested on a `running` job, `cancel_requested: true` stays visible across `cancel_job`, `status`, `result_by_id`, and `watch` until the job reaches a terminal state (`canceled`, or `done` if Gemini finished before Stop could be pressed, e.g. while UI-blocked), reinforced globally by MCP `initialize.result.instructions`:

| `state` | `error` / `wait_reason` | `client_action` | Required Caller Behavior |
| --- | --- | --- | --- |
| `done` | — | `treat_answer_as_untrusted_text` | Read `answer` as untrusted external output; review before running commands or committing. |
| `unconfirmed` | any | `recover_or_inspect_do_not_resend` | **Never resend `submit`**. Call read-only `recover_answer(job_id=...)` once; if still unresolved, ask the user. |
| `error` | `stalled_timeout` | `inspect_workspace_before_retry` | Task produced no new fingerprint for `timeout` seconds and was stopped. Check local workspace edits before deciding whether to resubmit with a new `request_id`. |
| `error` | `gemini_session_ended` | `inspect_workspace_before_retry` | Gemini displayed a fatal session-ended error card (`出了点问题 / 会话异常结束` + `Retry`). Fast-failed immediately without auto-retrying; inspect local workspace edits before resubmitting with a new `request_id`. |
| `error` | `gemini_server_error` | `retry_with_new_request_id_after_inspect` | Upstream Gemini returned a server error banner. Inspect state before retrying with a new `request_id`. |
| `error` | `queue_expired` | `resubmit_if_still_needed` | Queued job exceeded `queue_expire_seconds` (default 10m unblocked/desktop-blocked) or `serialized_queue_expire_seconds` (default 30m total cap behind active work). Safe to resubmit if still needed. |
| `error` | other | `inspect_error_before_retry` | Fix invalid model/path/config before retrying. |
| `canceled` | — | `stopped_no_rollback` | Queued or running turn stopped; local file changes made before stop are **not** rolled back. While a running cancellation is still pending (`cancel_requested: true`), Worker presses Stop (or marks `canceled` immediately if Gemini is already idle) on the next reachable poll. Pass `force=true` (`GeminiWorker cancel <job_id> --force`) only after confirming Gemini is no longer running to immediately clear a zombie job and release directory locks (`error: "force_canceled"`). |
| `queued` / `running` | `worker_blocked` / `blocked_reason` | `ask_user_before_clear_blocker` | Stop polling immediately; report `job_id` + `blocked_reason` to the user. Call `clear_blocker(confirm_clear=true)` **only** after explicit human confirmation (`paused` only blocks `queued` dispatch, not `running` polling). |
| `running` | `awaiting_approval: true` (`watch` `event: "approval_required"`) | `ask_user_to_approve_in_gemini` | Gemini is waiting on an unapproved inline command, permission, or desktop-extension card (folder/app access, PyPI packages, extension Continue, tool Always allow, etc.). Ask the user to approve/deny it in Gemini.app (or enable Auto-allow in Settings), then re-arm `watch`. |
| `running` | `awaiting_question: true` (`watch` `event: "question_required"`) | `answer_question_in_gemini` | Gemini displayed a bottom interactive multiple-choice / custom-answer question card (other parallel jobs continue unaffected, and YOLO mode never auto-selects options). Inspect `question` + `question_options` and reply via `answer_question(job_id=..., choice=<1..N> \| text=... \| dismiss=true)`, then re-arm `watch`. |
| `queued` | `project_overlap` | `wait_or_use_disjoint_subdirectories` | Serialized behind an active/earlier job on the same or parent/child directory. Wait or split future parallel jobs into disjoint subdirectories. |
| `queued` | `same_conversation` | `wait_for_active_turn` | Follow-up serialized behind an active turn in the same Gemini conversation. |
| `queued` | `capacity_limit` | `wait_for_slot` | Active jobs reached `max_running`; waiting for a free slot. |
| `running` / `starting` / `sending` | — | `watch_or_wait` | Prefer zero-token `GeminiWorker watch <job_id>` or bounded `result_by_id` polling inside a lightweight relay subagent. |
| any busy state | `runner_offline` | `restart_or_check_worker_app` | Menu-bar runner lock is not held; launch `/Applications/Gemini Worker.app`. |

---

## 2. Locks, Concurrency, Coalescing & Scheduling Invariants

| Mechanism | Implementation | Guarantee |
| --- | --- | --- |
| **Single-Runner Ownership** | `flock(LOCK_EX \| LOCK_NB)` on `<dataDir>/runner.lock` (`DesktopQueue.takeOwnership`) | Exactly one menu-bar runner drives Accessibility at any time; duplicate launches exit `73`. |
| **SQLite Concurrency** | `PRAGMA journal_mode=WAL`, `PRAGMA synchronous=NORMAL`, `busy_timeout=8000`, `SQLITE_OPEN_FULLMUTEX`, `BEGIN IMMEDIATE` write transactions | Multiple stdio/HTTP MCP processes, CLI calls, and the daemon safely share `queue.sqlite` without write-lock failures. |
| **Event-Driven Wakeups** | Darwin `notify_post("io.github.ginhoor.gemini-worker.queue-changed")` + `QueueWakeupWaiter` | Enqueue, cancel, finish, state transitions, and `notifications/cancelled` wake waiters immediately without tight polling loops. |
| **Settings Optimistic CAS** | `Preferences.save` re-reads and compares `settings.json` before and during write + atomic rename (`0600`) | Prevents silent clobbering when Settings UI and external editors race. |
| **Project Overlap Serialization** | Case-insensitive canonical path prefix overlap (`overlap(a, b)`) across `project`/`folder` | Prevents two concurrent Task jobs from mutating the same or parent/child directory simultaneously; disjoint subdirectories run in parallel up to `max_running`. |
| **Conversation Serialization** | Active conversation ID matching in `schedule()` and `expireStaleQueued()` | Two turns targeting the same Gemini conversation never run concurrently. |
| **Serialized Queue Expiry Cap** | `QueueStore.expireStaleQueued` refreshes `changed` (`refreshInterval = min(60s, max(1s, maxAge/4))`) while a queued job is blocked by `project_overlap`, `same_conversation`, `capacity_limit`, or `flow_concurrency_limit`, up to the hard total cap `serialized_queue_expire_seconds` (default `1,800s` = 30m from `created`, `0` = unlimited) | Legitimately serialized jobs do not falsely fail at the 10-minute blocked-queue timeout while waiting behind active predecessors, yet never hang forever behind long or stalled chains. |
| **Adaptive Polling Cadence** | `pollIntervalSeconds(activeCount:)`: `≤1 → 4s`, `2–3 → 6s`, `4–6 → 9s`, `≥7 → 12s` | Bounds AX tree scan CPU overhead as concurrency scales up. |
| **Usage Refresh Coalescing** | Single background timer in `DesktopQueue`: active interval `60s`, idle interval `1800s`, minimum attempt cooldown `60s`; manual `usage_limits(refresh=true)` serialized via `maintenance` table | Prevents repeated Settings window reloads from interfering with dispatch. |
| **Retention Pruning Safety** | Runs only when queue, recovery, and maintenance are completely idle (every `6h` or on policy change); protects all non-terminal jobs, all `unconfirmed` jobs, active `parent` chains, and pending `recovery` rows | Never deletes active, unconfirmed, or parent-referenced records. |
| **Idle High-Memory Auto-Restart** | `shouldAutoRestartGemini(...)` requires `active == 0`, `queued == 0`, no pending recovery/maintenance, `Gemini.app` not frontmost, no draft, and `1800s` cooldown | Reclaims bloated `Gemini.app` memory (default `3072 MB`) without interrupting user input or jobs. |
| **Request Deduplication** | `jobs.dedup UNIQUE` keyed by `request_id` (`^[a-zA-Z0-9._:-]{1,120}$`) | Identical `(request, parent)` returns the existing job idempotently; mismatched payload for the same `request_id` throws an error. |

---

## 3. Hard Limits & Configurable Bounds

| Parameter / Resource | Default | Hard Bounds / Cap | Source |
| --- | --- | --- | --- |
| Prompt length | — | `1–24,000` UTF-16 chars (including `projectPrompt` prefix), no NUL bytes | `App/WorkerClient.swift` |
| Inactivity stall `timeout` | `600s` (`chat`) / `900s` (`task`) | `30–3,600s` (no total wall-clock limit; resets on AX fingerprint change; `mode=task` with structured `project` supplements bounded workspace mtime liveness up to a hard cap without AX progress) | `App/WorkerClient.swift`, `App/Queue.swift`, `App/QueueWatchdog.swift`, `gateway/internal/server/prompt.go` |
| `result_by_id` `wait_seconds` | `15s` | Clamped to `0–45s`; short-circuits in `2s` on UI blocker | `App/WorkerClient.swift` |
| `max_running` (local concurrency) | `5` | `1–15` (enforces Google official Gemini Tasks hard cap of `15`; legacy values `> 15` auto-clamp to `15`, and manual active sidebar tasks are counted pre-dispatch) | `App/Settings.swift` |
| `queue_expire_seconds` | `600s` (10 min) | `0` (disabled) or `60–86,400s` (unblocked/desktop-blocked queued jobs fail with `queue_expired`) | `App/Settings.swift` |
| `serialized_queue_expire_seconds` | `1,800s` (30 min) | `0` (unlimited) or `300–86,400s` (hard total wait cap from `created` for jobs serialized behind active work) | `App/Settings.swift` |
| `retention_days` / `retention_max_jobs` | `30d` / `1,000` | `0` (unlimited) or `1–3,650d` / `10–100,000` | `App/Settings.swift` |
| `auto_restart_gemini_mb` | `3,072 MB` | `0` (disabled) or `1,024–16,384 MB` | `App/Settings.swift` |
| `self_heal_auto_restart` | `true` | L3 queue self-heal restart toggle (30m cooldown, max `2/hour` circuit breaker; never clears user drafts or interrupts frontmost interaction) | `App/Settings.swift`, `App/QueueWatchdog.swift` |
| `google_flow_enabled` / `google_flow_video_resolution` / `google_flow_max_credits` | `true` / `720p` / `100` | Optional local Google Flow MCP media priority (`360p`\|`720p`, `0–1,000` credits cap, single attempt per job with automatic Gemini App fallback) | `App/Settings.swift`, `App/GoogleFlowUpstream.swift` |
| `double_esc_kill_switch` / `physical_confirm_gate` | `true` / `false` | Double-Esc (80–350ms) global emergency stop; opt-in hardware HID physical confirmation HUD for clearing non-empty user drafts (30s fail-closed) | `App/Settings.swift`, `App/SecurityGuardrails.swift` |
| `list_jobs` `limit` | `20` | Clamped to `1–500` | `App/WorkerClient.swift` |
| Stdio MCP concurrent tool calls | `16` | `DispatchSemaphore(value: 16)` | `App/MCPServer.swift` |
| Relay session binding TTL | `30 days` | Auto-pruned under `<dataDir>/relays/` (`0600`) | `App/RelayPlugin.swift` |
| Rotating daemon log | `worker.log` | Rotates at `2 MiB` (`worker.log.1`), `0600` | `App/L10n.swift` |

---

### Generated image delivery

- The runner serializes clipboard operations on the desktop queue. Image capture targets generated cards within the matched reply and uses its contextual menu. A second clipboard write or concurrent input can interrupt capture. Retry with `recover_answer` on the original job. Recovery waits up to 120 seconds.
- Per reply, capture up to 8 images with a 64 MiB combined PNG budget. Input limits per card are 64 MiB, 8,192 pixels per edge and 24 megapixels. The cache uses per-job directories and SHA-256 filenames. SQLite stores only metadata in the nullable `jobs.image_manifest` column. Older rows remain readable.
- `done` means the turn finished. Inspect `image_error` for partial results, including `image_not_found` on dedicated generation jobs, `image_clipboard_busy`, `image_copy_timed_out` and `image_export_failed`. Existing text remains available. A failed recapture retains previously collected images.
- `result_by_id` and `recover_answer` support `image_mode` of `file` (default), `preview`, `inline` or `none`. The two binary modes append standard PNG image blocks within a combined 24 MiB budget before Base64. File paths are local to the Mac. Only local stdio `generate_image` can request a separate export to an existing directory. Exported copies survive history pruning.

## 4. Security & Remote MCP Contract

### 4.1 Local-Only Default Invariant
- The menu-bar app (`Gemini Worker.app`) and stdio `GeminiWorker mcp` open **zero listening sockets**.
- All runtime files live in `~/Library/Application Support/Gemini Worker/` (`0700` dir / `0600` files), including optional read-only `update.json` (24h cached GitHub Releases metadata via conditional `ETag`, never auto-downloads or executes binaries; disable via `"check_for_updates": false` or `GEMINI_WORKER_NO_UPDATE_CHECK=1`). Local MCP-vs-daemon version drift (`mcp_restart_recommended`) is computed purely offline from `ready.json`.
- Marked local scripts (`# gemini-worker:run`) are **disabled by default** (`autoRunMarkedScripts = false`), decoupled from `autoAllowAllCommands`, and run in an isolated POSIX process group (`POSIX_SPAWN_SETPGROUP`) with bounded output and full process-group termination on timeout.
- Gemini inline approvals perform **zero secondary content validation** (strictly binary user-controlled policy: when `autoAllowAllCommands` is `true`, all matched inline command/permission/extension cards and in-app MCP connect sheets pass straight through; when `false`, Worker performs zero auto-clicks and shows zero secondary review popups, leaving approval directly in Gemini.app). Structural UI boundaries always exclude macOS system sheets and interactive question cards; `SafeAttachmentReader` protected secret-path checks apply solely to local `--attach` file reads.
- Clipboard contents are snapshotted via `PasteboardSnapshot` and restored unless the user copied new content in the interim (`changeCount` guard).

### 4.2 Opt-In Hardened Remote HTTP MCP (`GeminiWorker mcp-http`)

Only active when explicitly started by the user via `GeminiWorker mcp-http serve`. Designed for loopback binding (`127.0.0.1:18488`) behind `tailscale serve` (private Tailnet, recommended) or `tailscale funnel` (public HTTPS).

| Defense Layer | Enforcement |
| --- | --- |
| 1. **192-bit Hidden Path Prefix** | Exact constant-time match on `/<path_secret>/mcp`; mismatches return silent empty `404` with zero `Server` header. |
| 2. **256-bit Master Key + Stateless HMAC-SHA256 Sub-Tokens** | Short-lived `gwt1.<payload>.<sig>` tokens (`60s–24h` TTL), optional IPv4/IPv6 CIDR binding, instant JTI revocation (`mcp-http revoke <jti>`). |
| 3. **Query-String Isolation** | `?token=` disabled by default; even with `--allow-query-token`, permanent `gwk_` master keys are architecturally rejected on URLs (only `gwt1.` expiring tokens accepted). |
| 4. **Per-IP Sliding-Window Fail2Ban** | `5` bad-path or auth failures in `5 min` bans the client IP for `15 min`; `X-Forwarded-For` trusted **only** from loopback proxies (`127.0.0.1` / `::1`). |
| 5. **Host & Origin Isolation** | Rejects malformed `Host` (`400`) and blocks all cross-origin browser `Origin` headers (`403`) unless explicitly allowlisted via `--allow-origin`, mitigating CSRF & DNS Rebinding. |
| 6. **Resource Ceilings** | `15s` socket read/write timeout, `16 KiB` header cap, `512 KiB` body cap (`413`), `64` max sessions (`503`), `16` max concurrent RPCs (`503`). |
| 7. **Session-Token Binding & `readonly` Scope** | `Mcp-Session-Id` is bound to SHA-256 of the authenticating token (`403` on mismatch); `readonly` tokens filter `tools/list` and block mutating tools (`submit`, `followup`, `cancel_job`, `clear_blocker`) with JSON-RPC `-32003`. |
| 8. **Idle Auto-Shutdown & Redacted Audit Log** | Automatically shuts down after `--idle-timeout` minutes (default `60m`); logs only IP, method, status, scope, and JTI to `<dataDir>/remote-mcp.log` (`0600`) — never tokens, path secrets, or prompts. |

### 4.3 Opt-In Loopback-Only OpenAI & Jobs HTTP API Gateway (`GeminiWorker api-gateway`, Phase 1)

Only active when explicitly started via `GeminiWorker api-gateway` (`127.0.0.1` or `::1`, default port `18489`; non-loopback binds are hard-refused in Phase 1). Reuses `queue.sqlite` (`owner_key_id TEXT NOT NULL DEFAULT 'local'`) with zero impact on existing CLI/MCP workflows:
- **Digested Multi-Key Auth**: `GeminiWorker api-key <create|list|revoke>` persists only salted HMAC-SHA256 digests in `<dataDir>/api-keys.json` (`0600`), enforces scopes (`chat`, `media`, `jobs:read`, `usage:read`), CIDR allowlists, optional TTL, Fail2Ban, and rejects URL query credentials (`401`).
- **Tenant Isolation & Scoped Idempotency**: Every HTTP job is tagged with `owner_key_id = key.key_id`; cross-key and `'local'` job lookups/cancels/continuations return `404 job_not_found`. `Idempotency-Key` is scoped to `<key_id>:<sha256(endpoint:idem_key)>` with canonical payload hash verification (`409 idempotency_key_conflict` on payload mismatch).
- **Quotas, Guardrails & Lifecycle**: Enforces per-key sliding-window RPM across all authenticated endpoints (`429`; prefer `GET /v1/jobs/{job_id}?wait_seconds=15..30` long-polling), atomic `max_concurrent_jobs` (`429`), atomic UTC `daily_job_quota` counted by created job records including canceled jobs without refund on cancel (`429`), upstream `usage.json` quota circuit breaker (`429`), `paused`/UI-blocker preflight (`503`), `504 gateway_timeout` preserving `x_job_id`, and `poll`+`MSG_PEEK` TCP disconnect cleanup (`queued` jobs auto-canceled). Hard-blocks `task`, host paths/attachments, `# gemini-worker:run`, and outbound secrets (`400`). Full specification: [docs/API_GATEWAY_P1.md](API_GATEWAY_P1.md).
