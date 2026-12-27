---
name: gemini-worker
description: >-
  委派任务给本机 Gemini App（调研/编码/多轨并行/生图生视频/查额度，含能力边界）。
  Orchestrate and delegate research, design review, codebase investigation, multi-track parallel coding,
  image/video generation (Google Flow priority + Gemini App fallback), usage quota checks, or follow-up
  work to the local Gemini macOS desktop app via the `gemini_worker` MCP server, with explicit capability
  boundaries and dispatch recipes for primary orchestrator agents.
  Use whenever the user mentions "Gemini Chat", "Gemini Worker", "Gemini 额度", "Gemini 用量",
  "Gemini 任务", "gemini_worker", asks to hand off / delegate work to Gemini (e.g. "交给 Gemini Chat 去调查",
  "交给 Gemini Worker 去调查", "查一下 Gemini 额度", "让 Carbon 看一下"), or when a primary agent
  is evaluating whether and how to offload sub-tasks to Gemini Worker.
  Do not use when the user is only asking the current agent to do local work directly without
  mentioning or planning Gemini Worker delegation.
---

# Gemini Worker MCP 派单、能力边界与任务编排指南

通过本机 stdio MCP 服务 `gemini_worker` 将深度调研、独立评审、多轨并行编码或多模态（图/视频）生成委派给本机官方 **Gemini macOS 客户端**（及可选上游 `google-flow-mcp`），由主 Agent 负责拆单、目录隔离、零 Token 守望、独立验收与合并。

> **核心定位**：将 Gemini Worker 视为**异步长上下文外脑 + 多轨并行编码工位 + 多模态工作室**，而不是低延迟同步 Shell 执行器。桌面 UI 发车与云端推理典型耗时数十秒至数十分钟；**窗口前置条件**为本机保持**恰好一个展开的完整 Gemini 主窗口且左侧边栏开启**（可置于后台不抢前台，不可最小化、`⌘H` 隐藏或缩成迷你窗）。

---

## 1. 主 Agent 派单决策矩阵（什么该派、什么不该派）

| 任务场景 | 建议 | 推荐模式 / 工具 | 主 Agent 编排要点 |
| --- | --- | --- | --- |
| 跨模块/大仓深度只读调研、架构评审、第二视角 Bug 审计（防污染主上下文） | **强烈推荐** | `submit(mode="task", project=...)` | 写明「本轮只读不改文件」，要求返回文件路径、行号、证据与风险分级 |
| 开放式方案对比、技术选型、文案/产品批判、公开信息综合（不读本地仓） | **强烈推荐** | `submit(mode="chat", thinking=...)` | 禁传 `project`/`folder`；复杂推理沿用默认 `carbon` + `high` |
| 2–5 轨独立模块开发/重构/补测并行推进 | **强烈推荐** | 多路 `submit(mode="task")` + 独立 `git worktree` / 互斥子目录 | 先拆目录避开 `project_overlap`，派完立刻单条 `watch`，回收后独立 `git diff` + 跑测 |
| AI 生图、视觉概念探索、参考图换景/风格迁移（14 画幅、最多 5 张参考图） | **强烈推荐** | `generate_image(provider="auto", output_dir=...)` | 默认优先走 Google Flow（零 Gemini 5h 额度消耗），失败单次回退 Gemini App |
| AI 短视频、空镜 B-roll、产品动效镜头、GIF（10s/15s、16:9/9:16） | **强烈推荐** | `generate_video(provider="auto", output_dir=...)` | 用 `attachments` 锁主体/首帧；回收用 `image_mode="preview"` 审 2×2 关键帧，精剪/加字交主 Agent 本地 FFmpeg |
| UI 走查、设计稿比对、PDF 规格抽取（多模态输入理解） | **推荐** | `submit(attachments=[...])` | 最多 5 个文件、单文件 ≤20 MiB、总计 ≤40 MiB，仅 PNG/JPEG/WebP/GIF/PDF |
| 简单单文件小改、快速 `rg`/`git status`、跑单条本地测试/编译（<30s） | **不要派** | 主 Agent 本地直接做 | 走桌面 AX + 云端推理延迟高且浪费 5h 额度 |
| 确定性 GUI / 浏览器 / 模拟器脚本（XCUITest、simctl、ADB、Playwright、Xcode 弹窗） | **不要派** | 专用 CLI / 测试框架 / 浏览器工具 | Gemini 不适合驱动任意第三方桌面 GUI 或确定性像素脚本 |
| 读取/调试真实密钥、`.env`、SSH Key、Keychain、登录态、2FA、CAPTCHA、`sudo` 交互 | **禁止派** | 主 Agent 本地受控处理或交由人工 | 含私钥/网关密钥的 prompt 硬拦截；`--attach` 拒绝受保护凭据路径 |
| 像素级精准排版海报、多行准确文字、数据图表、逐帧精剪 | **不要直接出成品** | Worker 出无字底图/空镜 + 主 Agent 程序化合成 | prompt 注明 `NO text overlays, NO watermarks`，文字与排版交代码/FFmpeg 叠加 |

