# Gemini Worker MCP

> **macOS Only** · Wrap the official **Gemini macOS Desktop App** as a standard **stdio MCP Server** + native menu-bar concurrent queue runner.  
> [中文说明](README.md)

[![Platform: macOS](https://img.shields.io/badge/platform-macOS%20only-000000?logo=apple)](https://github.com/ginhoor/gemini-worker-mcp)
[![Protocol: MCP stdio](https://img.shields.io/badge/protocol-MCP%20stdio-2563eb)](https://modelcontextprotocol.io)
[![License: MIT](https://img.shields.io/badge/license-MIT-16a34a)](LICENSE)

![Gemini Worker MCP Architecture Overview](docs/images/architecture.png)

## Why This Project?

If you subscribe to **Antigravity** / **Gemini** and spend most of your coding time inside **Codex**, **Claude Code**, **Antigravity (AGY)**, **Cursor**, or **DSH**, your **Gemini macOS Desktop App quota** (5-hour & weekly windows) often sits unused.

**Gemini Worker MCP** connects any stdio MCP client to the official Gemini macOS desktop app so your primary coding agent can delegate research, architecture reviews, and parallel coding tasks to Gemini—and automatically collect lossless Markdown results back.

### Why Official macOS Desktop App + Accessibility?

1. **Native Local File Access**: The official Gemini macOS app's **Task** mode natively supports authorized local folders and file operations, bridging your local workspace directly to Gemini without brittle browser bridges.
2. **Human-Like UI Automation**: Uses native macOS **Accessibility APIs** to operate the official desktop app—**no reverse-engineered private APIs, no cookie/token scraping, and no binary patching**.
3. **Local-Only & Zero Network Listeners**: Local SQLite queue + stdio MCP only.

## Key Features

- **9 Standard stdio MCP Tools**: `health_check`, `submit`, `followup`, `status`, `result_by_id`, `recover_answer`, `cancel_job`, `clear_blocker`, `usage_limits`.
- **True Multi-Conversation Concurrency (Default 5, Adjustable 1–50)**: Configure `max_running` from `1` to `50` (default `5`) via direct numeric input or up/down stepper in the native Settings window. Run multiple Gemini conversations in parallel by passing disjoint existing subdirectories in `project` (e.g., `src/vm`, `src/gfx`, `src/platform`); identical or parent/child paths serialize automatically with explicit `wait_reason: "project_overlap"`.
- **Activity-Based Stall Timeout (No Total Wall-Clock Cap)**: Tracks live response fingerprints (ignoring local ticking timers) so active long engineering tasks (60–90+ min) run to completion uninterrupted, while genuinely stalled turns auto-stop after `timeout` seconds of zero progress (default 600s = 10 min) and clean up any bounced-back draft.
- **Lossless Markdown Collection**: Prefers the official **Copy response** button (with full clipboard snapshot & restore) so long outputs, code blocks, and tables come back intact.
- **Persistent Usage Limits Tracking**: Keeps Gemini's independent Settings → Usage limits window open and refreshes in place via the toolbar Reload button (1 min while active, 30 min while idle), without flickering open/close or blocking task scheduling.
- **Zero-Token Event Watcher (`gemini-worker watch`)**: Watch one or multiple jobs with zero LLM token burn; exits immediately with compact JSON when any job finishes, fails, or hits a UI blocker.
- **Native macOS Menu-Bar App & SwiftUI Settings**: Configure models, adjustable concurrency limit (`1–50`), fixed home directory, folder aliases, and optional approval rules (with portions of the macOS Accessibility & approval implementation adapted from MIT-licensed [`vorojar/gemini-ax`](https://github.com/vorojar/gemini-ax)).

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
      <sub><b>Scheduling</b> · 1–50 adjustable concurrency &amp; quota polling</sub>
    </td>
    <td align="center" width="33%">
      <a href="docs/images/settings-approvals.png"><img src="docs/images/settings-approvals.png" alt="Approval Rules Settings" /></a><br />
      <sub><b>Approvals</b> · Optional auto-allow &amp; <code># gemini-worker:run</code> rules</sub>
    </td>
  </tr>
</table>

## Concurrency Limits & Official Gemini Constraints

`Gemini Worker` lets you configure `max_running` from **`1` to `50`** (default **`5`**, supporting both direct typing and up/down stepper controls). When tuning concurrency, keep these **official Gemini macOS app & Google service limits** in mind:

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

## Quick Start (macOS 14+)

### Option A: Download Prebuilt GitHub Release (Recommended, No Xcode Needed)

1. Download **`Gemini-Worker-vX.Y.Z-macos.zip`** from [Releases](https://github.com/ginhoor/gemini-worker-mcp/releases) (Universal 2 binary for Apple Silicon & Intel, **ad-hoc signed** without Apple Developer ID notarization).
2. Unzip and run the included installer:

```sh
unzip Gemini-Worker-vX.Y.Z-macos.zip
cd Gemini-Worker-vX.Y.Z-macos
bash install.sh
```

`install.sh` clears macOS download quarantine (`xattr -dr com.apple.quarantine`), deploys the Python MCP/CLI runtime & shared `SKILL.md`, optionally re-signs with a local `Gemini Worker Local Signing` certificate if present, and safely installs `/Applications/Gemini Worker.app`.

> **Standalone App Zip**: If you download `Gemini-Worker-App-vX.Y.Z-macos.zip` directly, remove quarantine before opening:
> ```sh
> xattr -dr com.apple.quarantine "/Applications/Gemini Worker.app"
> ```
> With ad-hoc signing (no local certificate), macOS requires re-enabling `Gemini Worker` in *System Settings → Privacy & Security → Accessibility* after each upgrade.

### Option B: Build from Source

```sh
git clone https://github.com/ginhoor/gemini-worker-mcp.git
cd gemini-worker-mcp

# 1. Deploy out-of-repo runtime + sync shared SKILL.md
bash scripts/deploy.sh --revision HEAD --sync-skills

# 2. Build & install Gemini Worker.app
# Pass --ad-hoc for a quick unsigned/ad-hoc build (or create a free self-signed
# "Gemini Worker Local Signing" cert in Keychain Access and omit --ad-hoc so
# Accessibility trust persists across upgrades).
bash scripts/build.sh --ad-hoc
bash scripts/install-app.sh --ad-hoc
```

### First-Time Setup & Verification

1. Grant Accessibility permission to **Gemini Worker** in *System Settings → Privacy & Security → Accessibility*.
2. In the official Gemini macOS app (full unfolded window, Task mode), connect your home folder (`~`) once, then remove the attachment chip from the empty draft.
3. Verify:

```sh
"$HOME/.local/share/gemini-worker-mcp/current/gemini-worker" health
```

## Connect Your MCP Client

The canonical MCP server name is **`gemini_worker`**.

- **Codex**:
  ```sh
  codex mcp add gemini_worker -- "$HOME/.local/share/gemini-worker-mcp/current/gemini-worker" mcp
  ```
- **Antigravity (AGY)**:
  ```sh
  agy mcp add gemini_worker "$HOME/.local/share/gemini-worker-mcp/current/gemini-worker" mcp
  ```
- **Claude Code**:
  ```sh
  claude mcp add --transport stdio gemini_worker -- "$HOME/.local/share/gemini-worker-mcp/current/gemini-worker" mcp
  ```
- **Generic stdio MCP JSON**:
  ```json
  {
    "mcpServers": {
      "gemini_worker": {
        "command": "/Users/<your-username>/.local/share/gemini-worker-mcp/current/gemini-worker",
        "args": ["mcp"]
      }
    }
  }
  ```

Runtime data (`settings.json`, `queue.sqlite`, `rules.json`, `ready.json`, `usage.json`) is stored in `~/Library/Application Support/Gemini Worker/` (auto-migrated from legacy `Gemini Desktop Worker` / `Gemini AX` directories on upgrade).

See [README.md](README.md) and [skills/gemini-worker/SKILL.md](skills/gemini-worker/SKILL.md) for full CLI usage, multi-track parallel workflows, DSH adapter configuration, and zero-token `gemini-worker watch` integration.

## Acknowledgements & License

- **Special thanks & tribute to [`vorojar/gemini-ax`](https://github.com/vorojar/gemini-ax)**: Portions of this project's macOS Accessibility automation, command approval engine, and marked local script support (`# gemini-worker:run`, backward-compatible with `# gemini-ax:run`) were copied and adapted from `vorojar/gemini-ax` (MIT License). The original MIT license is preserved in [App/LICENSE](App/LICENSE).
- MIT License — see [LICENSE](LICENSE) and [App/LICENSE](App/LICENSE).
