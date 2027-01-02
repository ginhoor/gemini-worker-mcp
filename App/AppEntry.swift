import AppKit
import ApplicationServices

public func runGeminiWorkerMain() -> Never {
  let arguments = Array(CommandLine.arguments.dropFirst())
  if (arguments.isEmpty || arguments == ["--settings"]) && Bundle.main.bundleIdentifier != nil {
    umask(0o077)
    WorkerPaths.migrateLegacyStorageIfNeeded()
    WorkerPaths.ensureDefaultSettingsIfNeeded()
    guard DesktopQueue.takeOwnership() else { exit(73) }
    let app = NSApplication.shared
    let menu = GeminiMenu()
    app.setActivationPolicy(.accessory)
    app.delegate = menu
    withExtendedLifetime(menu) { app.run() }
    exit(0)
  }

  switch arguments {
  case ["--help"], ["-h"]:
    print(
      """
      Gemini Worker \(workerAppVersion) — macOS Menu-Bar Scheduler, CLI & stdio MCP Server
      Usage:
        GeminiWorker [--settings]                  Run menu-bar app (inside Gemini Worker.app)
        GeminiWorker mcp                           Start stdio MCP server (gemini_worker + SEP-1865 panel)
        GeminiWorker shell-mcp                     Start opt-in local shell-mcp stdio server (off by default)
        GeminiWorker mcp-http <init|token|revoke|serve|serve-ts|funnel>
                                                   Optional opt-in hardened remote HTTP MCP (off by default)
        GeminiWorker api-gateway [serve] [--host 127.0.0.1|::1] [--port 18489]
                                                   [Deprecated Phase 1 fallback; use gateway/ for P2] Loopback-only HTTP API (off by default)
        GeminiWorker api-key <create|list|revoke>  Issue, list, or revoke digested HTTP API keys
        GeminiWorker health                        Check worker health, queue and usage
        GeminiWorker doctor [--ax]                 Run diagnostics (optional redacted AX tree)
        GeminiWorker submit [--mode chat|task] [--model ...] [--project DIR] [--dry-run] [--attach FILE]... [--prompt TEXT]
        GeminiWorker image [--aspect-ratio 1:1] [--provider auto|flow|gemini] [--dry-run] [--output-dir DIR] [--attach FILE]... [--prompt TEXT]
        GeminiWorker video [--duration 10|15] [--aspect-ratio 16:9|9:16] [--format video|gif] [--provider auto|flow|gemini] [--dry-run] [--output-dir DIR] [--attach FILE]... [--prompt TEXT]
        GeminiWorker followup <job_id> [--dry-run] [--attach FILE]... [--prompt TEXT]
        GeminiWorker answer <job_id> (--choice <1..N> | --text TEXT | --dismiss) [--expected-question-sha256 HASH]
        GeminiWorker status <job_id>
        GeminiWorker result <job_id> [--wait N] [--schema PATH|JSON]
        GeminiWorker validate-schema --schema PATH|JSON [--input PATH]
        GeminiWorker watch [job_ids...] [--all-active] [--poll SEC] [--max-wait SEC] [--idle-alert SEC]
        GeminiWorker recover <job_id> [--current-only]
        GeminiWorker cancel <job_id> [--force]
        GeminiWorker clear-blocker --confirm [--keep-draft] [--cancel-queued] [--expected-draft-sha256 HASH]
        GeminiWorker usage [--refresh]
        GeminiWorker check-update [--cached]       Check GitHub Releases for newer versions (read-only)
        GeminiWorker history [--limit N] [--state STATE] [--stats]
        GeminiWorker conversations [--stale-hours N] [--limit N]
                                                   Audit Worker-created Gemini conversations
        GeminiWorker prune [--days N] [--keep N] [--dry-run] [--vacuum]
        GeminiWorker connect <agy|codex|claude|cursor|opencode|openclaw|pi|dsh|status> [--write|--remove]
                                                   Print, verify, or atomically write/remove client MCP config
        GeminiWorker install-plugin [--target antigravity|claude|codex|dsh|all] [--uninstall]
                                                   Install quota-saving relay plugin (Antigravity, Claude Code, Codex, DSH)
        GeminiWorker relay-state <get|set|off|list> [--session KEY] [...]
        GeminiWorker relay-hook [--harness antigravity|claude|codex|dsh]
                                                   Native PreInvocation / UserPromptSubmit / DSH relay hook
        GeminiWorker sync-skills [--target DIR]    Copy bundled SKILL.md to local agent skill dirs
        GeminiWorker install-cli                   Symlink ~/.local/bin/gemini-worker + install gemini-worker-shell-mcp
        GeminiWorker serve                         Ensure menu-bar app is running
        GeminiWorker --check | --version | --help
      """)
    exit(0)
  case ["--version"], ["-v"]:
    print(resolvedAppVersion)
    exit(0)
  case ["--check"]:
    do {
      try runLightweightSelfCheck()
      print("Gemini Worker \(workerAppVersion) self-check passed.")
      exit(0)
    } catch let e as Problem {
      fputs("Self-check failed: \(e.message)\n", stderr)
      exit(1)
    } catch {
      fputs("Self-check failed: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  default:
    umask(0o077)
    signal(SIGINT) { _ in _exit(130) }
    do {
      let code = try runWorkerCLI(arguments)
      exit(code)
    } catch let e as CLIUsageError {
      fputs("Usage error: \(e.message)\n", stderr)
      exit(2)
    } catch let e as Problem {
      fputs("Error: \(e.message)\n", stderr)
      exit(1)
    } catch {
      fputs("Error: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }
}

/// Fast release-binary smoke check (comprehensive unit tests live in tests/GeminiWorkerTests).
private func runLightweightSelfCheck() throws {
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent("gemini-worker-smoke-\(UUID().uuidString)")
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }

  let cfg = dir.appendingPathComponent("settings.json")
  WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
  let prefs = try Preferences.load(cfg)
  try require(prefs.maxRunning == Preferences.defaultMaxRunning, "default_max_running")

  let store = try QueueStore(inDataDir: dir)
  try require(store.currentJournalMode() == "wal", "wal_mode_required")

  let server = MCPServer(client: WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false))
  let listResp = server.handleRequest(id: 1, method: "tools/list", params: [:])
  let tools = (listResp["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
  try require(
    tools.count == 14
      && tools.contains { $0["name"] as? String == "generate_image" }
      && tools.contains { $0["name"] as? String == "generate_video" }
      && tools.contains { $0["name"] as? String == "answer_question" }
      && tools.contains { $0["name"] as? String == "worker_ui_action" },
    "expected_14_mcp_tools_including_generate_image_generate_video_answer_question_and_worker_ui_action")
  let resResp = server.handleRequest(id: 2, method: "resources/list", params: [:])
  let resources = (resResp["result"] as? [String: Any])?["resources"] as? [[String: Any]] ?? []
  try require(
    resources.contains { ($0["uri"] as? String) == MCPAppUI.panelURI },
    "expected_mcp_app_panel_resource")

  let shellServer = ShellMCPServer(configURL: cfg, dataDir: dir)
  let shellListResp = shellServer.handleRequest(id: 3, method: "tools/list", params: [:])
  let shellTools = (shellListResp["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
  let shellToolNames = Set(shellTools.compactMap { $0["name"] as? String })
  try require(
    shellTools.count == 5
      && shellToolNames == ["host_exec", "read_log", "read_files", "edit_file", "rg_search"],
    "expected_5_shell_mcp_tools")

  let smokeClient = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
  let minted = try APIKeyStore.createKey(in: dir, keyID: "smoke01", label: "smoke")
  let reg = try APIKeyStore.loadRegistry(in: dir)
  if case .success(let rec) = APIKeyStore.authenticate(
    bearerToken: minted.apiKey, registry: reg, clientIP: "127.0.0.1"
  ) {
    try require(rec.key_id == "smoke01", "api_key_smoke_id")
  } else {
    throw Problem("api_key_smoke_auth_failed")
  }
  var badOpts = APIGatewayOptions()
  badOpts.host = "0.0.0.0"
  if (try? APIGatewayHTTPServer(client: smokeClient, options: badOpts)) != nil {
    throw Problem("api_gateway_must_reject_non_loopback")
  }
}