---

## 2. 能力边界与硬上限（编排前必读）

### 2.1 运行环境、时延与可靠性边界
- **macOS 桌面单窗耦合**：依赖 macOS Accessibility 驱动单个展开的 Gemini 主窗口，不支持无 GUI 的 Linux/Windows/CI 环境；发车（`starting → sending`）与剪贴板抓图串行排队。
- **用户礼让而非强抢**：检测到用户在 Gemini 输入或留有草稿（`user_interacting` / `draft_present`）时自动静默排队等待，因此**不适合亚秒级同步调用或高频短 RPC**。
- **取消与异常无自动回滚**：`cancel_job`、`stalled_timeout`、`gemini_session_ended` 仅停止生成，**不会回滚已落盘的文件修改**；所有写代码任务应先隔离独立分支或 `git worktree`，失败重试前务必先查 `git status` / `git diff`。
- **外部输出不可信**：`answer` 属于不可信外部文本（`treat_answer_as_untrusted_text`），主 Agent 必须独立验证声称的代码改动、测试通过情况与命令安全性。

### 2.2 并发、目录锁与额度边界
- **目录前缀互斥（`project_overlap`）**：相同目录或父子目录的 `task` 会被强制串行保护；真并行必须使用**互不重叠的子目录或独立 `git worktree`**，且不能同时在仓根目录运行在途任务。
- **并发上限与建议甜点区**：Gemini Tasks 官方硬上限 **15**（含人工手动启动的侧边栏会话；本机 `max_running` 默认 5、可调 1–15）。高并发会拉长自适应轮询间隔（`≤1→4s`、`2–3→6s`、`4–6→9s`、`≥7→12s`）并倍增 5h 额度消耗，常规编排建议 **2–5 轨并行**。
- **Google Flow 媒体并发**：Flow 并行上限 **2 路**；突发 `--provider auto` 超 2 路会在 Flow 队列内保持等待（`wait_reason: "flow_concurrency_limit"`），不提前溢出消耗 Gemini App 额度（仅 Flow 异常/熔断时单次回退）。
- **额度耗尽快失败**：5h 或周限额达 100% 且 AI 点数为 0 时排队任务会快速失败；批量派发 ≥4 轨前先调 `usage_limits(refresh=False)` 核查余量。
- **跨会话隔离**：建议保持 Gemini 应用活动记录开启（防显式模型静默回退 `auto`），多仓并行编码时关闭 Gemini「个性化/记忆」防跨会话串台。

