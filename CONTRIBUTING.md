# Contributing to Gemini Worker MCP

Thank you for your interest in contributing!

## Development Setup (macOS 14+)

Only **Xcode Command Line Tools** (Swift 5.10+) are required to build and test the Swift app; Node.js and Python 3 are used only for the optional DSH adapter and end-to-end integration tests.

```sh
git clone https://github.com/ginhoor/gemini-worker-mcp.git
cd gemini-worker-mcp
```

Because the repository includes a standard [`Package.swift`](Package.swift), you can open it directly in **Xcode** or **VS Code / Cursor** (with the Swift / SourceKit-LSP extension) for full autocomplete, jump-to-definition, and test execution.

## Repository Layout

- `App/` — `GeminiWorkerCore` Swift library (Accessibility automation, SQLite `QueueStore`, `DesktopQueue`, `WorkerClient`, `MCPServer`, SwiftUI `Settings`, `L10n`, `Doctor`, approval rules)
- `Entry/main.swift` — Thin executable entrypoint (`GeminiWorker`)
- `tests/GeminiWorkerTests/` — SwiftPM XCTest unit tests
- `tests/test_worker.py` — End-to-end CLI & stdio MCP integration tests against the compiled `.app` bundle
- `adapters/dsh/` — Optional DSH Cordis adapter and Node.js unit tests
- `skills/gemini-worker/SKILL.md` — Bundled shared Agent skill
- `scripts/` — Build (`build.sh`), install (`install-app.sh`), and release packaging (`package-release.sh`) scripts
- `VERSION` — Single source of truth for the release version (must match `workerAppVersion` in `App/L10n.swift`)

## Local Verification Checklist

Before opening a pull request, run all checks:

```sh
sh -n scripts/build.sh scripts/install-app.sh scripts/package-release.sh
swift test -Xswiftc -warnings-as-errors
bash scripts/build.sh --check-only --universal
node --test adapters/dsh/test_dsh_project.mjs
python3 -B -m unittest discover -s tests -p 'test_worker.py' -v
```

## Privacy & Safety Guidelines

- Never commit personal usernames/paths, API keys, `.sqlite` files, `settings.json`, `dist/`, or private conversation transcripts.
- Any change touching Accessibility clicks or approval automation must preserve strict safety invariants: never auto-resend `unconfirmed` jobs, never auto-click macOS permission sheets, and keep high-risk local script execution opt-in.
- Keep `VERSION` and `workerAppVersion` in `App/L10n.swift` synchronized when bumping versions.
