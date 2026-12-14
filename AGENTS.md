# AGENTS

本仓是独立的开源项目 `gemini-worker-mcp`（**macOS 专用**），提供官方 Gemini macOS 桌面客户端的本地菜单栏队列调度器、辅助功能（Accessibility）执行器与 `gemini_worker` stdio MCP 服务。

## 1. Git 与交付约定

1. 默认分支为 `main`，公开仓库为 `ginhoor/gemini-worker-mcp`；功能与修复开发使用独立任务分支，通过原子提交与 PR 合入 `main` 并清理已合并分支。
2. 每次提交前检查 `git status --short --branch` 与 `git diff --cached`，按精确路径暂存；严禁提交任何本机私钥、API Key、真实用户路径、内网主机名、运行态数据库（`*.sqlite`）、`settings.json` 或构建产物（`dist/`）。
3. 公开仓隐私红线：源码、测试、脚本与文档中不得写入个人用户名路径、私有项目名、内网地址或真实会话正文。

## 2. 运行与安全边界

1. 仓外运行与配置隔离：
   - 运行态配置、队列与审批规则统一保存在 `~/Library/Application Support/Gemini Worker/`（`settings.json`、`queue.sqlite`、`ready.json`、`usage.json`、`rules.json`、`last-run.log`；旧版 `Gemini Desktop Worker` / `Gemini AX` 升级时自动迁移）。
   - 部署运行副本默认放在 `~/.local/share/gemini-worker-mcp/current`（可通过 `GEMINI_WORKER_DEPLOY_ROOT` 覆盖）。
2. 安装 `/Applications/Gemini Worker.app` 前必须核对签名并确认队列无 `starting`/`sending`/`running` 在途任务（由 `scripts/install-app.sh` 强制校验）；停止旧进程仅按精确可执行路径匹配，禁止 `killall` 或模糊匹配。
3. 未经用户明确确认禁止自动触发 `clear_blocker` 清空用户草稿；`unconfirmed` 任务禁止自动重发，仅允许只读 `recover_answer`。

## 3. 本地验证

```sh
sh -n scripts/build.sh scripts/deploy.sh scripts/install-app.sh scripts/install-release.sh scripts/package-release.sh
bash scripts/build.sh --check-only
node --test adapters/dsh/test_dsh_project.mjs
uv run --with pytest pytest -q tests/test_queue_offline.py
```

使用部署好的独立 venv 运行完整 Python + stdio MCP 回归：

```sh
"$HOME/.local/share/gemini-worker-mcp/venv/bin/python" -B -m unittest discover -s tests -p 'test_worker.py' -v
```
