# Gemini Worker MCP

> **macOS Only · Single Native App (Zero Python Dependencies)** · Wrap the official **Gemini macOS Desktop App** as a built-in **stdio MCP Server**, CLI, and native menu-bar concurrent queue runner inside one `.app`.  
> [中文说明](README.md)

[![Platform: macOS](https://img.shields.io/badge/platform-macOS%20only-000000?logo=apple)](https://github.com/ginhoor/gemini-worker-mcp)
[![Protocol: MCP stdio](https://img.shields.io/badge/protocol-MCP%20stdio-2563eb)](https://modelcontextprotocol.io)
[![License: MIT](https://img.shields.io/badge/license-MIT-16a34a)](LICENSE)
[![Latest Release](https://img.shields.io/github/v/release/ginhoor/gemini-worker-mcp?display_name=tag&sort=semver)](https://github.com/ginhoor/gemini-worker-mcp/releases/latest)
[![Maintenance: active](https://img.shields.io/badge/maintenance-active-2ea44f)](https://github.com/ginhoor/gemini-worker-mcp/issues)

## Project Status & Capabilities

**Maintenance status: actively maintained.** The current stable release is [v4.0.0](https://github.com/ginhoor/gemini-worker-mcp/releases/tag/v4.0.0). Stable releases are verified, packaged as Universal 2 binaries locally on macOS, and published through [GitHub Releases](https://github.com/ginhoor/gemini-worker-mcp/releases). Bug reports and feature requests are welcome through [Issues](https://github.com/ginhoor/gemini-worker-mcp/issues), and contributions can follow [CONTRIBUTING.md](CONTRIBUTING.md).

| Capability | What it provides |
| --- | --- |
| Official Gemini desktop bridge | Drives the official Gemini macOS desktop app through Accessibility APIs. The default stdio MCP stays local and opens no network listener. |
| Chat, Task, and follow-up work | Dispatches Chat or Task jobs from Codex, Antigravity, Claude Code, Cursor, Windsurf, Zed, OpenCode, DSH, and other clients, then collects Markdown results and follow-ups. |
| Image & Video generation (Flow-first + Omni fallback) | Uses `generate_image` and `generate_video` (`10s`/`15s`, `16:9`/`9:16`, MP4/GIF, up to 5 reference images). Pairs automatically with our companion open-source plugin [**`google-flow-mcp`**](https://github.com/ginhoor/google-flow-mcp) to route media jobs to Google Flow credits first and seamlessly fall back to Gemini App quota on any failure, with local MP4/PNG capture and zero-FFmpeg 2×2 previews. |
| Concurrent queue & tiered self-healing | Provides multi-conversation scheduling, project-overlap protection, a SQLite WAL queue, independent liveness/progress watchdogs with L1–L4 self-healing & circuit breaker, and zero-token `watch` events. |
| CLI, menu-bar app, and optional remote mode | Includes the native menu-bar settings UI, CLI, 12 MCP tools, and an optional Tailscale-hardened HTTP MCP gateway. |

![Gemini Worker MCP Architecture Overview](docs/images/architecture.png)

> [!TIP]
> **AI One-Click Auto-Setup** — Paste the prompt below into **Antigravity, Claude Code, Codex, or Cursor** to automatically verify the app, connect MCP, sync skills, and optionally install the quota-saving relay plugin:
>
> ```text
> Please set up Gemini Worker MCP on this Mac (local-only stdio by default, zero open ports):
> 1. Check `/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker` and run `doctor` and `health` (if missing and currently in the repo checkout, run `bash scripts/build.sh --ad-hoc && bash scripts/install-app.sh --ad-hoc`).
> 2. Run `"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-cli` and `sync-skills`, then safely write the MCP entry with `connect <client> --write` (creates a 0600 backup; reversible via `--remove`).
> 3. If running in Antigravity, Claude Code, Codex, or DSH, install the quota-saving relay plugin: `"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-plugin --target <antigravity|claude|codex|dsh|all>`.
> 4. If `health` reports missing Accessibility trust or a blocked Gemini window, list the exact manual steps I need to complete.
> ```

## Why This Project?

If you subscribe to **Antigravity** / **Gemini** and spend most of your coding time inside **Codex**, **Claude Code**, **Antigravity (AGY)**, **Cursor**, or **DSH**, your **Gemini macOS Desktop App quota** (5-hour & weekly windows) often sits unused.

**Gemini Worker MCP** connects any stdio MCP client to the official Gemini macOS desktop app so your primary coding agent can delegate research, architecture reviews, and parallel coding tasks to Gemini—and automatically collect lossless Markdown results back.

### Why Official macOS Desktop App + Accessibility?

1. **Native Local File Access**: The official Gemini macOS app's **Task** mode natively supports authorized local folders and file operations, bridging your local workspace directly to Gemini without brittle browser bridges.
2. **Human-Like UI Automation**: Uses native macOS **Accessibility APIs** to operate the official desktop app—**no reverse-engineered private APIs, no cookie/token scraping, and no binary patching**.
3. **Local-Only & Zero Default Network Listeners**: Local SQLite queue + stdio MCP by default; optional Tailscale-hardened remote HTTP MCP (`mcp-http`) is strictly opt-in via explicit CLI startup.

## Key Features

- **Single Native macOS App (Zero Python / Zero External Runtime)**: The menu-bar queue scheduler, Accessibility runner, CLI, and standard 13-tool **stdio MCP Server** (`health_check`, `submit`, `generate_image`, `generate_video`, `followup`, `status`, `result_by_id`, `recover_answer`, `cancel_job`, `answer_question`, `clear_blocker`, `usage_limits`, `list_jobs`, plus app-only `worker_ui_action`, complete with MCP Tool Annotations, `notifications/cancelled`, `client_action` guidance, and a built-in **SEP-1865 MCP App live side panel** at `ui://gemini-worker/panel.html`) all live inside `/Applications/Gemini Worker.app`.
- **Quota-Saving Subagent Relay Extensions & Native Hooks**: Ships native relay integrations for **Antigravity** ([extensions/antigravity/](extensions/antigravity/README.md)), **Claude Code**, **Codex** ([extensions/codex/](extensions/codex/README.md): custom `agents/gemini-worker-relay.toml` + non-destructive `hooks.json` merge), and **DSH** ([extensions/dsh/](extensions/dsh/README.md): native Cordis `systemPrompt.context` + `/gemini-worker-relay` commands + skills) via `gemini-worker install-plugin --target <antigravity|claude|codex|dsh|all>`, isolating MCP polling and zero-token `watch` inside lightweight subagents while reusing `subagent_id` + `last_job_id` across turns.
- **Optional Pure-Go Intranet HTTP API Gateway (`v4.1.0`, Off by Default)**: Ships as a separate standalone Universal 2 (`CGO_ENABLED=0`) companion archive (`gemini-worker-gateway-vX.Y.Z-macos.zip`) providing OpenAI-compatible `/v1/chat/completions` (with SSE keepalives & disconnect cancellation), async `/v1/jobs`, `/v1/images/generations`, `/v1/videos/generations`, and native HTTP Range `206` media streaming over dual-pool WAL SQLite. Hard-enforces loopback-only binding (`127.0.0.1`/`::1`) and personal private Tailscale Tailnet (`tailscale serve`) only — hard-rejects `0.0.0.0`, `tailscale funnel`, public exposure, `mode=task`, host paths, and `# gemini-worker:run`. See [docs/API_GATEWAY_P2.md](docs/API_GATEWAY_P2.md).
- **Optional Tailscale-Hardened Remote HTTP MCP (Off by Default)**: Run `gemini-worker mcp-http` to access your Mac's Gemini Worker securely from Linux/Windows machines over `tailscale serve` (recommended private tailnet) or `funnel`, guarded by 192-bit hidden path prefix, HMAC-SHA256 short-lived tokens (`gwt1.`, CIDR + `readonly` scope + JTI revocation), Fail2Ban, Origin isolation, session-token binding, and idle auto-shutdown. See [docs/CONTRACTS_AND_LIMITS.md](docs/CONTRACTS_AND_LIMITS.md).
- **Bilingual i18n (`en` / `zh-Hans`) & Dynamic Custom Models**: Native UI, status hints, usage summaries, and Task `projectPrompt` context adapt automatically to English or Chinese (or follow explicit `"language": "auto" | "en" | "zh"`). Configure future or renamed Gemini models via `custom_models` in Settings or `settings.json` without rebuilding.
- **Built-In Diagnostics & Safe Defaults**: Run `gemini-worker doctor [--ax]` for redacted environment & AX troubleshooting reports; high-risk `# gemini-worker:run` local script execution is **off by default** (explicit opt-in, process-group isolated, decoupled from command-card Allow All). See [SECURITY.md](SECURITY.md) for the full threat model.
- **True Multi-Conversation Concurrency (Default 5, Adjustable 1–15)**: Configure `max_running` from `1` to `15` (default `5`, aligned with Gemini's official 15-task hard ceiling and automatically accounting for manually started active sidebar tasks; excess batch jobs stay queued and limit refusals are auto-requeued instead of being marked `done`) via direct numeric input or up/down stepper in the native Settings window. Run multiple Gemini conversations in parallel by passing disjoint existing subdirectories in `project` (e.g., `src/vm`, `src/gfx`, `src/platform`); identical or parent/child paths serialize automatically with explicit `wait_reason: "project_overlap"`.
- **Activity-Based Stall Timeout (No Total Wall-Clock Cap)**: Tracks live response fingerprints (ignoring local ticking timers) so active long engineering tasks (60–90+ min) run to completion uninterrupted, while genuinely stalled turns auto-stop after `timeout` seconds of zero progress (default 600s = 10 min) and clean up any bounced-back draft.
- **Lossless Markdown Collection**: Prefers the official **Copy response** button (with full clipboard snapshot & restore) so long outputs, code blocks, and tables come back intact.
- **Persistent Usage Limits Tracking**: Keeps Gemini's independent Settings → Usage limits window open and refreshes in place via the toolbar Reload button (1 min while active, 30 min while idle), without flickering open/close or blocking task scheduling.
- **Zero-Token Event Watcher (`gemini-worker watch`)**: Watch one or multiple jobs with zero LLM token burn; exits immediately with compact JSON when any job finishes, fails, or hits a UI blocker.
- **Idle Memory Guard & Low-Overhead AX**: Coalesced Accessibility scanning, progressive row walks, adaptive multi-track polling, and optional automatic graceful restart of bloated `Gemini.app` instances (default 3 GB threshold, idle & background only) with automatic reconnect.
- **SQLite WAL Queue & Configurable Retention**: Uses SQLite WAL mode for smooth multi-process MCP concurrency, and auto-prunes terminal history (`done` / `error` / `canceled`) every 6 hours while idle (default **30 days / 1000 jobs**, configurable or manually triggerable under *Settings → Background*, plus `history` / `prune` CLI commands; active and `unconfirmed` jobs are never auto-deleted).
- **Native macOS Menu-Bar App & SwiftUI Settings**: Configure models, adjustable concurrency limit (`1–15`), fixed home directory, folder aliases, and optional approval rules (with portions of the macOS Accessibility & approval implementation adapted from MIT-licensed [`vorojar/gemini-ax`](https://github.com/vorojar/gemini-ax)).

## Generate and retrieve images

Call `generate_image` with `{"prompt":"A paper lighthouse in morning mist","aspect_ratio":"1:1","request_id":"beacon-01"}`. Use a unique request ID and arm the returned `watch_command` immediately. The requested ratio is a prompt hint. Gemini determines the actual size.

After completion, call `result_by_id` with `{"job_id":"<returned job_id>","image_mode":"preview"}`. Chat, Task and follow-up replies also collect generated images automatically. For older jobs or incomplete captures use `recover_answer` on the original turn without resending the prompt.

| Mode | Result and recovery behavior |
| --- | --- |
| `file` (default) | JSON text includes `images` with worker-local PNG paths, dimensions, sizes and SHA-256. CLI result and recovery use this form. |
| `preview` | Adds MCP image blocks with a maximum long edge of 768 pixels. |
| `inline` | Adds full-resolution PNG blocks for clients without filesystem access. Above 24 MiB combined, use preview or file mode. |
| `none` | Omits image metadata and blocks. Collection and retention are unchanged. |

Check `images` and `image_error` even on completed jobs. The first block remains JSON text with `answer`, which can be empty for an image-only reply. Collection uses the system clipboard and the Chinese or English **Copy image** menu. It depends on the desktop UI and model availability.

Cache files under `images/<job_id>/` expire with job history. Local stdio callers can set `output_dir` on `generate_image` to an existing absolute or home-relative directory for a separate, non-overwriting PNG copy. Check `export_path` for the persistent copy. The directory stays local and applies only to the initial generation. The only supported `format` is `png`.

## Screenshots & Preview

### Multi-Track Parallel CLI, Zero-Token `watch` & Menu-Bar Dropdown

![CLI Parallel Queue, Zero-Token Watch and Menu Bar Preview](docs/images/cli-menubar-preview.png)

### Native macOS SwiftUI Settings

<table>
  <tr>
    <td align="center" width="33%">
      <a href="docs/images/settings-models.png"><img src="docs/images/settings-models.png" alt="Models and Task Settings" /></a><br />
      <sub><b>Models &amp; Task</b> · Chat/Task defaults &amp; fixed home</sub>
    </td>
    <td align="center" width="33%">
      <a href="docs/images/settings-schedule.png"><img src="docs/images/settings-schedule.png" alt="Concurrency and Background Settings" /></a><br />
      <sub><b>Scheduling</b> · 1–15 adjustable concurrency &amp; quota polling</sub>
    </td>
    <td align="center" width="33%">
      <a href="docs/images/settings-approvals.png"><img src="docs/images/settings-approvals.png" alt="Approval Rules Settings" /></a><br />
      <sub><b>Approvals</b> · Optional auto-allow &amp; <code># gemini-worker:run</code> rules</sub>
    </td>
  </tr>
</table>

## Concurrency Limits & Official Gemini Constraints

`Gemini Worker` lets you configure `max_running` from **`1` to `15`** (default **`5`**, matching the official Gemini macOS app's 15-task concurrency cap; legacy configs above `15` are automatically clamped to `15` on load). When tuning concurrency, keep these **official Gemini macOS app & Google service limits** in mind:

1. **Tasks hard concurrency cap — 15 concurrent Tasks (official Google Support docs)**
   - Google Support (*Create & manage schedules for tasks in Gemini*) explicitly states that up to **15 Tasks** can run concurrently; once 15 are running, newly submitted or scheduled tasks wait/block until in-flight tasks finish.
   - Scheduled task limits: up to **50 active schedules** on Google AI Pro / Ultra, and up to **10** on Free / Plus.
2. **Standard Chat concurrency — no published fixed numeric cap**
   - Turns within a single conversation are serialized, while multiple distinct conversations can generate concurrently in the background (no extra windows required).
   - Google does not publish a fixed numeric cap for concurrent macOS Chats, but burst server-side rate limits (`Too many requests` / server errors) apply in practice.
3. **Compute-based quota is usually the first real bottleneck**
   - Gemini uses compute-based usage limits (affected by model tier, context size, and multi-step tool / Computer Use complexity) enforced via a **rolling 5-hour window + weekly cap**.
   - One Google account shares a single quota pool across macOS, web, and mobile—running heavy tasks in parallel multiplies 5-hour burn rate (monitor live via the menu bar or `usage_limits`).
4. **Implicit constraints for Computer Use / local actions**
   - No separate Computer Use concurrency number is published. Although it runs in an isolated background window without hijacking your primary mouse/keyboard, parallel local tasks are still constrained by local RAM/CPU, macOS permission dialogs, and shared file/app state conflicts.

## Window Placement Requirements (Important)

Gemini Worker interacts with the official Gemini macOS app via native macOS Accessibility APIs, so the Gemini window must meet these requirements:

- **Background & unfocused is totally fine**:
  - You do **not** need to keep Gemini frontmost or focused. You can work normally in your IDE, terminal, or browser while Gemini sits behind other windows, off to the side, or on a secondary display.
- **The main window must stay unfolded on your desktop** so every UI element remains readable and clickable:
  1. **Do NOT minimize to the Dock**: Minimizing prevents Accessibility from reading or clicking controls (`dialog_or_minimized`).
  2. **Do NOT use the mini / compact floating window**: Keep the full main window expanded (`open_full_window`).
  3. **Do NOT hide (`⌘H`) or collapse the left sidebar**: Keep the conversation sidebar expanded and size the window normally so the composer, model/mode selector, sidebar conversations, and Send/Copy buttons all remain reachable (`open_sidebar`).
  4. **Keep exactly one main window open in an active Space**: Avoid leaving Gemini isolated in an inactive fullscreen Space or opening multiple main chat windows (`need_one_gemini_window`). The separate *Settings → Usage limits* window may remain open (automatically ignored by Worker).

## Download & Quick Start (macOS 14+, Zero Python)

### Option A: Download Prebuilt `Gemini Worker.app` from GitHub Releases (Recommended)

1. Download **`Gemini-Worker-vX.Y.Z-macos.zip`** from [Releases](https://github.com/ginhoor/gemini-worker-mcp/releases) (Universal 2 binary for Apple Silicon & Intel, **ad-hoc signed** without Apple Developer ID notarization; if you want the optional `v4.1.0+` pure-Go HTTP API Gateway, also download **`gemini-worker-gateway-vX.Y.Z-macos.zip`** and verify against **`SHA256SUMS.txt`**).
2. Double-click to unzip and drag **`Gemini Worker.app`** into `/Applications`.
3. Clear macOS download quarantine once before opening:
   ```sh
   xattr -dr com.apple.quarantine "/Applications/Gemini Worker.app"
   ```
4. Launch `/Applications/Gemini Worker.app` (first launch auto-initializes `~/Library/Application Support/Gemini Worker/settings.json`).
5. Grant Accessibility permission to **Gemini Worker** in *System Settings → Privacy & Security → Accessibility*, and in the official Gemini app (full unfolded window, Task mode) connect your home folder (`~`) once, then remove the attachment chip from the empty draft.
6. Verify:
   ```sh
   "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" health
   ```

> **Upgrading with ad-hoc signing**: macOS requires re-enabling `Gemini Worker` in *System Settings → Privacy & Security → Accessibility* after replacing an ad-hoc signed app. To keep Accessibility trust across upgrades, build locally with a free self-signed Keychain certificate named `Gemini Worker Local Signing`.

### Option B: Build from Source (Xcode Command Line Tools Only)

```sh
git clone https://github.com/ginhoor/gemini-worker-mcp.git
cd gemini-worker-mcp

# Ad-hoc build & install (omit --ad-hoc if you created 'Gemini Worker Local Signing' in Keychain Access)
bash scripts/build.sh --ad-hoc
bash scripts/install-app.sh --ad-hoc
```

## Connect Your MCP Client & Daily Usage

Open **Menu Bar → Settings… → MCP 接入 (MCP Integrations)** to copy any client setup command with one click, sync the bundled `SKILL.md` to local agent directories, and optionally install the `~/.local/bin/gemini-worker` CLI symlink.

The canonical MCP server name is **`gemini_worker`**, served directly by the app binary:

- **Codex**:
  ```sh
  codex mcp add gemini_worker -- "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" mcp
  ```
- **Antigravity (AGY)**:
  ```sh
  agy mcp add gemini_worker "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" mcp
  ```
- **Claude Code**:
  ```sh
  claude mcp add --transport stdio gemini_worker -- "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" mcp
  ```
- **Generic stdio MCP JSON (Cursor / Windsurf / etc.)**:
  ```json
  {
    "mcpServers": {
      "gemini_worker": {
        "command": "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker",
        "args": ["mcp"]
      }
    }
  }
  ```

### Built-in CLI Examples

```sh
WORKER="/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker"

"$WORKER" health
"$WORKER" doctor [--ax]
"$WORKER" submit --mode chat --model carbon --thinking high --prompt "Compare two caching architectures"
"$WORKER" submit --mode task --model carbon --project "$PWD" --prompt "Read-only architecture review"
"$WORKER" image --aspect-ratio 1:1 --provider auto --prompt "Paper-craft lighthouse in warm morning mist"
"$WORKER" video --duration 10 --aspect-ratio 9:16 --provider auto --prompt "Gentle sunlight shimmering across calm ocean waves"
"$WORKER" watch <JOB_ID_1> [JOB_ID_2 ...]
"$WORKER" result <JOB_ID> --wait 30
"$WORKER" usage [--refresh]
"$WORKER" history [--limit 20] [--state done] [--stats]
"$WORKER" prune [--days 30] [--keep 1000] [--dry-run] [--vacuum]
"$WORKER" sync-skills [--target DIR]
"$WORKER" install-cli
"$WORKER" connect <agy|codex|claude|cursor|opencode|dsh> [--write|--remove]
"$WORKER" install-plugin [--target antigravity|claude|codex|dsh|all] [--uninstall]
"$WORKER" relay-hook [--harness antigravity|claude|codex|dsh]
"$WORKER" mcp-http <init|token|revoke|serve|serve-ts|funnel>
"$WORKER" api-key <create|list|revoke>
"$WORKER" api-gateway --host 127.0.0.1 --port 18489
```

### Optional: Pure-Go Intranet HTTP API Gateway (`v4.1.0`, Opt-In / Personal Use Only)

Download the companion archive **`gemini-worker-gateway-vX.Y.Z-macos.zip`** (contains Universal 2 `gemini-worker-gateway`, `deploy/gateway-ctl.sh`, and LaunchAgent template) from the same GitHub Release:

```sh
unzip gemini-worker-gateway-v4.1.0-macos.zip && cd gemini-worker-gateway-v4.1.0-macos
xattr -dr com.apple.quarantine ./gemini-worker-gateway
./gemini-worker-gateway version && ./gemini-worker-gateway check
./gemini-worker-gateway key create --key-id dev-mac --scopes "chat,images,videos,jobs:read,usage:read"
bash deploy/gateway-ctl.sh start --host 127.0.0.1 --port 18489
# Optional personal private Tailscale Tailnet only (https://<your-mac>.ts.net; Funnel is hard-refused):
# bash deploy/gateway-ctl.sh stop && bash deploy/gateway-ctl.sh start --trust-proxy && bash deploy/gateway-ctl.sh tailscale-serve on
```

> **Security & Self-Use Boundary**: Disabled by default (`Gemini Worker.app` opens zero network ports), strictly loopback-only (`127.0.0.1`/`::1`) or personal private Tailscale Tailnet (`tailscale serve`), hard-refusing `0.0.0.0`, Tailscale Funnel, public internet exposure, `mode=task`, host paths, and `# gemini-worker:run`. Intended strictly for **personal self-use** on your own devices—never share accounts, resell access, or exceed Google Terms of Service and personal account quota limits. See [docs/API_GATEWAY_P2.md](docs/API_GATEWAY_P2.md).

Runtime data (`settings.json`, `queue.sqlite`, `rules.json`, `ready.json`, `usage.json`) is stored in `~/Library/Application Support/Gemini Worker/` (auto-migrated from legacy `Gemini Desktop Worker` on upgrade).

See [README.md](README.md), [docs/CONTRACTS_AND_LIMITS.md](docs/CONTRACTS_AND_LIMITS.md), [docs/API_GATEWAY_P2.md](docs/API_GATEWAY_P2.md), [docs/API_GATEWAY_P1.md](docs/API_GATEWAY_P1.md), [extensions/antigravity/README.md](extensions/antigravity/README.md), [extensions/codex/README.md](extensions/codex/README.md), [extensions/dsh/README.md](extensions/dsh/README.md), [CHANGELOG.md](CHANGELOG.md), [SECURITY.md](SECURITY.md), [CONTRIBUTING.md](CONTRIBUTING.md), and [skills/gemini-worker/SKILL.md](skills/gemini-worker/SKILL.md) for full CLI usage, multi-track parallel workflows, SwiftPM/Go development (`swift test -Xswiftc -warnings-as-errors` & `cd gateway && go test -race ./...`), Homebrew Cask template (`packaging/homebrew/gemini-worker.rb`), and zero-token `watch` integration.

## Security Guardrails (v4.0.0 · Out-of-Model Safety vs Generic GUI Agents)

- **Zero Screen Recording & Background Focus Isolation**: Pure semantic macOS Accessibility IPC + `BackgroundFocusGuard` (up to 15 concurrent sessions without stealing your foreground cursor or requiring Screen Recording permission).
- **Deterministic Secret Redaction & Attachment Path Guard**: `SecretRedactor` scrubs high-confidence secrets from unified/file logs and blocks outbound prompts containing PEM private keys or Worker gateway keys; `SafeAttachmentReader` blocks protected secret paths (`.env`, `~/.ssh`, `rules.json`) strictly for local `--attach` file uploads.
- **User-Owned Pass-Through Gemini Approval Policy**: Worker performs zero secondary content validation on Gemini inline cards so automated chains are never unexpectedly interrupted. When Auto-Allow is enabled, all matched inline cards and local MCP connect sheets pass straight through; when disabled, Worker neither auto-clicks nor pops up a secondary review window—all approvals happen directly in Gemini.app. Structural UI safety always excludes macOS system sheets and interactive question cards.
- **Observation Anchoring & `--dry-run` Preflight**: `clear_blocker` (`expected_draft_sha256`), `answer_question` (`expected_question_sha256`), and inline card `recheck` verify live UI consistency right before acting; `dry_run: true` / `--dry-run` simulates validation, routing, and queue overlap with zero writes or UI touches.
- **Double-Esc Global Kill Switch & Optional Hardware Physical Confirm Gate**: Double-tapping physical `Esc` (80–350ms) pauses dispatch and aborts active AX waits immediately; optional `physical_confirm_gate` requires a genuine hardware mouse click (rejecting `AXPress` & synthetic `CGEventPost`, fail-closed in 30s) before clearing non-empty user drafts.

## Companion Open-Source MCP Plugin

If your Google AI Pro / Ultra plan includes monthly **Google Flow credits**, pair Gemini Worker with our companion open-source project:

- **[`ginhoor/google-flow-mcp`](https://github.com/ginhoor/google-flow-mcp)** — Zero-dependency local MCP server & isolated Chrome `--app` background worker for Google Flow (`flow.google.com`), supporting Omni 1.2 Flash / Veo 3.1 Lite video, Nano Banana 3 image, start/end frame animation, and 720p/1080p/4K/8K export without touching your daily Chrome profile.
- **Automatic Federation (`v3.9.0+`)**: Once `google-flow-mcp` is installed locally, `Gemini Worker` auto-discovers it and routes `generate_image` / `generate_video` (default `provider="auto"`) to Google Flow first in an isolated parallel queue—preserving Gemini App's 5h/weekly quota and 15-task cap—and automatically falls back once to Gemini App on any Flow error, blocker, or credit limit. Configurable via **Menu Bar → Settings…** or per-call `provider: "auto" | "flow" | "gemini"`.

## Acknowledgements & License

- **Special thanks & tribute to [`vorojar/gemini-ax`](https://github.com/vorojar/gemini-ax)**: Portions of this project's macOS Accessibility automation, command approval engine, and marked local script support (`# gemini-worker:run`, backward-compatible with `# gemini-ax:run`) were copied and adapted from `vorojar/gemini-ax` (MIT License). The original MIT license is preserved in [App/LICENSE](App/LICENSE).
- MIT License — see [LICENSE](LICENSE) and [App/LICENSE](App/LICENSE).