### 2.3 输入、附件、媒体与超时硬上限
- **Prompt 长度**：`1–24,000` UTF-16 字符（含自动注入的 `project` 前缀）；**切勿将大段源码或文档复制塞进 prompt**，改用 `mode="task"` + `project` 直接读盘。
- **附件（`attachments`）**：最多 **5 个**、单文件 ≤ **20 MiB**、总计 ≤ **40 MiB**；严格按魔数仅允许 **PNG / JPEG / WebP / GIF / PDF**（代码/文本/压缩包/视频文件不可走 `attachments`；远程 HTTP MCP 不可用本机 `attachments` 与 `output_dir`）。
- **生图输出**：单回复最多 **8 张**（总 PNG 预算 64 MiB，单卡 ≤64 MiB / 8,192px / 24 MP）；`preview` 返回 768px 预览图。
- **生视频输出**：单回复最多 **4 段**（单段 ≤256 MiB）；支持 `10s`/`15s`（H.264 MP4 含同步原生音轨）或 ~3s `gif`，原生 `16:9`/`9:16`；Flow 侧受分辨率（`360p`/`720p`）与 `google_flow_max_credits`（默认 100 点）门禁保护。
- **超时与排队过期**：`timeout`（默认 `600s`，范围 `30–3,600s`）为**无进展/静默超时**，无总时长硬上限（有输出或工具进展即自动续期）；发车受阻（草稿/窗口异常/自愈熔断/暂停等）在队列等待超过 `queue_expire_seconds`（默认 **10 分钟 / 600s**）会直接抛弃并报 `error: queue_expired`；因目录锁/同会话/并发上限/Flow 槽位正常串行等待前方在途任务的排队同样受 `serialized_queue_expire_seconds` 总上限（默认 **30 分钟 / 1800s**）保护，避免极端情况无限堆积。

### 2.4 安全护栏与人机边界（`v4.0.0+`）
- **出站密钥硬拦截**：prompt 含 PEM 私钥或 `gwk_`/`gwt1.` 网关密钥会被直接拒绝（`[SECRET_IN_PROMPT_BLOCKED]`）。
- **附件凭据路径护栏（仅限 `--attach`）**：`.env`（`.env.example`/`.sample`/`.template` 除外）、`.ssh/`、`.git/`、`Library/Keychains/`、`*.pem`/`*.key`/`*.p12`/`*.p8`、`credentials.json`/`auth.json`/`settings.json`/`rules.json`/`queue.sqlite` 拒绝作为本地附件上传读取。
- **Gemini 内嵌授权零二次校验（完全由用户掌控）**：开启「全部自动允许」时，Worker 对所有已匹配的 Gemini 内嵌命令/权限/扩展卡片及本地 MCP 关联弹窗直通放行，不做任何命令正文二次校验（仅保留结构安全边界：绝不点击 macOS 系统弹窗或交互式提问卡片）；关闭时，Worker 既不自动点击也不弹二次审核窗，全部交由用户在 Gemini 客户端内直接处理。
- **零副作用预检（`dry_run=true`）**：多轨批量派单或不确定目录冲突/路由/阻塞状态时，先用 `dry_run=true`（CLI `--dry-run`）预演 `would_route_to`、`would_wait_reason` 与 `draft_sha256`，不写队列、不触碰 UI。
- **急停与物理门禁**：用户双击 `Esc` 立即触发全局急停（`emergency_stop_triggered` 并暂停派单）；若开启 `physical_confirm_gate`，清空非空真实用户草稿须经本机物理鼠标点击确认（MCP/AX 无法绕过）。
- **远程 HTTP MCP 权限**：`readonly` 令牌仅允许只读查询工具，禁止 `submit`/`followup`/`cancel_job`/`clear_blocker`。

---

## 3. 主 Agent 常用编排配方

