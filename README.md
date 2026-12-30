# Gemini Worker MCP

> **macOS 专用 · 纯原生单 App（零 Python 依赖）** · 将官方 **Gemini macOS 桌面客户端** 封装为内置标准 **stdio MCP Server**、命令行工具与原生菜单栏并发队列调度器的独立 `.app`。  
> [English README](README.en.md)

[![Platform: macOS](https://img.shields.io/badge/platform-macOS%20only-000000?logo=apple)](https://github.com/ginhoor/gemini-worker-mcp)
[![Protocol: MCP stdio](https://img.shields.io/badge/protocol-MCP%20stdio-2563eb)](https://modelcontextprotocol.io)
[![License: MIT](https://img.shields.io/badge/license-MIT-16a34a)](LICENSE)
[![Latest Release](https://img.shields.io/github/v/release/ginhoor/gemini-worker-mcp?display_name=tag&sort=semver)](https://github.com/ginhoor/gemini-worker-mcp/releases/latest)
[![Maintenance: active](https://img.shields.io/badge/maintenance-active-2ea44f)](https://github.com/ginhoor/gemini-worker-mcp/issues)

## 项目状态与功能概览

**维护状态：活跃维护中。** 当前稳定版为 [v4.0.0](https://github.com/ginhoor/gemini-worker-mcp/releases/tag/v4.0.0)。稳定版本经本机全量验证与 Universal 2 打包后通过 [GitHub Releases](https://github.com/ginhoor/gemini-worker-mcp/releases) 发布。欢迎通过 [Issues](https://github.com/ginhoor/gemini-worker-mcp/issues) 报告问题或提出功能建议，也欢迎按 [CONTRIBUTING.md](CONTRIBUTING.md) 提交 Pull Request。

| 能力 | 说明 |
| --- | --- |
| 连接官方 Gemini 客户端 | 通过 macOS Accessibility API 驱动官方 Gemini 桌面客户端，默认使用本地 stdio MCP，不开放网络端口。 |
| Chat / Task / 追问 | 从 Codex、Antigravity、Claude Code、Cursor、Windsurf、Zed、OpenCode、DSH 等客户端派发 Chat 或 Task，回收 Markdown 结果并支持同一会话追问。 |
| 图片与视频生成（Flow 优先 + Omni 回退） | 通过 `generate_image` 生图、通过 `generate_video` 生视频（10s/15s、16:9/9:16、MP4/GIF、最多 5 张参考图）；搭配我们的开源配套项目 [**`google-flow-mcp`**](https://github.com/ginhoor/google-flow-mcp) 时优先消耗 Google Flow 月度点数并行出片，失败自动无感回退至 Gemini App 额度，并自动回收本地 MP4/PNG 与零 FFmpeg 2×2 预览拼图。 |
| 并发队列与分级自愈 | 支持多会话并发、项目目录冲突保护、SQLite WAL 队列、独立双通道看门狗与 L1–L4 分级自愈熔断，以及零 Token 的 `watch` 事件守望。 |
| CLI、菜单栏 App 与可选远程模式 | 提供原生菜单栏设置、CLI、12 个 MCP 工具和可选的 Tailscale 加固 HTTP MCP。 |

![Gemini Worker MCP 架构与核心流程总览](docs/images/architecture.png)

> [!TIP]
> **AI 一键全自动配置** — 已安装 `/Applications/Gemini Worker.app`（或克隆本仓库）后，直接把下方提示词发给 **Antigravity、Claude Code、Codex 或 Cursor**，一次确认即可完成健康检查、客户端接入、共享 Skill 同步与可选的极省配额 Subagent 插件安装：
>
> ```text
> 请帮我在本机配置 Gemini Worker MCP（默认纯本地 stdio、零端口监听）：
> 1. 检查 `/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker` 是否已安装并执行 `doctor` 与 `health`；如尚未安装且当前在本仓库目录，则按 README 运行 `bash scripts/build.sh --ad-hoc && bash scripts/install-app.sh --ad-hoc`。
> 2. 运行 `"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-cli` 与 `sync-skills`，并用 `connect <当前客户端> --write` 安全写入 MCP 配置（自动 0600 备份，可用 `--remove` 回滚）。
> 3. 如果当前是 Antigravity、Claude Code、Codex 或 DSH，帮我安装极省主会话配额的轻量转发插件：`"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-plugin --target <antigravity|claude|codex|dsh|all>`。
> 4. 若 `health` 提示缺少辅助功能权限或 Gemini 窗口未就绪，明确列出需要我手动操作的步骤。
> ```

---

## 为什么做这个项目？

很多购买了 **Antigravity** 或 **Gemini** 订阅额度的开发者，平时主力写代码在 **Codex**、**Claude Code**、**Antigravity (AGY)**、**Cursor** 或 **DSH** 里，结果账上自带的 **Gemini macOS 桌面客户端额度（5 小时限额 + 每周限额）长期吃灰、根本跑不完**。

**Gemini Worker MCP** 就是为了把这份额度彻底打通、真正跑满：
让你的主 Coding Agent 通过标准 MCP 工具，把调研、架构设计、代码审计、多模块并行编码等任务直接派给本机官方 Gemini macOS 客户端，后台并发执行、自动回收 Markdown 和生成的图片，再交回主 Agent 验收、构建和提交。

### 为什么只做 macOS 客户端 + 辅助功能（Accessibility）？

1. **原生打通本地文件系统**：官方 **Gemini macOS 桌面客户端** 的 Task 模式本身就拥有受控的本地文件夹授权与文件读写/命令执行能力，直接连接你的本地代码仓库，无需手动复制粘贴文件或搭建脆弱的网页同步桥。
2. **模拟真人桌面操作，贴近正常人工使用**：通过 macOS 原生 **辅助功能（Accessibility API）** 驱动官方客户端界面，**不逆向私有协议、不抓取 Cookie/Token、不修改/注入客户端二进制**，从根本上避开非官方协议抓取常见的风控与封号问题。
3. **默认单机零网络暴露（支持可选加固远程模式）**：默认纯本地 SQLite 队列 + stdio MCP，不监听任何网络端口；仅当用户显式启动 `gemini-worker mcp-http serve` 时才按需启用 8 层加固的 Tailscale 远程 HTTP MCP（方便从 Linux/Windows 开发机连接家里的 Mac）。

---

## 核心特性

- **纯原生单 App，零 Python / 零依赖**：菜单栏队列调度器、辅助功能执行器、CLI 命令行与标准 **stdio MCP Server**（`health_check`、`submit`、`generate_image`、`generate_video`、`followup`、`status`、`result_by_id`、`recover_answer`、`cancel_job`、`answer_question`、`clear_blocker`、`usage_limits`、`list_jobs` 共 13 个模型工具 + 1 个面板控制工具，完整支持 MCP Tool Annotations 与 `notifications/cancelled` 取消）全部集成在单个 `Gemini Worker.app` 二进制内；拖进 `/Applications` 即可接入 **Codex、Antigravity (AGY)、Claude Code、Cursor、Windsurf、Zed、OpenCode、DSH** 及任意 stdio MCP 客户端。
- **中英双语界面与智能语言上下文**：原生菜单栏、设置界面、状态提示与 Task `projectPrompt` 上下文均支持中文 / English 自适应（默认 `language: "auto"` 按系统语言及提问语言匹配，也可在设置中手动切换），不再向英文仓库任务强行拼接中文前缀。
- **自定义模型与多语言 AX 容错**：内置 `hydrogen` / `neon` / `carbon`（Chat 支持 `auto`），同时支持在「设置 → 模型与任务」或 `settings.json` 的 `custom_models` 填入未来新增或重命名的模型关键词，无需重新编译。
- **Chat / Task 双模式 + 固定主目录工作起点**：
  - `chat`：纯讨论与方案评估，支持 `thinking` 思考档位（`low` / `medium` / `high`）；
  - `task`：关联本地目录读写代码；默认 `fixed_home` 关联用户主目录 `$HOME`，每次派单用 `project` 指定工作起点，既支持跨同级项目读取，又能隔离并发边界。
- **单客户端多对话真并发（默认 5 路，可调 1–15 路）**：在原生设置界面支持**直接输入数字或上下步进调节** `max_running`（默认 `5`，最高可设为 `15`，对齐 Gemini 官方 15 任务并发硬上限，并自动计入用户在 Gemini 侧栏手动发起的进行中任务；超出时留在队列等待，拒单绝不误判为 `done`）。同一仓库内，只要为不同子任务传入**互不相交的已存在子目录**（例如 `src/vm`、`src/gfx`、`src/platform` 或独立 worktree），Worker 会并发打开多条 Gemini 会话同时推进；相同或父子重叠目录自动串行保护防写冲突，并在 `status` / `health_check` 明确回报 `wait_reason: "project_overlap"`。
- **活跃内容指纹续期 + 无进展自动停止**：取消易误杀长任务的“总时长硬上限”。只要回复区持续有新输出或工具进展就自动续期（实测可稳定跑完 70–90 分钟复杂工程任务）；连续 `timeout` 秒（默认 600 秒 = 10 分钟）零新进展则自动校验并停止卡死任务，同时清理退回输入框的本任务草稿防止自锁。
- **[生成和回收图片](#生成和回收图片)** 支持 Chat、Task 和追问中的生成图片。默认返回 PNG 路径，可按需附上标准 MCP 预览图或原尺寸图片。
- **官方 `Copy response` 无损 Markdown 回收**：优先通过回复底部的官方「Copy response」按钮采集完整原始 Markdown（完整保留超长文本、代码块与表格），采集前自动快照并在读取后还原系统剪贴板（若期间用户复制了新内容则不覆盖）。
- **额度自动监测（5h / 每周 / AI 点数）**：在 Gemini 独立设置窗常驻「用量限额」页，有任务时每 1 分钟、空闲时每 30 分钟原地点击工具栏「重新加载」刷新（不反复弹窗闪烁，也不干扰主窗口任务调度），菜单栏和 `usage_limits` 工具随时可查。
- **零 Token 事件守望（`gemini-worker watch`）**：后台静默监听 SQLite 队列，等待期间消耗 **0 LLM Token**；任一在途任务完成、报错或遇持续 UI 阻塞即刻退出并输出紧凑 JSON，可直接配合宿主 Agent 的后台任务唤醒机制精准通知原会话，彻底告别高频定时轮询空转。
- **防死锁与远程安全控制**：
  - 草稿残留、最小化或菜单遮挡时快速短路回报 `blocked_reason`，绝不死循环；
  - `clear_blocker(confirm_clear=True)` 仅在用户明确确认后清理未发送草稿/附件/还原最小化，绝不自动按发送或批准系统弹窗；
  - 自动识别「`出了点问题。请稍后重试。`」等通用服务端报错，避免假 `done`；
  - 支持**空闲自动重启高内存 Gemini 客户端**（默认 3 GB 阈值，可在设置窗调整或关闭；仅在队列空闲、无草稿且不在最前台时触发，重启后自动重连且不丢云端对话），配合 AX 防抖与渐进扫描大幅降低长跑卡顿；
  - **SQLite WAL 持久化队列 + 自动保留清理**：启用 `WAL` 并发模式避免多 MCP 进程写锁冲突；默认保留 **30 天内且最多 1000 条**已结束任务（`done` / `error` / `canceled`），每 6 小时队列空闲时自动清理（进行中与 `unconfirmed` 记录永不自动删除），支持在「设置 → 后台运行」图形界面自定义保留天数/条数或一键立即清理，也支持 `history` / `prune` 命令行审计与压缩；
  - **安全默认项与直通审批策略**：高风险的 `# gemini-worker:run` 本机脚本执行**默认关闭**（需在设置中显式开启，且与「全部自动允许」独立解耦；运行时使用独立进程组并在超时时清理整个子进程树）；Gemini 内嵌授权采用纯用户掌控的二元策略——开启「全部自动允许」时直通放行不做二次内容校验，关闭时不自动点击也不弹二次审核窗、全部交由用户在 Gemini 客户端内处理（部分 macOS Accessibility 自动化与本机标记脚本代码直接借鉴/改编并致敬 MIT 开源项目 [`vorojar/gemini-ax`](https://github.com/vorojar/gemini-ax)）。
  - **SEP-1865 MCP App 实时侧栏面板（`ui://gemini-worker/panel.html`）**：内置零依赖交互式 HTML 面板（适配深浅色主题与中英双语），在 Antigravity 侧边栏直接打开即可查看实时并发队列、5 小时/每周额度进度条、近期任务历史，并支持带二次人工确认的「取消任务」与「解除 UI 阻塞」。
- **极省主会话配额的轻量 Subagent 转发插件 + 原生 Hook / Cordis 复用**：支持 **Antigravity**（[extensions/antigravity/](extensions/antigravity/README.md)，通过 `agy plugin validate --strict`）、**Claude Code**、**Codex**（[extensions/codex/](extensions/codex/README.md)，自定义 `agents/gemini-worker-relay.toml` + 非破坏合并 `hooks.json`）与 **DSH**（[extensions/dsh/](extensions/dsh/README.md)，原生 Cordis 插件 `systemPrompt.context` + `/gemini-worker-relay` 命令 + Skills），一键 `gemini-worker install-plugin --target <antigravity|claude|codex|dsh|all>` 将 MCP 派单与零 Token `watch` 隔离在轻量/低推理子代理中，大幅降低主会话大上下文配额消耗；配合 `/gemini-worker-relay` 与 `/gemini-worker-off` 随时开关。
- **可选纯 Go 内网 HTTP API 网关（`v4.1.0` · 默认关闭 Opt-In）**：随 Release 额外提供独立零依赖纯 Go（`CGO_ENABLED=0`）Universal 2 归档 `gemini-worker-gateway-vX.Y.Z-macos.zip`，兼容 OpenAI `/v1/chat/completions`（含 SSE 心跳与断连取消）、`/v1/jobs` 异步长轮询、`/v1/images/generations`、`/v1/videos/generations` 与原生 HTTP Range `206` 流式媒体下载。强制仅绑定本机回环（`127.0.0.1`/`::1`），仅支持个人私有 Tailscale Tailnet（`tailscale serve`），硬拒绝 `0.0.0.0`、`tailscale funnel` 及任何公网暴露；硬阻断 `mode=task`、宿主机路径与 `# gemini-worker:run`。详见 [docs/API_GATEWAY_P2.md](docs/API_GATEWAY_P2.md)。
- **可选 Tailscale 加固远程 HTTP MCP（默认关闭）**：通过 `gemini-worker mcp-http` 提供纯 Swift 零依赖 Streamable HTTP MCP，内置 192-bit 隐藏路径、无状态 HMAC-SHA256 短命子令牌（支持 CIDR 绑定、`readonly` 只读沙盒与 JTI 秒级吊销）、滑动窗口 Fail2Ban、Origin 防 CSRF/DNS Rebinding、会话令牌指纹绑定与空闲自动关停，配合 `tailscale serve`（推荐私有 Tailnet）或 `funnel` 实现 Linux/Windows 远程调用家里 Mac 上的官方 Gemini 客户端。
- **完备的状态契约与锁边界**：所有任务结果附带结构化 `client_action` 字段（明确区分 `recover_or_inspect_do_not_resend`、`ask_user_before_clear_blocker`、`inspect_workspace_before_retry` 等下一步动作），完整状态机、锁与上限规范见 [docs/CONTRACTS_AND_LIMITS.md](docs/CONTRACTS_AND_LIMITS.md)。
- **一键诊断与统一日志**：新增 `gemini-worker doctor [--ax]` 输出脱敏环境与 AX 结构诊断报告（方便自助排障与提 Issue），运行日志统一输出至 `os.Logger` 与轮转文件 `~/Library/Logs/Gemini Worker/worker.log`。

---

## 界面与运行预览

### 多轨并行 CLI、`watch` 零 Token 守望与菜单栏状态

![多轨并行队列、零 Token 守望与菜单栏预览](docs/images/cli-menubar-preview.png)

### 原生 macOS SwiftUI 设置界面

<table>
  <tr>
    <td align="center" width="33%">
      <a href="docs/images/settings-models.png"><img src="docs/images/settings-models.png" alt="模型与任务设置" /></a><br />
      <sub><b>模型与任务</b> · Chat / Task 默认模型与固定主目录</sub>
    </td>
    <td align="center" width="33%">
      <a href="docs/images/settings-schedule.png"><img src="docs/images/settings-schedule.png" alt="后台运行与并发调度设置" /></a><br />
      <sub><b>后台运行与调度</b> · 1–15 可调并发输入与额度自动采样</sub>
    </td>
    <td align="center" width="33%">
      <a href="docs/images/settings-approvals.png"><img src="docs/images/settings-approvals.png" alt="授权与审批设置" /></a><br />
      <sub><b>授权与审批</b> · 可选自动放行与 <code># gemini-worker:run</code> 规则</sub>
    </td>
  </tr>
</table>

---

## 并发上限与 Gemini 官方限制说明

本项目的本地调度上限 `max_running` 支持在设置窗口中**手动输入数字或点击上下步进（支持键盘 `↑` / `↓`）**，**默认 `5`，范围 `1–15`**（对齐 Gemini macOS 官方桌面端的 15 任务并发硬上限；旧版配置若高于 `15` 会自动钳位为 `15`）。在实际调高并发数之前，建议先了解 **Gemini macOS 客户端与 Google 官方层面的真实边界**：

1. **Tasks（任务）并发硬上限：最多 15 个同时运行（官方帮助文档明确说明）**
   - 据 Google 官方帮助文档（*Create & manage schedules for tasks in Gemini*），同一时间最多允许 **15 个 Task** 并行运行；达到 15 个后，新提交或到点触发的定时任务都会被挡住，需等在途任务结束。
   - 另附定时计划上限：Google AI Pro / Ultra 最多 **50 个活跃计划**，Free / Plus 最多 **10 个**。
2. **普通 Chat 对话并发：官方未公布固定数字上限**
   - 单对话内串行（同一会话不能同时跑两轮生成），但多个不同对话可在后台同时生成（无需多开窗口）。
   - Google 未对 macOS 客户端单独公开「最多同时生成几个 Chat」的硬数字，实际受 Google 服务端突发限流（`Too many requests` / 服务端报错）制约。
3. **真正最容易先碰到的限制是「算力额度」，而不是并发槽位数**
   - Gemini 按算力型配额（compute-based usage limits）计量，受模型档位、上下文长度、多步工具调用 / Computer Use 复杂度影响，采用 **5 小时滚动窗口 + 每周上限**。
   - 同一 Google 账号在 macOS 客户端、网页端和移动端共享同一个额度池；并发开多路重任务会成倍加速消耗 5 小时窗口（可用菜单栏与 `usage_limits` 实时监控）。
4. **Computer Use / 本地操作任务的隐性并发制约**
   - 官方未另行公布 Computer Use 专属并行数上限；它虽在独立后台窗口执行、不抢占主鼠标键盘，但并发多路本地操作时容易受本机内存 / CPU 资源、系统权限审批弹窗，以及同文件 / 同应用状态冲突限制。

> **实践建议**：日常多轨编码推荐沿用默认 `5`；若机器内存充足且需要高并发批量任务，可按需在设置中调高（最高 `15`），超出部分会自动留在本地队列等待空闲槽位（同时自动计入 Gemini 侧栏中手动启动的运行中任务），并请留意 5 小时算力窗口消耗。

---

## 环境要求与窗口摆放说明（重要）

- **操作系统**：macOS 14.0+（Apple Silicon / Intel 通用二进制，已安装并登录官方 **Gemini macOS 桌面客户端** `com.google.GeminiMacOS`）
- **运行依赖**：**零外部依赖**（不需要 Python、`uv`、`venv` 或 Node.js；仅开发时从源码编译才需要 Xcode Command Line Tools）
- **系统权限**：为安装后的 `Gemini Worker.app` 授予 **系统设置 → 隐私与安全性 → 辅助功能** 权限

### Gemini 桌面窗口摆放要求（必读）

Gemini Worker 通过 macOS 原生辅助功能（Accessibility API）读写和点击官方 Gemini 桌面客户端界面，因此窗口状态必须满足以下条件：

- **✅ 可以放在后台、不必置顶、不必是当前焦点窗口**：
  - 你可以正常在最前面使用 IDE、终端、浏览器或其他任何应用；
  - Gemini 客户端可以压在其他窗口后面、放到屏幕一侧或副屏，**不需要保持在最前面，也不会抢占焦点**。
- **❌ 必须始终「铺在桌面外面」保持完整展开，以下状态均会导致无法使用**：
  1. **不能最小化到程序坞（Dock）**：一旦最小化，辅助功能无法读取或点击界面元素，Worker 会停止派单并回报 `dialog_or_minimized`。
  2. **不能切换为迷你悬浮框 / 紧凑小窗**：必须保持**完整主窗口展开状态**，不能缩成迷你框，否则无法定位主界面分栏并回报 `open_full_window`。
  3. **不能隐藏（`⌘H`）或收起左侧边栏，也不能把窗口拉得过小**：左侧会话列表必须保持展开，主窗口需保留正常可用尺寸，确保输入框、模型/模式切换、会话列表、发送与复制按钮等**所有可交互元素都能被读取和点击**（侧边栏收起会回报 `open_sidebar`）。
  4. **保持恰好一个 Gemini 主窗口展开在当前桌面空间**：尽量不要把主窗口放到未激活的独立全屏 Space 里，也不要同时开启多个 Gemini 主窗口（否则回报 `need_one_gemini_window`）。独立的「设置 → 用量限额」小窗可以常驻打开，Worker 会自动过滤它，不会冲突。

---

## 下载与使用指南（约 2 分钟）

### 第 1 步：下载并安装单个 `Gemini Worker.app`（推荐，免编译、零 Python）

1. 前往本仓库 [Releases](https://github.com/ginhoor/gemini-worker-mcp/releases) 下载最新版的 **`Gemini-Worker-vX.Y.Z-macos.zip`**（Universal 2 通用二进制，支持 Apple Silicon 与 Intel，采用免费 **ad-hoc 签名**，无 Apple Developer ID 公证；如需使用 `v4.1.0+` 可选纯 Go HTTP API 网关，可按需一并下载配套的 **`gemini-worker-gateway-vX.Y.Z-macos.zip`**，并使用同页 **`SHA256SUMS.txt`** 校验）。
2. 双击解压得到 **`Gemini Worker.app`**，直接拖入 `/Applications`（应用程序）文件夹。
3. 首次打开前，在终端执行一次解除 macOS 下载隔离属性（避免 Gatekeeper 拦截）：
   ```sh
   xattr -dr com.apple.quarantine "/Applications/Gemini Worker.app"
   ```
4. 双击打开 `/Applications/Gemini Worker.app`，顶部菜单栏会出现 Gemini Worker 图标（首次启动会自动生成默认配置 `~/Library/Application Support/Gemini Worker/settings.json`）。

> **升级提示（ad-hoc 签名）**：如果你使用 Release 里的 ad-hoc 签名包，每次覆盖升级新版 App 后，macOS 会要求到 **系统设置 → 隐私与安全性 → 辅助功能** 中删除旧条目或重新勾选一次 `Gemini Worker`。如果希望后续升级免重授权限，可参考下方「从源码构建」在钥匙串创建一个免费的本地自签名证书 `Gemini Worker Local Signing`。

### 第 2 步：首次授权（一次性）

1. **辅助功能权限**：打开 **系统设置 → 隐私与安全性 → 辅助功能**，勾选 **Gemini Worker**（也可在菜单栏点「设置 → 后台运行 → 打开系统设置…」直达）。
2. **Gemini 文件夹关联**：打开官方 Gemini 客户端（保持完整主窗口铺在桌面展开）→ 新建对话切到 **Task** 模式 → 点击 **文件夹 → 添加新文件夹**，授权你的用户主目录（`~`），随后把草稿中刚勾选的文件夹点「移除」清空输入框即可。
3. **验证就绪**：点击菜单栏图标看到 **「Gemini Worker · 已就绪」**，或在终端执行：
   ```sh
   "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" health
   ```
   看到 `"state": "ready"` 即表示整条链路已就绪！

### 第 3 步：接入你的主 Coding Agent（支持设置窗一键复制与同步）

最简单的方式是点击菜单栏图标 → **「设置… → MCP 接入」**：
- 一键点击 **「同步到本机客户端」**，自动把内置的共享 Skill（`SKILL.md`）复制到本机已存在的 AGY / Codex / Claude Code / DSH skills 目录；
- 一键点击 **「安装 / 更新」**，把 `~/.local/bin/gemini-worker` 软链指向 `/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker`（可选，方便终端直接敲 `gemini-worker`）；
- 一键复制下方对应客户端的接入命令或 JSON 配置。

固定 MCP 服务启动入口为（MCP Server 标准名称：**`gemini_worker`**）：

```text
"/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" mcp
```

#### Codex CLI

```sh
codex mcp add gemini_worker -- "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" mcp
```

#### Antigravity (AGY)

```sh
agy mcp add gemini_worker "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" mcp
```

#### Claude Code

```sh
claude mcp add --transport stdio gemini_worker -- "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" mcp
```

#### Cursor / Windsurf / 通用 stdio MCP 客户端（JSON 配置）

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

- **Antigravity 完整插件（推荐：含 MCP App 实时面板 + `flash_lite` 省配额转发 Subagent + `PreInvocation` Hook）**：
  ```sh
  agy plugin install https://github.com/ginhoor/gemini-worker-mcp/tree/main/extensions/antigravity
  # 或由已安装 App 一键同时部署 Antigravity 与 Claude Code 轻量转发插件：
  "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" install-plugin --target all
  ```
- **一键安全写入 / 回滚各客户端 MCP 配置（自动 `0600` 备份）**：
  ```sh
  "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" connect agy --write      # 支持 agy / codex / claude / cursor / opencode / dsh
  "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" connect agy --remove     # 无损回滚
  ```
- **极简纯 CLI + Skill 路线（零常驻 MCP 进程、零空闲 Tool Schema Token）**：如果宿主 Agent 已有终端执行能力，仅运行 `install-cli` + `sync-skills` 即可直接通过 `gemini-worker submit` / `watch` / `result` 协作，无需挂载 MCP Server。

### 可选：`v4.1.0` 纯 Go 内网 HTTP API 网关（默认关闭 / 仅限个人私有自用）

如果需要用标准 OpenAI SDK、异步 Jobs 或局域网个人设备调用家里 Mac 的 Gemini Worker，可从 Release 下载配套归档 **`gemini-worker-gateway-vX.Y.Z-macos.zip`**（含 Universal 2 `gemini-worker-gateway`、`deploy/gateway-ctl.sh` 与 LaunchAgent 模板）：

```sh
unzip gemini-worker-gateway-v4.1.0-macos.zip && cd gemini-worker-gateway-v4.1.0-macos
xattr -dr com.apple.quarantine ./gemini-worker-gateway
./gemini-worker-gateway version && ./gemini-worker-gateway check

# 签发个人 API Key（明文仅打印一次，磁盘仅存加盐 HMAC-SHA256 摘要）
./gemini-worker-gateway key create --key-id dev-mac --scopes "chat,images,videos,jobs:read,usage:read"

# 仅绑定本机回环启动（默认 127.0.0.1:18489）
bash deploy/gateway-ctl.sh start --host 127.0.0.1 --port 18489

# 可选：仅向个人私有 Tailscale Tailnet 暴露（通过 https://<your-mac>.ts.net 访问，严禁 Funnel）
bash deploy/gateway-ctl.sh stop
bash deploy/gateway-ctl.sh start --host 127.0.0.1 --port 18489 --trust-proxy
bash deploy/gateway-ctl.sh tailscale-serve on --port 18489
```

> **安全与自用边界声明**：HTTP API 网关默认关闭（`Gemini Worker.app` 零网络监听端口），仅允许本机回环（`127.0.0.1` / `::1`）或个人私有 Tailscale Tailnet（`tailscale serve`）访问，**硬拒绝 `0.0.0.0`、Tailscale Funnel 及任何公网暴露**；HTTP 接口完全禁止 `mode=task`、宿主机文件系统路径与 `# gemini-worker:run` 执行。本功能**仅限个人自有设备合规自用**，严禁多人共享、对外转售或规避 Google 服务条款与个人账号配额限制。完整接口与运维说明见 [docs/API_GATEWAY_P2.md](docs/API_GATEWAY_P2.md)。

#### 可选：从 Linux / Windows 远程连回本机 Mac（Tailscale 加固 HTTP MCP，默认关闭）

> 默认情况下 `Gemini Worker.app` **完全不监听任何网络端口**。仅当你需要在外面或 Linux/Windows 开发机上远程调用家里 Mac 的官方 Gemini 客户端时，再手动按需启动：

```sh
WORKER="/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker"
"$WORKER" mcp-http init                                              # 生成 0600 192-bit 隐藏路径与 256-bit 主密钥
"$WORKER" mcp-http serve --port 18488 --idle-timeout 60              # 仅绑定 127.0.0.1，60 分钟无请求自动关停
"$WORKER" mcp-http serve-ts on --port 18488                          # 推荐：仅在私有 Tailnet 内暴露（公网用 funnel on）
"$WORKER" mcp-http token --ttl 30m --scope full                      # 签发 30 分钟短期 HMAC 令牌（只读用 --scope readonly，可加 --cidr）
# 联调完毕随时关闭与吊销：
"$WORKER" mcp-http serve-ts off --port 18488
"$WORKER" mcp-http revoke <JTI>
```

#### DSH（可选：附带 Session 项目目录自动注入适配器）

`Gemini Worker.app` 内部已打包 DSH Cordis 适配器（`dsh-project.mjs`），在省略 `project` 时自动注入当前 DSH Session 的工作目录，同时允许显式传入互不相交的子目录实现单仓多轨并行。在 `~/.dsh/cordis.patch.yml` 中配置：

```yaml
- insert:
  - id: gemini-worker-project
    name: file:///Applications/Gemini%20Worker.app/Contents/Resources/adapters/dsh/dsh-project.mjs
    config:
      transport: stdio
      serverName: gemini_worker
      command: /Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker
      args: [mcp]
      toolCallTimeoutMs: 75000
      startupTimeoutMs: 20000
      failOnStartupError: false
```

---

## 日常使用方式

完成接入并同步共享 Skill（[skills/gemini-worker/SKILL.md](skills/gemini-worker/SKILL.md)）后，你可以直接用自然语言指挥你的主 Agent（Codex / AGY / Claude Code / Cursor / DSH）：

- **纯方案讨论（Chat 模式）**：
  > 「交给 Gemini Chat 的 Carbon 评估一下这个缓存架构方案，拿回结果后告诉我你的判断。」
- **读本地代码仓调研（Task 模式，只读）**：
  > 「把这个重构调研交给 Gemini Worker，本轮只读分析不改文件，完成后把结论取回来。」
- **单仓多轨真并行（跑满并发与额度）**：
  > 「先建好 `src/vm`、`src/gfx`、`src/platform` 三个子目录，分别作为 `project` 参数并发派 3 个 Gemini Worker 任务推进，用后台 `watch` 等任一完成再唤醒继续。」
- **查额度**：
  > 「查一下 Gemini 额度。」

---

## 从源码构建（可选，面向开发者 / 自定义证书签名）

若想自行编译或使用本地自签名证书让升级永久保留辅助功能权限（只需 Xcode Command Line Tools，无需 Python）：

```sh
git clone https://github.com/ginhoor/gemini-worker-mcp.git
cd gemini-worker-mcp

# 方式 1：快速 ad-hoc 签名构建并安装到 /Applications/Gemini Worker.app
bash scripts/build.sh --ad-hoc
bash scripts/install-app.sh --ad-hoc

# 方式 2：若已在钥匙串创建免费自签名代码签名证书 'Gemini Worker Local Signing'
# （打开 钥匙串访问 -> 证书助理 -> 创建证书 -> 自签名根证书 / 代码签名），省略 --ad-hoc 即可
bash scripts/build.sh
bash scripts/install-app.sh
```

`scripts/install-app.sh` 会在确认队列无在途任务后备份旧版、安装并启动新版 App，同时自动执行 `sync-skills` 和 `install-cli`。

---

## CLI 与 MCP 工具一览

### MCP 工具（12 个，含 MCP Tool Annotations）

| 工具 | 作用 |
| --- | --- |
| `health_check` | 查看 Worker 状态、运行/排队数、并发上限、队列预览（含 `wait_reason` / `idle_s`）、`self_heal` 自愈状态、`google_flow` 探测状态与最近额度摘要 |
| `submit` | 提交 `chat` 或 `task` 任务，支持 `model`（含 `custom_models`）、`thinking`、`project`、`timeout`（无进展超时，默认 600s）、`request_id` 去重 |
| `generate_image` | 生图任务，返回 `job_id`；支持 `aspect_ratio`、最多 5 张参考图、`output_dir` 导出与 `provider`（`auto` 优先走 Google Flow，失败自动回退 Gemini App） |
| `generate_video` | 生视频/GIF 任务（`duration` 10s/15s、`16:9`/`9:16`、`video`/`gif`、最多 5 张参考图、`output_dir` 导出与 2×2 关键帧预览）；默认 `provider="auto"` 优先走 Google Flow，失败自动回退 Gemini App 原生 Omni 视频工具 |
| `followup` | 在已完成任务的同一 Gemini 会话内继续追问，继承原模型与目录上下文，返回新 `job_id` |
| `status` | 轻量查询任务状态，不拉取正文；运行中返回 `idle_s`，排队中返回 `wait_reason` / `blocked_by_job_id` |
| `result_by_id` | 回收结果（可等待 `0`–`45` 秒，支持 `notifications/cancelled` 立即取消）；遇到 UI 阻塞 2 秒内快速短路返回 `blocked_reason` |
| `recover_answer` | 只读补取 `unconfirmed` 或已完成的回复（默认 `allow_switch=True` 自动切过去复制并切回，绝不重发） |
| `cancel_job` | 取消排队任务或请求停止运行中任务（自动清理退回输入框的本任务原草稿） |
| `answer_question` | 远程回答或关闭运行中会话弹出的 Gemini 交互式多选/自定义回答提问卡片（`choice` / `text` / `dismiss`） |
| `clear_blocker` | 仅在用户明确确认后（`confirm_clear=True`）远程清空未发送草稿/附件/菜单或还原最小化 |
| `usage_limits` | 读取 5 小时/每周限额与重置时间缓存（`refresh=True` 立即原地刷新） |
| `list_jobs` | 只读列出最近任务历史与队列状态/错误统计（适合跨会话找回 `job_id`） |

### 生成和回收图片

1. 调用 `generate_image`，传入 `{"prompt":"一座纸雕灯塔，晨雾，暖色灯光","aspect_ratio":"1:1","request_id":"beacon-01"}`。每个新请求使用独立的 `request_id`。宽高比作为提示发送给 Gemini，实际尺寸见返回值。
2. 立即运行返回的 `watch_command`。任务完成后调用 `result_by_id`，传入 `{"job_id":"<返回的 job_id>","image_mode":"preview"}`。
3. 检查 `images` 和 `image_error`。第一块始终是原有 JSON 文本，含 `answer`。只有图片时正文可以为空。旧任务或图片未取全时，用 `recover_answer` 在原会话中补取，避免重发生图请求。

| `image_mode` | `result_by_id` 和 `recover_answer` 的交付内容 |
| --- | --- |
| `file`（默认） | 返回 Worker 所在 Mac 的 PNG 路径、宽高、字节数和 SHA-256。CLI 的 `result` 和 `recover` 也使用这种方式 |
| `preview` | 附加长边最多 768 像素的 MCP 图片块 |
| `inline` | 附加原尺寸 PNG 图片块，适合远程客户端。图片总量超过 24 MiB 时保留文件信息并返回提示 |
| `none` | 省略图片元数据和图片块，采集与历史保留规则不变 |

普通 `submit` 和 `followup` 也会从已匹配的回复中自动采集图片。Worker 使用图片菜单的“复制图片”，临时占用系统剪贴板。采集期间若有其他复制操作，请检查 `image_error`。菜单识别覆盖中英文，取决于 Gemini 版本和模型是否支持生图。

图片缓存在 Worker 数据目录下的 `images/<job_id>/`，随任务历史清理。要长期保留，在本机 stdio MCP 调用 `generate_image` 时可传已有目录 `output_dir`（绝对路径或 `~/`），另存 `gemini-<job_id>-<序号>.png`。返回的 `export_path` 指向独立副本。目录只供本机使用，不发送给 Gemini。补取和追问不会重复导出。当前 `format` 仅支持 `png`。

### CLI 常用命令

所有命令行子命令均直接内置在 `Gemini Worker.app` 内部（安装软链后也可直接用 `gemini-worker`）：

```sh
WORKER="/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker"

"$WORKER" health
"$WORKER" doctor [--ax]                         # 一键输出脱敏环境、权限、SQLite 与 AX 诊断报告
"$WORKER" submit --mode chat --model carbon --thinking high --prompt '比较两种调度策略的优缺点'
"$WORKER" submit --mode task --model carbon --project "$PWD" --prompt '只读分析目录结构，不修改文件'
"$WORKER" image --aspect-ratio 1:1 --provider auto --prompt '一座纸雕灯塔，晨雾，暖色灯光'
"$WORKER" video --duration 10 --aspect-ratio 9:16 --provider auto --prompt '晨光微风吹过海面的柔和镜头'
"$WORKER" status <JOB_ID>
"$WORKER" result <JOB_ID> --wait 30
"$WORKER" watch <JOB_ID_1> [JOB_ID_2 ...]       # 零 Token 本地事件守望，任一完成或阻塞立即输出 JSON 退出
"$WORKER" followup <JOB_ID> --prompt '把结论压缩成 3 条检查项'
"$WORKER" recover <JOB_ID>                      # 只读补取；加 --current-only 要求先手动选中会话
"$WORKER" cancel <JOB_ID>
"$WORKER" clear-blocker --confirm               # 需人工确认后执行
"$WORKER" usage [--refresh]
"$WORKER" history [--limit 20] [--state done] [--stats]  # 查看历史任务记录、状态/错误统计与队列库体积
"$WORKER" prune [--days 30] [--keep 1000] [--dry-run] [--vacuum]  # 手动清理过期历史记录并可选压缩数据库
"$WORKER" sync-skills [--target DIR]            # 将内置 SKILL.md 同步到本机已存在的 Agent 客户端或自定义目录
"$WORKER" install-cli                           # 创建 ~/.local/bin/gemini-worker 快捷软链
"$WORKER" connect <agy|codex|claude|cursor|opencode|dsh> [--write|--remove]  # 打印或安全写入/回滚 MCP 配置
"$WORKER" install-plugin [--target antigravity|claude|codex|dsh|all] [--uninstall]  # 安装/卸载极省配额轻量 Subagent 转发插件
"$WORKER" relay-state <get|set|off|list> [--session KEY]                           # 查看或调整会话级 Subagent 转发状态
"$WORKER" relay-hook [--harness antigravity|claude|codex|dsh]                      # 原生 PreInvocation / UserPromptSubmit / DSH 转发 Hook
"$WORKER" mcp-http <init|token|revoke|serve|serve-ts|funnel>                 # 可选加固远程 HTTP MCP（默认关闭）
"$WORKER" api-key <create|list|revoke>                                       # 签发/查看/吊销摘要存储的 HTTP API Key
"$WORKER" api-gateway --host 127.0.0.1 --port 18489                          # 旧版 Swift Phase 1 回退入口（已弃用，推荐使用独立纯 Go gemini-worker-gateway，详见 docs/API_GATEWAY_P2.md）
```

---

## 目录与配置说明

所有运行数据均存放在仓外，权限为当前用户独占（`0700` / `0600`）：

- **配置文件**：`~/Library/Application Support/Gemini Worker/settings.json`（首次打开 App 自动初始化，可通过菜单栏图标 →「设置…」图形界面调整默认模型、并发上限、高内存自动重启阈值、历史记录保留天数/条数、`fixed_home`、别名目录、审批规则与 MCP 接入）
- **队列数据库与审批规则**：`~/Library/Application Support/Gemini Worker/queue.sqlite`（SQLite WAL 模式，默认保留 30 天 / 1000 条已结束任务）、`rules.json`、`last-run.log`
- **实时快照 / 额度缓存**：`ready.json`、`usage.json`
- **应用本体**：`/Applications/Gemini Worker.app`（内置菜单栏调度器、CLI、stdio MCP Server、共享 `SKILL.md` 与 DSH 适配器）

> 从旧版本（v2.x 的 `Gemini Desktop Worker`）升级时，App 启动与安装脚本会自动迁移已有配置、队列与审批规则，无需手动复制。

---

## 本地自检与开发测试

仓库提供标准 SwiftPM [`Package.swift`](Package.swift)（可直接用 Xcode 或 VS Code SourceKit-LSP 打开开发），以及完整单测、端到端回归测试与契约文档（详见 [docs/CONTRACTS_AND_LIMITS.md](docs/CONTRACTS_AND_LIMITS.md)、[CONTRIBUTING.md](CONTRIBUTING.md) 与 [SECURITY.md](SECURITY.md)）：

```sh
sh -n scripts/build.sh scripts/install-app.sh scripts/package-release.sh
bash -n deploy/gateway-ctl.sh
plutil -lint deploy/io.github.ginhoor.gemini-worker-gateway.plist.template
swift test -Xswiftc -warnings-as-errors
(cd gateway && go vet ./... && go test -race -count=1 ./...)
bash scripts/build.sh --check-only --universal
node --test adapters/dsh/test_dsh_project.mjs
python3 -B -m unittest discover -s tests -p 'test_worker.py' -v
agy plugin validate --strict extensions/antigravity
```

---

## 安全与使用边界（v4.0.0 纵深护栏 · 区别于通用视觉 GUI Agent）

- **零录屏、零抢鼠标的后台 15 路并发 AX 引擎**：不索要高敏「屏幕录制」权限、不注入全局键鼠事件；纯语义 Accessibility IPC + `BackgroundFocusGuard` 后台保活，用户前台写代码零干扰。
- **确定性事务状态机与崩溃对账**：SQLite WAL 严格区分状态，进程中断自动转 `unconfirmed` 绝不盲重放，配合只读 `recover_answer` 精准核对。
- **出模护栏、观测锚定与硬件级急停/确认**：
  - **密钥脱敏、出站硬拦截与附件路径保护**：`SecretRedactor` 自动清洗系统日志与 `worker.log` 中的高危密钥，并硬拦截误贴 PEM 私钥与本机网关密钥的出站 prompt；`SafeAttachmentReader` 仅在本地 `--attach` 文件上传读取时拦截受保护凭据路径（`.env` / `~/.ssh` / `rules.json`）。
  - **纯用户掌控的 Gemini 内嵌授权直通策略**：Worker 不对 Gemini 卡片做二次内容校验（避免误拦中断自动链路）。开启「全部自动允许」时直通放行所有匹配的 Gemini 内嵌卡片与本地 MCP 关联弹窗；关闭时不自动点击也不弹二次审核窗，全部由用户在 Gemini 客户端内直接决定。结构安全边界始终保留：绝不自动点击 macOS 系统弹窗或交互式提问卡片。
  - **NOCA 观测锚定（Observation Anchoring）**：`clear_blocker`（`expected_draft_sha256`）、`answer_question`（`expected_question_sha256`）与内嵌授权卡片 `recheck` 在写动作前二次核验会话与内容一致性，防止 SwiftUI 异步重排与盲清草稿。
  - **Freefall 风格 `--dry-run` 预检 + 双击 `Esc` 全局急停**：`submit` / `image` / `video` / `followup` 均支持零副作用只读预检；双击物理 `Esc`（80–350ms）立即暂停派单并中止在途 AX 等待循环。
  - **DeskDive 风格本地物理确认门禁（可选开关）**：在设置中开启 `physical_confirm_gate` 后，清空非空用户草稿必须由本地物理鼠标点击确认（拒绝 `AXPress` 与合成 `CGEventPost`，30s 超时自动 Fail-Closed）。
- **外部输出视为不可信文本**：Gemini 返回的 `answer` 不应直接当作特权命令执行，仍应由主 Agent 或人工审阅验收。
- **仅操作官方桌面端界面与严格个人自用边界**：本项目不逆向私有 API、不保存或转发账号凭据；可选 HTTP API 网关默认关闭、强制仅本机回环或个人私有 Tailscale 内网（硬禁公网 Funnel 暴露），严禁对外共享/转售，请严格遵守 Google / Gemini 服务条款与个人账号配额限制。

---

## 配套开源项目 / Companion MCP Plugin

如果你订阅了 Google AI Ultra / Pro 并有每月自带的 **Google Flow 点数**，可以同时安装我们的配套开源 MCP 插件：

- **[`ginhoor/google-flow-mcp`](https://github.com/ginhoor/google-flow-mcp)** — 零依赖的 **Google Flow（`flow.google.com`）** 本机 MCP 服务与隔离 Chrome `--app` 后台工作器（支持 Omni 1.2 Flash / Veo 3.1 Lite 生视频、Nano Banana 3 生图、首尾帧动画 `/animate` 与 720p/1080p/4K/8K 高清导出，绝不干扰日常 Chrome）。
- **与 `Gemini Worker`（v3.9.0+）自动联邦联动**：
  - 安装 `google-flow-mcp` 后无需繁琐配置，`Gemini Worker` 会自动探测本机 `google-flow-mcp`（支持 `~/.local/bin/google-flow-mcp`、`PATH` 或已有 MCP 配置）。
  - 调用 `generate_image` / `generate_video` 时（默认 `provider="auto"`），**优先通过 Google Flow 独立后台并行出片**，消耗 Flow 月度点数而不占用 Gemini App 的 5 小时/每周额度与 15 并发上限。
  - 若 Flow 未安装、未登录/人机校验阻塞、点数耗尽、触发 `max_credits` 安全门禁或生成失败，**自动单次回退至 Gemini App 额度**完成（绝不重复扣点重试）。
  - 可在菜单栏 **设置…** 中随时开关此优先路由、调整默认分辨率（`720p`/`360p`）与单次扣点上限，或在调用时显式传 `provider="flow"` / `"gemini"`。

---

## 致敬与许可

- **特别致敬 [`vorojar/gemini-ax`](https://github.com/vorojar/gemini-ax)**：本项目的部分 macOS Accessibility 辅助功能操作、命令审批规则与本地标记脚本（`# gemini-worker:run`，兼容 `# gemini-ax:run`）实现直接参考、复制并改编自 `vorojar/gemini-ax`（MIT License），在此向原作者致敬与感谢！原项目 MIT 许可完整保留于 [App/LICENSE](App/LICENSE)。
- 本项目基于 **MIT License** 开源（见 [LICENSE](LICENSE)）。
