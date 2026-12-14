# Changelog

All notable changes to **Gemini Worker MCP** are documented in this file.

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