1. **深度只读调研 / 独立代码评审**：`submit(mode="task", project="<绝对路径>")`，在 prompt 开头写明「本轮只读调查分析，不修改任何文件」，要求按「结论 / 文件与行号证据 / 风险级别 / 最小改动建议」返回。
2. **多轨并行编码（Fan-Out / Fan-In）**：先 `usage_limits(refresh=False)` 确认余量 → 为每轨创建独立 `git worktree` 或 `mkdir -p` 互斥子目录 → 可选 `dry_run=true` 验无 `project_overlap` → 并发派 2–5 轨 `submit(mode="task")`（写清验收命令、允许改动边界、不要擅自 push）→ **立刻挂单条 `watch <id1> <id2> ...`** → 唤醒后主 Agent 独立 `git diff`、跑全套测试并合入主分支。
3. **多模态图/视频生产流水线**：`generate_image` / `generate_video(provider="auto", attachments=[参考图], output_dir="<导出目录>")`（prompt 写清主体与参考图对应关系、时间轴动作 `0s-4s`/`4s-10s`、运镜光线、音频要求或 `NO spoken dialogue and NO background music`、以及 `NO text overlays, NO watermarks`）→ 立刻挂 `watch` → `result_by_id(..., image_mode="preview")` 验图/看原生 **2×2 关键帧预览拼图** → 需微调镜头直接 `followup` → 字幕、版式、精剪交主 Agent 本地脚本完成。
4. **模型与额度省流策略**：未指定时省略 `model` 沿用本机默认（通常 `carbon`）处理高难编码与架构设计；中等复杂度调研或批量子任务可显式选 `neon` 节省 5h 额度；轻量问答/头脑风暴用 `chat` + `hydrogen` 或 `auto`。

---

## 4. 模式判定、目录与媒体参数规范

### 4.1 Chat vs Task

| 场景 / 用户表述 | `mode` | 参数约束 |
| --- | --- | --- |
| 「交给 Gemini Chat 讨论/构思/比较方案/调查公开问题」且无需读本地文件 | `chat` | **禁止传 `folder` 和 `project`**；指定思考档位且模型非 `auto` 时可传 `thinking`（`low`/`medium`/`high`），未指定则省略。 |
| 「交给 Gemini Worker 调查/读代码/写代码/审阅项目」或需访问本地仓 | `task` | **禁止传 `thinking`**（Task 模式无思考档位）。 |

- 用户口头说「交给 Gemini Chat 去调查」但实际需要读取本地代码仓时，自动改用 `mode="task"` 并在回复中简短说明原因。

### 4.2 项目目录规范
- 默认推荐开启 `task.fixed_home`（Gemini 固定关联 `$HOME`，`project` 标记本次工作起点但不缩小关联范围，可按需读取同级项目并遵循对应 `AGENTS.md`）。
- **通用 MCP 客户端（Codex / Antigravity / Claude Code / Cursor 等）**：调 `submit(mode="task")` 时显式传绝对路径给 `project`（无需手动传 `folder`）；仅在明确不需要目录关联时传 `folder=""` 且不传 `project`。
- **DSH（使用配套适配器时）**：省略 `project` 自动注入当前 Session `workingDirectory`；相对路径按 Session 目录解析，绝对路径直接透传。

### 4.3 媒体生成路由与参数（Worker 3.9.0+）
- **默认 `provider="auto"`（Flow 优先 + Gemini 单次回退）**：本机检测到 `google-flow-mcp` 时优先走 Flow（消耗 Flow 月度点数、不占 Gemini 5h/周额度与 15 并发上限，允许 Flow 后台拉起独立 Chrome）；不可用、遇登录/人机校验、超 `max_credits` 或失败时自动单次回退 Gemini App（绝不重复扣点）。支持显式传 `provider="flow"` 或 `"gemini"`；`result_by_id` 返回 `provider` 及可选 `fallback_from` / `fallback_reason`。
- **生图**：`generate_image(prompt=..., aspect_ratio="1:1", attachments=[...], provider="auto", output_dir=..., request_id=...)`（CLI：`GeminiWorker image --aspect-ratio 1:1 --prompt "..."`）；`result_by_id` 用 `image_mode`（`file` / `preview` / `inline` / `none`）检查 `images` 与 `image_error`。
- **生视频**：`generate_video(prompt=..., duration=10|15, aspect_ratio="16:9"|"9:16", format="video"|"gif", provider="auto", attachments=[...], output_dir=..., request_id=...)`（CLI：`GeminiWorker video --duration 10 --aspect-ratio 9:16 --attach ref.png --prompt "..."`）；`result_by_id(job_id=..., image_mode="preview")` 返回 `videos[]`（本机路径、宽高、时长、fps、音轨、SHA-256、`export_path`）与 2×2 关键帧预览拼图。
- 旧任务或媒体缺失时使用只读 `recover_answer(job_id=..., image_mode="file")` 补取，勿重发；缓存随历史清理，需持久化务必传 `output_dir` 或另存。

