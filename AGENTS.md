# AGENTS

本仓是独立的开源项目 `gemini-worker-mcp`（**macOS 专用 · 纯原生单 App，零 Python 依赖**），提供官方 Gemini macOS 桌面客户端的本地菜单栏队列调度器、辅助功能（Accessibility）执行器、CLI 与内置 `gemini_worker` stdio MCP 服务。

## 1. Git 与交付约定

1. 默认分支为 `main`，公开仓库为 `ginhoor/gemini-worker-mcp`；功能与修复开发使用独立任务分支，通过原子提交与 PR 合入 `main` 并清理已合并分支。
2. 每次提交前检查 `git status --short --branch` 与 `git diff --cached`，按精确路径暂存；严禁提交任何本机私钥、API Key、真实用户路径、内网主机名、运行态数据库（`*.sqlite`）、`settings.json` 或构建产物（`dist/`）。
3. 公开仓隐私红线：源码、测试、脚本与文档中不得写入个人用户名路径、私有项目名、内网地址或真实会话正文。

## 2. 运行与安全边界

1. 仓外运行与配置隔离：
   - 运行态配置、队列与审批规则统一保存在 `~/Library/Application Support/Gemini Worker/`（`settings.json`、`queue.sqlite`、`ready.json`、`usage.json`、`rules.json`、`last-run.log`；旧版 `Gemini Desktop Worker` 升级时自动迁移）。
   - 应用本体安装于 `/Applications/Gemini Worker.app`，内置菜单栏 App、CLI、`mcp` 子命令、共享 `SKILL.md` 与 DSH 适配器。
2. 安装 `/Applications/Gemini Worker.app` 前必须核对签名并由 `scripts/install-app.sh` 校验在途任务（默认要求 `starting`/`sending`/`running` 均为 0；同证书同 Bundle ID 升级可传 `--hot-upgrade`，严格要求 `starting`/`sending` 为 0 并校验签名一致，允许 `running` 任务由新进程无缝续接）；停止旧进程仅匹配菜单栏主进程（精确 `GeminiWorker` 或 `GeminiWorker --settings`），绝不误杀 `mcp` / `watch` 子进程，禁止 `killall` 或模糊匹配。
3. 未经用户明确确认禁止自动触发 `clear_blocker` 清空用户草稿；`unconfirmed` 任务禁止自动重发，仅允许只读 `recover_answer`。

## 3. 本地验证与本地发版（不使用 GitHub Actions workflow）

本项目已禁用 GitHub Actions 云端 `CI` / `Release` workflow，全部验证、打包与发布均在 macOS 本机闭环执行：

```sh
sh -n scripts/build.sh scripts/install-app.sh scripts/package-release.sh
bash -n deploy/gateway-ctl.sh
plutil -lint deploy/io.github.ginhoor.gemini-worker-gateway.plist.template
swift test -Xswiftc -warnings-as-errors
(cd gateway && go vet ./... && go test -race -count=1 ./...)
bash scripts/build.sh --check-only --universal
node --test adapters/dsh/test_dsh_project.mjs
python3 -B -m unittest discover -s tests -p 'test_worker.py' -v
```

发版（合入 `main` 且本机验证全绿后，将产物打到仓外临时目录并直传 Release）：

```sh
OUT=$(mktemp -d)
bash scripts/package-release.sh --version "v$(cat VERSION)" --ad-hoc --universal --out "$OUT"
git tag -a "v$(cat VERSION)" -m "v$(cat VERSION)" && git push origin "v$(cat VERSION)"
gh release create "v$(cat VERSION)" \
  "$OUT/Gemini-Worker-v$(cat VERSION)-macos.zip" \
  "$OUT/gemini-worker-gateway-v$(cat VERSION)-macos.zip" \
  "$OUT/SHA256SUMS.txt" \
  --title "Gemini Worker v$(cat VERSION)" \
  --generate-notes
```
