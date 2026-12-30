# Changelog

All notable changes to **Gemini Worker MCP** are documented in this file.

## [4.1.0] - 2026-12-30

> Highlights since `v4.0.4` (see GitHub Releases for `v3.8.0`–`v4.0.4` release notes).

### Added
- **Pure-Go Intranet HTTP API Gateway — Phase 2 · Milestone 1 (`gateway/`, `deploy/`, `docs/API_GATEWAY_P2.md`, #54)**:
  - Introduced an independent pure-Go (`CGO_ENABLED=0`) HTTP/SSE/Media API Gateway binary (`gemini-worker-gateway`) using `net/http` and pure-Go `modernc.org/sqlite` dual-pool WAL access (read-only pool with `query_only=ON` for zero steady-state write locks; serialized `BEGIN IMMEDIATE` writer).
  - **Strict Loopback & Tailnet-Only Security Baseline**: binds strictly to `127.0.0.1` / `::1` / `localhost` (default `127.0.0.1:18489`) and hard-rejects `0.0.0.0`, `[::]`, LAN/WAN hosts, `--allow-remote-bind`, `--funnel`, and `--tailscale funnel`. Supports anti-spoofing `--trust-proxy` (rightmost valid `X-Forwarded-For` IP only when peer is loopback), bounded in-memory `IPFail2Ban` (4096-entry cap), salted HMAC-SHA256 `api-keys.json` (`0600`) with fail-closed `503 registry_corrupt`, scoped idempotency (`409 idempotency_key_conflict` + disconnect-safe replay), zero-existence-side-channel `404` tenant isolation, outbound redaction, and `0600` control-char-sanitized audit logs.
  - **Multimodal & Streaming Media Endpoints**: added `POST /v1/images/generations` (`images`/`media` scope), `POST /v1/videos/generations` (`videos`/`media` scope, async `202 Accepted`), inline Base64 reference/start/end frame staging with magic-byte sniffing & automatic GC, atomic UTC `daily_media_quota`, and `GET`/`HEAD /v1/jobs/{job_id}/media/{filename}` streaming via `http.ServeContent` with native HTTP Range `206` support, SHA-256 manifest allowlisting, and `O_NOFOLLOW` traversal defense.
  - **Operations Helpers**: added `deploy/gateway-ctl.sh` (`build`, `render-plist`, `start`, `stop`, `status`, `tailscale-serve on|off|status` with hard-refusal of `funnel`, PID+comm verification, startup rollback, and XML escaping) and `deploy/io.github.ginhoor.gemini-worker-gateway.plist.template`.
  - Marked legacy Swift `GeminiWorker api-gateway` (Phase 1) as deprecated opt-in fallback while preserving instant rollback and P1 test coverage.
- **Opt-In Loopback OpenAI & Async Jobs HTTP API Gateway — Phase 1 (`App/APIGatewayServer.swift`, `App/APIKeyStore.swift`, `docs/API_GATEWAY_P1.md`, #53)**:
  - Added `owner_key_id TEXT NOT NULL DEFAULT 'local'` tenant isolation to `queue.sqlite` (idempotent in-place migration) so local CLI/MCP jobs remain hidden (`404`) from HTTP API keys, and hard-blocked `# gemini-worker:run` / `# gemini-ax:run` local script execution for all non-`local` jobs in the desktop approval monitor.
  - Added OpenAI-compatible `/v1/chat/completions` (stateless transcript + `X-Gemini-Parent-Job-Id` continuation + SSE keepalives & disconnect cancellation), `/v1/jobs` async lifecycle with long-polling, `/v1/models`, `/v1/usage`, `/v1/health`, `/healthz`, and `GeminiWorker api-key <create|list|revoke>`.
- **Native Codex & DSH Quota-Saving Relay Support (`extensions/codex/`, `extensions/dsh/`, `App/RelayPlugin.swift`, #52)**:
  - Bundled native Codex subagent/skill pack (`agents/gemini-worker-relay.toml`, non-destructive `hooks.json` merge) and DSH local Cordis relay plugin (`systemPrompt.context`, `/gemini-worker-relay`, `/gemini-worker-off`) inside `Gemini Worker.app`.
  - Extended `install-plugin --target <antigravity|claude|codex|dsh|all>` and `relay-hook --harness <antigravity|claude|codex|dsh>`.
- **Release Packaging & CI/Release Pipeline (`scripts/package-release.sh`, `.github/workflows/`)**:
  - Updated `scripts/package-release.sh` to build and package `gemini-worker-gateway-v4.1.0-macos.zip` (Universal 2 `arm64`+`x86_64`, `CGO_ENABLED=0`, `-ldflags` version injection, plus `deploy/` & `docs/API_GATEWAY_P2.md`) alongside `Gemini-Worker-v4.1.0-macos.zip`, covered by a unified `SHA256SUMS.txt`.
  - Updated CI & Release workflows with Go toolchain setup (`^1.26.0`), `go vet`, `go test -race -count=1`, cross-arch pure-Go build checks, `bash -n deploy/gateway-ctl.sh`, `plutil -lint`, and single-source `VERSION` parity checks across Swift and Go.

### Fixed
- **Hardened `connect` `HOME` override & uninstalled client guards (`App/RelayPlugin.swift`, `App/WorkerClient.swift`, #50)**:
  - Respected `HOME` environment overrides consistently across `connect` / `install-plugin` / `sync-skills` and avoided creating config files/directories for uninstalled MCP clients.

## [3.7.2] - 2026-12-24

### Fixed
- **Eliminate overnight `busy_or_draft` deadlock on Gemini's Image/Video Studio gallery tabs (`App/Desktop.swift`, `App/Queue.swift`, `App/WorkerClient.swift`)**:
  - Excluded standalone Image/Video Studio gallery views (`media_gen_gallery_*`, `media_gen_filter_tab_*`, `media_gen_template_*`, and panes missing `tab_stop_model_selector`) from `hasActiveMediaToolComposer(in:)` so an empty gallery tab cleanly triggers `ambiguous_selection` → `tryAutoRecoverGeminiWindowState` back to New Chat (while strictly refusing to switch away if any text, enabled `send_button`, or attachment chip is present).
  - Updated `Screen.idle()` (`isBusyOrSendReady`) to treat a **disabled** `send_button` (`AXEnabled == false`) alongside an empty composer (`AXValue == ""`) as idle rather than `busy_or_draft`.
  - Prevented a launch-side composer wait in `Queue.schedule()` from starving active-job polling on the currently open conversation.
  - Added a 10-minute abandoned-draft escalation threshold (`composerBlockerGrace = 600s`) in `WorkerClient.watch`: short/normal drafts (0–10 min) stay quietly queued at 0 tokens and auto-resume once cleared, while genuinely abandoned drafts escalate well before the 1-hour `queue_expired` timeout.

## [3.7.1] - 2026-12-23

### Fixed
- **Silent queue-wait & auto-recovery for transient `draft_present` / composer-busy states (`App/Desktop.swift`, `App/Queue.swift`, `App/WorkerClient.swift`)**:
  - Routed `Queue.tick`, `Queue.schedule`, and `Desktop.select` through `ensureIdleScreen` (0.25s SwiftUI AX settling + bounced Worker draft auto-clear) instead of raw `screen.idle()`, eliminating transient false `draft_present` hits during rapid concurrent multi-conversation polling.
  - Hardened `shouldAutoClearReturnedDraft` (`normalizeDraftComparisonText`) to normalize `\r\n`, trailing line spaces, and attachment placeholder `\u{fffc}` when matching exact bounced Worker prompts (expanding `recentWorkerPrompts` to prioritize active/queued prompts + last 100 jobs), while strictly preserving genuine user drafts untouched.
  - Stopped misclassifying active user typing/clicking (`!canDrive(app)`) as `draft_present` (reports `user_interacting` instead), shortened composer-wait probe intervals to `2.0s` when queued jobs are waiting, and added throttled privacy-clean diagnostic logging (no prompt content).
  - Converted composer occupancy states (`draft_present`, `busy_or_draft`, `existing_attachment`) into non-interrupting queue-wait states (`wait_reason`, `client_action: "watch_or_wait"`): `submit`, `result_by_id`, and `watch` stay quietly parked in the queue at 0 LLM tokens and auto-resume the moment the draft clears, while structural blockers (`open_gemini`, `need_one_gemini_window`, `open_sidebar`, `dialog_or_minimized`, `paused`, etc.) and explicit `cancel_requested` stops continue to alert promptly.

## [3.7.0] - 2026-12-23

### Added
- **Native Gemini Omni Video & GIF Generation (`generate_video` MCP tool + `video` CLI, `App/GeminiVideoCapture.swift`, `App/ReplyVideos.swift`, `App/Desktop.swift`, `App/WorkerClient.swift`, `App/MCPServer.swift`, `App/QueueStore.swift`)**:
  - Drives Gemini macOS desktop app's native Video tool (`+ Attach → Create video`) via pure Accessibility APIs with full native UI parameter control:
    - `duration`: `10` (standard) or `15` (extended on AI Ultra) seconds
    - `aspect_ratio`: `16:9` (landscape) or `9:16` (vertical portrait for TikTok/Reels/Shorts)
    - `format`: `video` (H.264 MP4 with synchronized native audio) or `gif` (~3s looping animation)
    - `attachments`: up to **5** local reference images (opening frame, character, product, style) pasted into Gemini Omni for identity and visual consistency (local stdio only; `SafeAttachmentReader.maxAttachments` raised from 4 to 5, total budget 40 MiB).
  - Captures completed `video_generation_rich_video` cards cleanly via the card's native `Name:download` AX action and controlled `save-panel` (`NSSavePanel`) staging without stealing focus or injecting keyboard shortcuts, storing verified MP4/GIF files under content-addressed `videos/<job_id>/<sha256>.{mp4,gif}` (mode `0600`) with automatic cleanup of temporary download staging and `queue.sqlite` `video_manifest` retention pruning.
  - Zero-FFmpeg native `AVFoundation` + `CoreGraphics` video inspection (`width`, `height`, `duration_s`, `fps`, `has_audio`) and automatic **2×2 keyframe contact sheet** (`<sha256>.preview.png`) returned when calling `result_by_id` / `recover_answer` with `image_mode="preview"`.
  - Supports multi-turn scene extension and editing via standard `followup` on the returned `job_id`.
- **Fixed pasted image attachment tracking (`App/Desktop.swift`)**:
  - Updated `attachLocalFiles`, `clearExactWorkerDraft`, `select`, and `clearComposer` to recognize Gemini's `AXButton(desc="预览附件" / "Preview attachment")` chip, wait until the attachment `AXBusyIndicator` finishes uploading before pressing Send, and cleanly invoke the native `移除附件` / `Remove attachment` AX action on rollback.

## [3.6.2] - 2026-12-23

### Fixed
- **Enforce Gemini's official 15-task hard concurrency limit and eliminate false `done` completions on task-limit refusal (`App/Settings.swift`, `App/Desktop.swift`, `App/Queue.swift`, `App/QueueStore.swift`, `App/WorkerClient.swift`, `App/GeminiAX.swift`, `App/MCPServer.swift`)**:
  - Tightened `Preferences.maxRunningRange` (and Settings UI / MCP schema / docs) from `1...50` to `1...15` to match the official Gemini macOS desktop app's hard 15-task ceiling, while automatically clamping legacy `settings.json` values (`> 15`) down to `15` on load so existing installations upgrade seamlessly without `config_error`.
  - Added dual-source pre-dispatch concurrency accounting (`evaluateConcurrencyGate` + `SidebarQueue.isActiveTask` + `Screen.allActiveSidebarConversationIDs`) combining Worker-managed running jobs with manually started active sidebar conversations (`进行中` / `需要注意` / `In progress` / `Needs attention`), keeping excess batch tasks safely `queued` instead of creating `超出任务数量上限` conversations.
  - Added `parseGeminiTaskLimitReply` in `inspectTurn` (and `recover`) to detect Gemini's task-limit refusal replies (e.g., `当前正在运行的任务过多（上限：15 个）。请等待部分任务完成后再启动新任务。` / English / Traditional Chinese / Japanese / Korean equivalents) so rejected turns are **never** marked `done`; new-conversation refusals are safely auto-requeued via `QueueStore.requeueAfterTaskLimit` with cooldown backoff (up to 5 attempts before `error: gemini_task_limit_exceeded` / `TASK_LIMIT_EXCEEDED`).
- **Fast-fail queued jobs on Gemini quota exhaustion (`App/Desktop.swift`, `App/Queue.swift`, `App/QueueStore.swift`, `App/WorkerClient.swift`)**:
  - Added `quotaExhaustionInfo(from:)` and `parseGeminiQuotaExhaustedReply` / `detectQuotaExhaustedBanner` so when Gemini's 5-hour or weekly quota reaches `100%` with `0` AI credits remaining (re-verified live whenever cached usage is older than 30s), queued jobs fail fast with `quota_exhausted: <window> (<reset_text>)` (`error_code: "QUOTA_EXHAUSTED"`, `error_responsibility: "upstream"`) instead of waiting indefinitely or failing with misleading `model_unavailable` / `model_not_applied`.
  - Detected disabled (`AXEnabled == false`) model picker options in `selectModel` and upgraded quota-triggered launch failures to `quota_exhausted`, releasing any queued `followup` `parent` lock cleanly in `QueueStore.finish` and surfacing `quota_exhausted` / `quota_exhausted_reason` in `ready.json`.
- **Harden `attach()` folder menu matching against transient batch `folder_not_connected` flakes (`App/Desktop.swift`)**:
  - Added short polling (`until`) for SwiftUI `ConnectedFolderScrollMenuItem` rows to finish populating after opening the Folder menu, plus one automatic menu reopen retry before reporting `folder_not_connected`.

## [3.6.1] - 2026-12-23

### Fixed
- **Prevent background `Gemini.app` from unexpectedly jumping to the foreground (`App/Desktop.swift`, `App/Queue.swift`, `App/GeminiAX.swift`)**:
  - Scoped `tryAutoRecoverGeminiWindowState` strictly by error reason (`windowRecoveryPlan`) and added a `0.25s` double-check before `needsFullWindow` menu activation so `ambiguous_selection` / `open_sidebar` / transient AX hiccups never trigger `Window → Gemini` menu activation.
  - Tightened `findNewChatSidebarButton` (`isNewChatSidebarButton`) to match only explicit New Chat buttons and strictly exclude `sidebar_header_search` (`搜索`), `sidebar_toggle`, app logo, and Agent buttons so transient label reads never click Search and steal focus.
  - Added non-intrusive `BackgroundFocusGuard` across `DesktopQueue.tick`, `Monitor.visitPendingConversation`, `tryAutoRecoverGeminiWindowState`, `readUsageLimits`, and `restartGeminiAppGracefully` to immediately restore the user's previous frontmost application if Gemini steals foreground focus or jumps above it during background automation (while strictly yielding to intentional user mouse clicks or `⌘Tab`).
  - Increased graceful termination wait in `restartGeminiAppGracefully` from `8s` to `12s` for high-RSS restarts.

## [3.6.0] - 2026-12-22

### Added
- **App-only MCP App controls (`worker_ui_action`) & dynamic `notifications/tools/list_changed` (`App/MCPServer.swift`, `App/MCPAppUI.swift`, `App/WorkerClient.swift`, `App/Settings.swift`)**:
  - Added app-only `worker_ui_action` (`_meta.ui.visibility: ["app"]`, blocked under read-only remote scopes) supporting `get_controls`, `set_defaults`, `toggle_pause`, `answer_question`, and confirmed `clear_blocker`.
  - Advertised `capabilities.tools.listChanged: true` and added live `mcp_tools.generate_image` toggle: disabling it hides `generate_image` from `tools/list`, emits JSON-RPC `notifications/tools/list_changed` over stdio, and returns `[FEATURE_DISABLED]` if called directly.
  - Upgraded the SEP-1865 MCP App side panel with `hostContext.locale` detection + `简/EN` switch, Quick Controls card (Pause/Resume Dispatch, Chat/Task model & thinking defaults, Image Tool routing toggle), inline interactive Question Card answer/custom-text/dismiss controls, `model_downgraded` / `incomplete` job pills, and a dismissible Gemini History/Memory hygiene tip.
- **Explicit Completion Contract: `actual_model` downgrade detection, `partial_answer` preservation, and structured `error_code` (`App/Desktop.swift`, `App/Queue.swift`, `App/QueueStore.swift`, `App/WorkerClient.swift`)**:
  - Recorded `actual_model` and `incomplete` columns in `queue.sqlite` (rolling-upgrade safe `ALTER TABLE` migration).
  - Captured `actual_model` after dispatch and on completion, surfacing `model_downgraded: true`, `model_downgrade_reason`, and `error_code: "MODEL_DOWNGRADED"` when Gemini resolves an explicit non-auto model to a different model.
  - Preserved mid-turn partial assistant text (`extractPartialAssistantText`) on `stalled_timeout`, `canceled`, `gemini_session_ended`, and `gemini_failed_turn` under `incomplete: true` + `partial_answer` (distinct from verified complete `answer`).
  - Added machine-readable `error_code` and `error_responsibility` (`caller` / `operator` / `worker` / `upstream`) fields on job summaries.
- **Safe multimodal local attachments & secret path protection (`App/SafeAttachments.swift`, `App/ApprovalRules.swift`, `App/Desktop.swift`, `App/MCPServer.swift`)**:
  - Added `attachments` (up to 4 local PNG/JPEG/WebP/GIF/PDF files) on local stdio MCP (`submit` / `followup` / `generate_image`, blocked over remote HTTP MCP) and CLI (`--attach` / `--image`), delivered via Accessibility `Edit -> Paste` with full `NSPasteboard` snapshot restoration.
  - Enforced POSIX `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` bounded single-fd reads (`20 MiB` per file / `32 MiB` total), strict magic-byte MIME sniffing, and a secret/credential path denylist (`.env*` excluding templates, `*.pem`/`*.key`, SSH keys, `.git/`, Keychains, worker secret configs) also applied to non-YOLO `ApprovalRules`.
- **Hardened `connect` transactions, `openclaw`/`pi` adapters, and drift/override diagnostics (`App/RelayPlugin.swift`, `App/Doctor.swift`)**:
  - Added `openclaw` (`~/.openclaw/mcp.json`) and `pi` (`~/.pi/agent/mcp.json`) client support plus `GeminiWorker connect status` and skill sync targets.
  - Added exclusive `flock` locking (`connect.lock`), two-phase ownership tracking (`connect-state.json` with SHA-256 managed entry fingerprints), post-write read-back verification (`[CONFIG_VERIFY_FAILED]`), drift detection, and higher-precedence env/MDM/duplicate-server override detection surfaced in `doctor`.
- **Zero-dependency JSON Schema validation, standardized CLI exit codes, model aliases, and conversation auditing (`App/SchemaValidator.swift`, `App/WorkerClient.swift`, `App/AppEntry.swift`, `App/Desktop.swift`, `App/Doctor.swift`)**:
  - Added `--schema <path|json>` on `GeminiWorker result` and standalone `GeminiWorker validate-schema` (raw JSON and fenced ```` ```json ```` extraction) with standardized exit codes (`0` success, `1` runtime/schema mismatch, `2` CLI usage/invalid schema, `130` SIGINT).
  - Added `GeminiWorker conversations [--stale-hours N]` read-only Worker-managed conversation lifecycle audit.
  - Added `builtInModelAliases` (`helium` → `hydrogen`, `argon` → `neon`, `flash-lite` / `helium-low` → `auto`, plus `gemini-` prefix stripping) and `gemini_hygiene` check (`History ON` / `Memory OFF`) in `doctor`.

## [3.5.5] - 2026-12-20

### Fixed
- **Fix false `folder_not_connected` on Gemini `1.159.4+` scrollable/searchable Task folder menu (#30, thanks @550934135-lgtm) (`App/Desktop.swift`)**:
  - Detected and skipped outer container `AXMenuItem` wrappers (`ConnectedFolderScrollMenuItem`: `AXMenu -> AXMenuItem -> AXScrollArea -> AXMenuItem`) via `isNestedMenuOptionContainer` so `attach(_:_:_:)` matches only the leaf folder item instead of double-matching both container and leaf.
  - Added direct `kAXValueAttribute` inspection (`~/...`) on leaf folder items in `attach(_:_:_:)` and updated `collectMenuOptions` / `extractMenuOptionIndices` to traverse through nested container `AXMenuItem`s.

## [3.5.4] - 2026-12-18

### Fixed
- **Fix `model_menu_missing` / `thinking_menu_missing` when Gemini's model picker popover opens on macOS 26 (#16) (`App/Desktop.swift`)**:
  - Replaced the brittle 2-level hardcoded `AXPopover -> child -> child -> AXButton` lookup in `choices(_:)` / `selectModel(...)` with recursive bounded option extraction (`extractMenuOptionIndices` / `collectMenuOptions`) supporting arbitrary SwiftUI popover nesting depths, `AXMenuItem` / `AXRadioButton` / `AXCheckBox` / clickable `AXGroup` rows, and combined title + subtitle child text (`menuOptionLabel`, e.g., `"代码和复杂工作 4 Carbon"`).
  - Expanded open-popover discovery (`candidatePopoverContainers`) across `anchor.children`, `composer`, `pane`, `window.children`, auxiliary `NSPopoverWindow`s on `app.AXWindows`, and `kAXFocusedUIElementAttribute` parent climb — with semantic disambiguation (`selectMatchingMenuContainerIndex`) between the model popover and thinking-level submenu.
  - Reuses an already-open model popover instead of toggling it closed on retry, strips leading checkmark glyphs (`✓`) in `modelName` / `levelName`, cleanly cancels open popovers on errors, and applies the same multi-container lookup to the Task folder menu (`attach`) and `clearComposer`.

## [3.5.3] - 2026-12-17

### Added
- **Non-destructive automatic window self-healing before reporting UI blockers (`App/Desktop.swift`, `App/Queue.swift`)**:
  - When `Screen(app)` encounters an accidental minimized window (`dialog_or_minimized`), hidden app (`⌘H`), Gemini mini/compact mode (`open_full_window` / `need_one_gemini_window`), collapsed sidebar (`open_sidebar`), or unselected sidebar state (`ambiguous_selection`), the scheduler now automatically attempts non-destructive recovery (`tryAutoRecoverGeminiWindowState`) before surfacing a blocker to callers:
    1. Unhides `Gemini.app` if hidden (`⌘H`).
    2. Unminimizes a minimized main window (`AXMinimized = false`), strictly skipping `open-panel` and `AXSheet` dialogs.
    3. Clicks Gemini's mini-window expand control or `Window` / `File` restore-main-window menu item to return from mini/compact mode to the full main window.
    4. Re-expands a collapsed left sidebar (`sidebar_toggle`).
    5. Restores sidebar selection (`New Chat`) when no conversation is selected and no unsent draft exists.
  - Rate-limited and user-activity aware (`> 1.5s` idle), never touches drafts, never clicks Send, and never touches macOS system sheets.

## [3.5.2] - 2026-12-17

### Improved
- **Red-flag preemption & deterministic top-to-bottom sequential sidebar polling (`App/Queue.swift`, `App/Desktop.swift`, `App/GeminiAX.swift`)**:
  - `DesktopQueue.schedule()` now reads visible sidebar order and red-flag (`Needs attention` / `需要注意`) markers via `Screen.visibleSidebarSnapshot()` (O(1) over `AXVisibleRows`).
  - Active jobs whose conversations display a red flag (excluding unanswered interactive multiple-choice question cards and bounded cooldowns) now **preempt regular polling immediately** in top-to-bottom sidebar order, eliminating long waits for permission approvals under high concurrency.
  - Regular due jobs now poll in deterministic top-to-bottom cyclic sidebar order (followed by off-screen jobs before wrapping to row 0), eliminating erratic visual jumping while guaranteeing zero starvation even when Gemini dynamically reorders sidebar rows.
  - Reduced `Monitor.visitPendingConversation()` transient miss backoff from `90s` to `15s` (backing off `45s` on unanswered question cards and `.infinity` only on failed turns) and added a `2.5s` follow-up sweep whenever multiple red-flag conversations are queued in the sidebar.

## [3.5.1] - 2026-12-17

### Fixed
- **Prevent false `need_one_gemini_window` blockers from transient tooltips, floating panels, and Settings sub-windows (`App/Desktop.swift`)**:
  - Updated `geminiMainWindows` to filter out non-standard `AXSubrole` windows (such as `108×20` hover tooltip / popover windows) and tiny non-main auxiliary windows while always preserving `open-panel` dialogs.
  - When multiple standard windows are present (e.g., an open Settings window on a newly added tab or during a transient high-concurrency AX timeout), disambiguate using Gemini's actual main conversation layout (`AXSplitGroup` with `sidebar_toggle` / `AXOutline`) so 1 real main window + 1 Settings/auxiliary window never falsely blocks active jobs, while ≥2 real main chat windows still properly report `need_one_gemini_window`.
  - Expanded `geminiSettingsTitles` with additional Gemini Settings tab names (`Connectors`, `MCP`, `Git`, `Apps`, `Account`, `Privacy`, `Models`, and localized Chinese variants).

## [3.5.0] - 2026-12-17

### Added
- **Desktop extension "Continue" & 3-button "Always allow" card support (`App/GeminiAX.swift`, `App/Desktop.swift`, `App/Settings.swift`)**:
  - Normalized inline action button labels to strip trailing keyboard shortcut badges (`⌘↵`, `⇧⌘↵`, `Esc`, `⎋`) and aggregate child `AXStaticText` on unlabeled SwiftUI buttons; fixed `AXUIElement.label` falling back to `AXTitle` when `AXDescription` is empty.
  - Added paired confirmation support for desktop extension connection cards (`Not now Esc` / `继续 ⌘↵`, `Continue`, `Connect`) — strictly requiring a paired negative button to prevent false positives — 3-button tool permission cards (`不允许 Esc` / `允许一次 ⌘↵` / `始终允许 ⇧⌘↵`, preferring `始终允许` / `Always allow`), and Gemini's follow-up in-app local MCP consent sheet (`要关联到“…”吗？` / `Connect to "…"?` with `取消` / `关联` / `Connect`, strictly guarded against file pickers and generic dialogs).
  - Added a read-only fallback in `detectPendingApprovalCard` so future unrecognized inline consent cards displaying `正在等待输入` / `Waiting for input` alongside 2+ action buttons immediately report `awaiting_approval` / `approval_required` without blindly clicking unknown buttons.
- **Interactive multiple-choice question card decoupling, telemetry & programmatic `answer_question` tool (`App/Desktop.swift`, `App/QueueStore.swift`, `App/Queue.swift`, `App/WorkerClient.swift`, `App/MCPServer.swift`, `App/MCPAppUI.swift`)**:
  - Decoupled `Screen` from the bottom composer so conversations displaying Gemini's bottom multiple-choice / custom-answer question overlay never throw `composer_not_ready` or block other concurrent jobs, and are never auto-clicked in Auto-Allow mode.
  - Added structured `awaiting_question`, `question`, `question_options`, and `question_allows_custom_answer` telemetry (`client_action: "answer_question_in_gemini"`, `watch` `event: "question_required"`).
  - Added the `answer_question` MCP tool (12th tool, blocked under read-only HTTP tokens) and `GeminiWorker answer <job_id> (--choice <1..N> | --text TEXT | --dismiss)` CLI command so orchestrator agents can select numbered options, submit custom answers ("Add another answer"), or dismiss question cards programmatically (including multi-step question transitions).
- **Plain-text clarification guidance in `projectPrompt` (`App/WorkerClient.swift`)**: Updated bilingual Task project context prefixes to instruct Gemini to report path/branch/scope choices in plain text instead of opening interactive question cards whenever possible.

## [3.4.0] - 2026-12-17

### Added
- Generate images with the new `generate_image` MCP tool. It uses the existing Chat queue, request deduplication and watch workflow. Local stdio clients can export additional PNG copies to an existing directory.
- Collect generated images alongside Markdown in Chat, Task, follow-ups and recovery. Image-only replies are supported. Capture errors are reported separately from the answer.
- Retrieve local metadata, previews or full-resolution MCP image blocks with `image_mode`. Managed PNG files expire with job history. Existing jobs can be recovered without resending their prompts.

## [3.3.3] - 2026-12-16

### Added
- **Unified inline Gemini permission card detection & auto-allow (`App/GeminiAX.swift`, `App/GeminiMenu.swift`, `App/Desktop.swift`)**:
  - Generalized approval card matching beyond `"运行命令"` / `"Run command"` (`Deny` / `Allow`) to also recognize Gemini's inline permission/consent cards such as folder/app access prompts (`"要授予对...的访问权限吗？"` with `取消` / `Allow`) and Python package download prompts (`"要让 Gemini 下载 Python 软件包，以便完成此任务吗？"` with `不允许` / `Allow`), supporting both flat and shallowly nested SwiftUI button groups while never touching macOS system sheets (`AXSheet`).
  - Under Auto-Allow (`autoAllowAllCommands: true`), inline permission cards are automatically approved across foreground conversations, visible background sidebar sweeps (`visitPendingConversation`), and in-flight scheduler polls (`inspectTurn` — even when a conversation has scrolled off-screen), while still honoring `reviewCommands`.
  - When Auto-Allow is off, inline permission cards open the review panel with dedicated permission-request labels (without command-remembering or Jev command scoring).
- **Explicit `awaiting_approval` telemetry & `watch` `approval_required` event (`App/Queue.swift`, `App/WorkerClient.swift`, `App/MCPAppUI.swift`)**:
  - Running jobs waiting on an unapproved inline card now surface `awaiting_approval: true`, `approval_prompt`, and `client_action: "ask_user_to_approve_in_gemini"` across `status`, `result_by_id`, `health_check`, `ready.json`, and the SEP-1865 live panel.
  - `GeminiWorker watch` emits `event: "approval_required"` after `blockerGrace` (default 5s) instead of waiting silently until `stall_timeout`, and `result_by_id` short-circuits after 4s of persistent pending approval.

### Fixed
- **Tightened AX observer reconnect for partial registrations (`App/GeminiAX.swift`, `App/GeminiMenu.swift`)**: Retries AX observer registration with bounded exponential backoff (`1s → 2s → 4s → 8s`) whenever fewer than all 5 app-level notifications attach during cold `Gemini.app` startup (previously retried only at `0`), and adds a 12s fallback foreground scan when background sweeps are disabled.
- **Fixed nested-card dismissal verification (`App/GeminiAX.swift`)**: Dismissal checks now verify both `AXUIElement` validity on the Allow button and full card `recheck`, preventing false-positive dismissal reports when the Allow button lives inside a nested HStack group.

## [3.3.2] - 2026-12-16

### Fixed
- **Fail fast on Gemini Task session-ended crash cards (`App/Desktop.swift`, `App/Queue.swift`, `App/WorkerClient.swift`)**:
  - Added multi-signal detection (`isGeminiSessionEndedCard`) for Gemini's fatal session-ended card (e.g., `"出了点问题 / 会话异常结束。请重试，可从之前的消息重新开始对话。"` with `Back` / `Retry` buttons), which lacks both `chat.failedTurnErr` identifiers and `copy-button` / `stop_button`.
  - Checked in both conversation tail rows and non-composer pane overlays (strictly guarded against `copy-button` and approval buttons to prevent false positives).
  - Immediately transitions affected jobs to `state: "error"`, `error: "gemini_session_ended"`, `client_action: "inspect_workspace_before_retry"` (waking `watch` and releasing `project_overlap` locks within seconds instead of waiting until `stall_timeout`).

## [3.3.1] - 2026-12-16

### Fixed
- **Prevent zombie `running` jobs when Gemini stops without an answer after `cancel_job` (`App/Desktop.swift`)**: `inspectTurn` previously checked `canceled(r)` only while `stop_button` was visible; if Gemini had already stopped with no completed answer row (or prompt missing from tail rows), `.cancel` markers were ignored until `stall_timeout` expired, blocking subsequent overlapping-project jobs. `inspectTurn` now immediately converges such idle canceled turns to `canceled`.
- **Auto-reconnect approval AX observers after `Gemini.app` auto-restart (`App/GeminiAX.swift`, `App/GeminiMenu.swift`)**: When `Gemini.app` restarts (e.g., idle high-memory auto-restart) and `Monitor.observe(pid:)` attaches before Gemini's AX server finishes initializing (`0` app-level AX notifications), `GeminiMenu` now retries with exponential backoff (`1s → 2s → 4s → 8s`) and re-attaches automatically once the scheduler observes a ready/busy window.
- **Guard `QueueStore.finish` against overwriting force-canceled jobs (`App/QueueStore.swift`, `App/Queue.swift`)**: `DesktopQueue.schedule` now constrains state transitions with `onlyFromStates: ["running"]` so an in-flight poll cannot overwrite a job force-canceled mid-poll.

### Added
- **Explicit operator force-cancel escape hatch (`GeminiWorker cancel <job_id> --force`, MCP `cancel_job(force: true)`, SEP-1865 Panel Force Cancel)**: Allows operators to immediately transition a confirmed-idle or unreachable zombie `running` job to `canceled` (`error: "force_canceled"`) and release `project_overlap` locks without touching SQLite manually.

## [3.3.0] - 2026-12-16

### Added
- **Read-Only GitHub Release Update Detection (`App/UpdateChecker.swift`)**:
  - Added zero-dependency SemVer update checker querying GitHub Releases (`/releases/latest`) with conditional `ETag` (`If-None-Match` / `304`), 5s timeout, 24h automatic background cadence, and `0600` `update.json` cache.
  - Strictly read-only & privacy-preserving: sends zero telemetry/user data, strictly allowlists `https://github.com/ginhoor/gemini-worker-mcp/` release URLs, never silently downloads or replaces signed binaries, and can be disabled in Settings (`check_for_updates: false`) or via `GEMINI_WORKER_NO_UPDATE_CHECK=1`.
  - Surfaced non-intrusively in the menu bar dropdown (`✨ Update Available` + manual `Check for Updates…` with open-release & copy-upgrade-command actions), Settings header pill badge & Background tab controls, `GeminiWorker check-update [--cached]` CLI, `doctor` / `health_check` cached `update` fields, and the SEP-1865 MCP App live panel.
- **Zero-Network Local MCP Subprocess Version Drift Notice**:
  - `health_check`, `doctor`, and the SEP-1865 live panel now compare the running MCP/CLI process version (`client_version`) against the live menu-bar daemon version in `ready.json` (`version`). After a `--hot-upgrade`, stale long-lived MCP host subprocesses automatically surface `mcp_restart_recommended: true` and `client_version_notice` reminding users to restart the host client (e.g., DSH / Antigravity / Claude Code) to pick up updated tools and instructions.

## [3.2.3] - 2026-12-16

### Fixed
- **Eliminate continuous Gemini.app & WindowServer high CPU from off-screen sidebar AXOutline traversal (`App/Desktop.swift`, `App/GeminiAX.swift`, `App/Queue.swift`, `App/Doctor.swift`)**:
  - `Screen(app)` now resolves the active sidebar selection in O(1) via `AXSelectedRows` (falling back to `AXVisibleRows`) and batches AX attributes via `AXUIElementCopyMultipleAttributeValues`, avoiding full off-screen `AXOutline` row materialization on every poll.
  - Approval-card monitoring (`GeminiAX.swift`) now gates sidebar sweeps via `shouldTriggerSidebarSweep` and scans visible rows lazily instead of repeatedly traversing hundreds of off-screen conversations.
  - Increased idle scheduler probe interval from `5s` to `15s` in `ready` / `paused` states (`idleProbeIntervalSeconds(state:)`), and exposed `sidebar_visible_conversation_count` alongside `sidebar_conversation_count` in `GeminiWorker doctor`.

## [3.2.2] - 2026-12-16

### Improved
- **Immediate post-dispatch `watch` guidance (eliminates the pre-watch vulnerable window)**: Strengthened MCP `initialize.result.instructions`, `submit`/`followup` tool descriptions, inline `next_step` hints, `SKILL.md`, and `docs/CONTRACTS_AND_LIMITS.md` to instruct clients to arm background `GeminiWorker watch <job_id>` **immediately on the step right after `submit`/`followup`, before starting local investigation** — ensuring background wakeups self-heal even if an upstream LLM stops or truncates mid-turn.

### Fixed
- **Consistent `cancel_requested` visibility & blocked-cancel semantics for running jobs**:
  - `status`, `result_by_id`, `cancel_job`, and `watch` now consistently expose `cancel_requested: true` (and `cancel_requested_ids` on `worker_blocked` events) whenever a running/in-flight job has a pending `.cancel` request.
  - Tailored `next_step` explains honestly that running cancellation is best-effort and cannot press Stop while `Gemini.app` is UI-blocked (so the job may keep running or finish as `done` once Gemini becomes reachable).
  - Fixed `QueueStore.finish` to remove `<job_id>.cancel` from the store's own data directory instead of the hardcoded default `WorkerPaths.data`.

## [3.2.1] - 2026-12-15

### Fixed
- **Surface UI blockers for `running` jobs (eliminates silent "zombie" stalls)**: `status`, `result_by_id`, and `watch` previously checked `blockerInfo` only for `queued` jobs, hiding `draft_present` / `dialog_or_minimized` / `open_sidebar` / `menu_or_dialog_open` blockers when all active jobs were already `running` and preventing the daemon from switching conversations to collect finished replies. `running` jobs now immediately report `worker_state`, `blocked_reason`, `client_action: "ask_user_before_clear_blocker"`, and `next_step` (while still ignoring `paused`, which only pauses new `queued` dispatch), and `watch` / `result_by_id` short-circuit cleanly on persistent UI blockers.

### Added
- **Universal anti-drop wakeup hints (`watch_command`, `next_step`, `watch_remaining_command`, MCP `instructions`)**:
  - Every in-flight `submit`, `followup`, `status`, and non-terminal `result_by_id` response now includes a ready-to-run `watch_command` and an inline `next_step` reminder so long-running agent sessions do not drop task chains after context compaction.
  - Multi-job `watch` completion events now emit `remaining_active_ids` and `watch_remaining_command` when parallel jobs remain running.
  - Added standard MCP `initialize.result.instructions` and updated `submit`/`followup` descriptions to guide all MCP clients uniformly toward zero-token background `watch` (with lightweight subagent or short-task `result_by_id` fallback).

## [3.2.0] - 2026-12-14

### Added
- **SEP-1865 MCP App Live Panel (`ui://gemini-worker/panel.html`)**: Built zero-dependency interactive side-panel dashboard exposed via `resources/list` and `resources/read` (`text/html;profile=mcp-app`), linked from `health_check` (with Antigravity `aux_pane` + `global` entrypoints), `usage_limits`, and `list_jobs` alongside `structuredContent` payloads. Displays live queue counters, rolling 5h/weekly usage bars, recent job history, and 2-step explicit confirmation controls for `cancel_job` and `clear_blocker`.
- **Quota-Saving `flash_lite` / `haiku` Relay Plugin & Native Hook (`extensions/antigravity/`, `App/RelayPlugin.swift`)**:
  - Added standalone Antigravity native plugin (`extensions/antigravity/`, validated cleanly with `agy plugin validate --strict`, bundled inside `Gemini Worker.app/Contents/Resources/extensions/antigravity`).
  - Added native compiled `GeminiWorker relay-hook` (O(1) `PreInvocation` for Antigravity and `UserPromptSubmit` for Claude Code) and `GeminiWorker relay-state` session store (`0600`) to isolate MCP polling in ~2K `flash_lite`/`haiku` subagents and reuse idle `subagent_id` + `last_job_id` across turns.
  - Added `GeminiWorker install-plugin [--target antigravity|claude|all] [--uninstall]` and `GeminiWorker connect <agy|codex|claude|cursor|opencode|dsh> [--write|--remove]` (with `0600` backups and clean rollback).
- **Opt-In Tailscale-Hardened Remote HTTP MCP (`GeminiWorker mcp-http`)**: Added zero-dependency pure Swift Streamable HTTP MCP gateway (off by default, loopback-only unless opted in) with 8-layer defense-in-depth (192-bit hidden path prefix, HMAC-SHA256 expiring `gwt1.` tokens with CIDR & `readonly` scope + JTI revocation, Fail2Ban, Origin/Host isolation, session-token binding, idle auto-shutdown watchdog, `0600` audit log, and `tailscale serve`/`funnel` helpers).
- **Machine-Readable `client_action` & Contracts Documentation**: Added `client_action` guidance to job summaries and published [docs/CONTRACTS_AND_LIMITS.md](docs/CONTRACTS_AND_LIMITS.md) documenting the complete state machine, failure dispositions, locks, concurrency invariants, hard limits, and remote security model.
- **Visible App Version in Menu Bar & Settings UI**: Display `v<version>` directly in the menu bar dropdown header/tooltip, the Settings window title bar, and a header version pill badge (with build tooltip) for instant at-a-glance verification.
- **AI One-Click Setup Prompt**: Added copy-paste AI agent auto-setup prompt blocks to both `README.md` and `README.en.md`.

## [3.1.1] - 2026-12-14

### Fixed
- **Tolerate Gemini.app top notice/permission banners**: `Screen` composer resolution now locates the unique composer `AXScrollArea` / `AXGroup` container even when Gemini.app renders a top banner (such as "Enable in System Settings") above the start page, eliminating false `composer_not_ready` blocks.
- **Accurate `doctor` local-cert detection**: `WorkerDoctor.detectCodesignMode` now uses `codesign -dvv` so locally self-signed apps report `"local-cert"` instead of generic `"signed"`.

## [3.1.0] - 2026-12-14

### Security & Reliability
- **Opt-in marked local scripts**: `# gemini-worker:run` local script runner now defaults to **disabled** (`autoRunMarkedScripts = false`) to mitigate indirect prompt injection; decoupled from `autoAllowAllCommands` via a dedicated `autoApproveMarkedScripts` flag.
- **Process-group isolation for local scripts**: `LocalScriptRunner` spawns `/bin/zsh` in its own process group (`POSIX_SPAWN_SETPGROUP`), bounds captured output memory, enforces `0600` permissions on `last-run.log`, and terminates the entire child process group (`SIGTERM` → `SIGKILL`) on timeout.
- **Safe clipboard restoration everywhere**: `App/GeminiAX.swift` now reuses `PasteboardSnapshot` (preserving rich clipboard items and checking `changeCount`) instead of overwriting plain-text clipboard contents.
- **Removed force-casts (`as!`)**: Replaced unsafe `AXParent`/`AXMenuBar` and `Settings.save` force-casts with runtime type checks.
- **Strict MCP JSON type validation**: Fixed Swift/Foundation `NSNumber` bridging so numeric `1` cannot satisfy `confirm_clear: boolean` and boolean `true` cannot satisfy integer fields such as `wait_seconds`.

### Added
- **Bilingual i18n (`en` / `zh-Hans`)**: Localized menu bar, Settings UI, approval panels, status hints, usage summaries, and Task `projectPrompt` injection (auto-detecting prompt language or obeying explicit `"language": "auto" | "en" | "zh"` in `settings.json`).
- **Dynamic & custom model support**: Added `custom_models` setting and flexible model-label matching so new or renamed Gemini models work without recompiling.
- **MCP protocol upgrades**:
  - Added MCP Tool Annotations (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`) across all tools.
  - Added read-only `list_jobs` MCP tool (10 tools total) to inspect recent jobs and queue statistics.
  - Added `notifications/cancelled` handling to abort waiting `result_by_id`/`usage_limits`/`recover_answer` requests immediately, plus a concurrency gate and latest-version (`2025-11-25`) protocol fallback.
- **Diagnostics (`gemini-worker doctor [--ax]`) & unified logging**: Added structured diagnostic command (with optional redacted AX tree) and unified `os.Logger` + rotating `~/Library/Logs/Gemini Worker/worker.log`.
- **Unified SQLite `QueueStore` & Darwin `notify_post` IPC**: Consolidated duplicate SQLite wrappers into a single typed store and added event-driven queue wakeups plus configurable `queue_expire_seconds`.
- **SwiftPM & Open-Source Infrastructure**: Added `Package.swift`, `tests/GeminiWorkerTests` (XCTest), single `VERSION` source, GitHub Actions CI & Release workflows (with Build Provenance Attestation), `SECURITY.md`, `CONTRIBUTING.md`, Issue/PR templates, and Homebrew Cask template.
- **Expanded `sync-skills`**: Added `--target DIR` and auto-detection for Cursor, Windsurf, and OpenCode alongside AGY, Codex, Claude Code, and DSH.

### Changed
- `scripts/install-app.sh` now uses native macOS `/usr/bin/sqlite3` instead of `/usr/bin/python3`.
- Folded optional Jev review and ADB rule summary into an expandable *Advanced* section in Settings → Approvals.
- Removed unreferenced legacy dead code (`approveOnce`, `inspectRecentAX`) and normalized Swift formatting in `App/GeminiMenu.swift`.

## [3.0.4] - 2026-12-14
- Protected legitimately serialized queued jobs (overlapping directory, same conversation, or full capacity) from false `queue_expired` expiry, requeued jobs on recoverable pre-send UI blockers, and added brief AX settling + worker-draft self-recovery before dispatch.

## [3.0.3] - 2026-12-14
- Added SQLite WAL mode, configurable retention pruning (`retention_days` / `retention_max_jobs`), Settings DB controls, and `history` / `prune` CLI subcommands.

## [3.0.2] - 2026-12-14
- Added AX scan debouncing, progressive conversation row walking, adaptive polling, and optional idle high-memory `Gemini.app` auto-restart.

## [3.0.1] - 2026-12-14
- Auto-cleared bounced-back Worker drafts to prevent self-deadlock and dropped legacy Gemini AX certificate/directory references.

## [3.0.0] - 2026-12-14
- Merged into a single native macOS `.app` with built-in Swift CLI and stdio MCP server (zero Python runtime dependencies).