---

## 5. 标准调用步骤与异常处理铁律

1. **派单 `submit`**：为每次新请求生成唯一 `request_id`（如 `gw-<时间戳>-<短随机串>`）；必要时先 `dry_run=true` 预检。拿到 `job_id` 后若用户要求后台跑则直接回报 `job_id`，否则立刻进入步骤 2。
2. **等待与回收（零 Token 守望优先）**：
   - **长任务立刻挂 `watch_command`**（在 `submit` / `followup` 返回后的**紧接着下一步、开始任何本地工作之前**就后台启动，避免回合提前结束丢唤醒）：
     ```sh
     "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker" watch <job_id_1> [job_id_2 ...]
     ```
     健康运行期间 0 LLM Token；任一任务结束、需要授权/提问或持续阻塞时立即退出并输出紧凑 JSON 唤醒原会话。唤醒后再调 `result_by_id(job_id=..., wait_seconds=0)` 取正文。
   - **短任务即时等待**：`result_by_id(job_id=..., wait_seconds=45)`；轻量查状态与静默秒数（`idle_s`）用 `status(job_id=...)`。
   - **草稿静默排队与 10 分钟自动超时**：`wait_reason` 为 `draft_present` / `busy_or_draft` / `existing_attachment`（且 `client_action: "watch_or_wait"`）时**不要打断用户或调 `clear_blocker`**，继续挂 `watch` 静默等待；草稿发送或清空后自动续跑，若连续超过 `queue_expire_seconds`（默认 **10 分钟**）仍无法发车，任务会自动抛弃并以 `state: "error", error: "queue_expired"` 直接唤醒返回失败。
   - **结构性阻塞短路**：返回 `blocked_reason`（如 `menu_or_dialog_open` / `dialog_or_minimized` / `need_one_gemini_window` / `open_sidebar` / `open_gemini` / `paused` 等）时立即停止等待，汇报 `job_id` 与 `blocked_reason`。**严禁未经用户本轮明确确认调用 `clear_blocker`**；获得确认后调用 `clear_blocker(confirm_clear=True, clear_draft=True, expected_draft_sha256=...)`。
   - **内嵌授权等待**：`awaiting_approval: true`（`watch` `event: "approval_required"`）时立刻汇报用户在 Gemini 客户端中直接点击确认（或由用户在设置中开启「全部自动允许（直通放行）」），Worker 不会弹出二次审核窗，确认后继续 `watch`。
   - **交互式多选提问卡片**：`awaiting_question: true`（`watch` `event: "question_required"`）不会阻塞其他并发任务且绝不自动盲选；明确的技术/战术问题可直接调 `answer_question(job_id=..., choice=<1..N> | text=... | dismiss=true, expected_question_sha256=...)` 远程代答，涉及业务取舍或破坏性操作先问用户。
3. **同会话追问 `followup`**：围绕已完成任务续聊/改镜头时调 `followup(job_id=<已完成 job_id>, prompt=..., request_id=...)`，沿用原会话、模式、模型与目录上下文。
4. **查询与审计**：查 5h/周额度用 `usage_limits(refresh=False)`（即时重采传 `refresh=True`）；找回历史 `job_id` 或错误分布用只读 `list_jobs(limit=20, state=...)`。
5. **异常处理铁律**：
   - **严禁重发 `unconfirmed` 任务**：先调只读 `recover_answer(job_id=...)`（默认 `allow_switch=True`，仅只读复制绝不发送）；仍无法确认再交用户人工核查。
   - **谨慎取消 `cancel_job`**：仅在用户要求或任务确认失控时调用；运行中取消会标记 `cancel_requested: true` 并尝试点击停止；仅在人工确认 Gemini 已停止且无法触达会话时传 `force=True`（或 `GeminiWorker cancel <job_id> --force`）强制清理僵尸记录释放目录锁；**取消不回滚已改动文件**。
   - **汇报口径**：清晰区分 **Gemini 的产出** 与 **主 Agent 的独立复核结论及下一步动作**。
