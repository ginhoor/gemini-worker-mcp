import AppKit
import ApplicationServices
import Foundation

enum WorkerDoctor {
  static func detectCodesignMode(for bundlePath: String) -> String {
    guard FileManager.default.fileExists(atPath: bundlePath) else { return "not_installed" }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    proc.arguments = ["-dvv", bundlePath]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe
    do {
      try proc.run()
      proc.waitUntilExit()
    } catch {
      return "unknown"
    }
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    if proc.terminationStatus != 0 { return "unsigned" }
    if output.contains("Signature=adhoc") { return "ad-hoc" }
    if output.contains("Authority=Developer ID Application:") { return "developer-id" }
    if output.contains("Authority=") { return "local-cert" }
    return "signed"
  }

  static func redactedAXNodeSummary(_ element: AX, depth: Int, maxDepth: Int, budget: inout Int)
    -> [String: Any]
  {
    budget -= 1
    var out: [String: Any] = ["role": element.role]
    let id = element.id
    if !id.isEmpty { out["id"] = id }
    let kids = element.children
    out["child_count"] = kids.count
    if depth < maxDepth && budget > 0 && !kids.isEmpty {
      var childSummaries: [[String: Any]] = []
      for child in kids.prefix(16) {
        if budget <= 0 { break }
        childSummaries.append(
          redactedAXNodeSummary(child, depth: depth + 1, maxDepth: maxDepth, budget: &budget))
      }
      out["children"] = childSummaries
    }
    return out
  }

  static func run(client: WorkerClient, includeAX: Bool = false) -> [String: Any] {
    let fm = FileManager.default
    let osVer = ProcessInfo.processInfo.operatingSystemVersionString
    #if arch(arm64)
      let arch = "arm64"
    #elseif arch(x86_64)
      let arch = "x86_64"
    #else
      let arch = "unknown"
    #endif

    let bundleURL = WorkerPaths.currentAppBundleURL
    let codesignMode = detectCodesignMode(for: bundleURL.path)
    let trusted = AXIsProcessTrusted()
    let online = client.isOnline()

    var checks: [[String: Any]] = []
    func addCheck(_ id: String, _ status: String, _ detail: String) {
      checks.append(["id": id, "status": status, "detail": detail])
    }

    addCheck(
      "accessibility",
      trusted ? "ok" : "fail",
      trusted
        ? L("已授予辅助功能权限。", "Accessibility permission granted.")
        : L(
          "未授予辅助功能权限，请前往 系统设置 → 隐私与安全性 → 辅助功能 勾选 Gemini Worker。",
          "Accessibility permission missing. Enable Gemini Worker in System Settings → Privacy & Security → Accessibility."
        )
    )

    addCheck(
      "codesign",
      codesignMode == "ad-hoc" ? "warn" : (codesignMode == "unsigned" ? "fail" : "ok"),
      codesignMode == "ad-hoc"
        ? L(
          "当前为 ad-hoc 签名：每次升级 App 后需在系统设置中重新勾选辅助功能权限。",
          "Ad-hoc signed: macOS requires re-enabling Accessibility after each upgrade. Consider a local self-signed certificate."
        )
        : "codesign=\(codesignMode)"
    )

    var configValid = false
    var configErr: String? = nil
    var configuredLang = AppLanguage.auto
    do {
      let prefs = try Preferences.load(client.configURL)
      configValid = true
      configuredLang = prefs.language
      addCheck(
        "config",
        "ok",
        "max_running=\(prefs.maxRunning), fixed_home=\(prefs.fixedHome), queue_expire_s=\(prefs.queueExpireSeconds), serialized_queue_expire_s=\(prefs.serializedQueueExpireSeconds)"
      )
    } catch let e as Problem {
      configErr = e.message
      addCheck("config", "fail", e.message)
    } catch {
      configErr = error.localizedDescription
      addCheck("config", "fail", error.localizedDescription)
    }

    addCheck(
      "runner",
      online ? "ok" : "warn",
      online
        ? L("菜单栏调度进程运行中。", "Menu-bar runner process is online.")
        : L("菜单栏调度进程未运行。", "Menu-bar runner process is offline.")
    )

    let dbURL = client.dataDir.appendingPathComponent("queue.sqlite")
    var queueInfo: [String: Any] = ["exists": fm.fileExists(atPath: dbURL.path), "path": dbURL.path]
    if let stats = try? client.history(limit: 1, state: nil, statsOnly: true) {
      queueInfo["size_bytes"] = stats["db_size_bytes"] ?? 0
      queueInfo["journal_mode"] = stats["journal_mode"] ?? "unknown"
      queueInfo["wal_mode"] = stats["wal_mode"] ?? false
      queueInfo["total_jobs"] = stats["total_jobs"] ?? 0
      queueInfo["by_state"] = stats["by_state"] ?? [String: Int]()
      addCheck(
        "queue_db",
        (stats["wal_mode"] as? Bool) == true ? "ok" : "warn",
        "jobs=\(stats["total_jobs"] ?? 0), journal=\(stats["journal_mode"] ?? "unknown")"
      )
    }

    let runningGemini = NSRunningApplication.runningApplications(
      withBundleIdentifier: geminiBundleID)
    var geminiInfo: [String: Any] = [
      "bundle_id": geminiBundleID,
      "running": !runningGemini.isEmpty,
      "process_count": runningGemini.count,
    ]
    if let first = runningGemini.first {
      geminiInfo["pid"] = first.processIdentifier
      if let bURL = first.bundleURL,
        let infoPlist = Bundle(url: bURL)?.infoDictionary
      {
        geminiInfo["bundle_version"] =
          infoPlist["CFBundleShortVersionString"] as? String ?? "unknown"
      }
      if let rss = processResidentMemoryMB(pid: first.processIdentifier) {
        geminiInfo["rss_mb"] = rss
      }
      if trusted {
        let appAX = AXUIElementCreateApplication(first.processIdentifier)
        AXUIElementSetMessagingTimeout(appAX, 1.5)
        let allWindows = (ax(appAX, "AXWindows") as? [AX]) ?? []
        let mainWindows = geminiMainWindows(appAX)
        geminiInfo["window_count"] = allWindows.count
        geminiInfo["main_window_count"] = mainWindows.count
        geminiInfo["settings_window_open"] = allWindows.count > mainWindows.count
        if mainWindows.count == 1 {
          do {
            let screen = try Screen(appAX)
            geminiInfo["screen_ready"] = true
            geminiInfo["screen_mode"] = screen.mode ?? "conversation"
            geminiInfo["screen_model"] = modelName(screen.selector?.label ?? "") ?? "unknown"
            geminiInfo["sidebar_conversation_count"] = screen.sidebarRowCount
            geminiInfo["sidebar_visible_conversation_count"] = screen.visibleConversationCount
            addCheck("gemini_window", "ok", "1 main window ready, mode=\(screen.mode ?? "conversation")")
          } catch let e as Problem {
            geminiInfo["screen_ready"] = false
            geminiInfo["screen_issue"] = e.message
            addCheck("gemini_window", "warn", e.message)
          } catch {
            geminiInfo["screen_ready"] = false
          }
        } else {
          addCheck(
            "gemini_window",
            "warn",
            L(
              "检测到 \(mainWindows.count) 个 Gemini 主窗口（要求恰好 1 个展开的主窗口）。",
              "Found \(mainWindows.count) Gemini main window(s); exactly 1 unfolded main window is required."
            )
          )
        }
        if includeAX {
          var axSummaries: [[String: Any]] = []
          for w in mainWindows.prefix(2) {
            var budget = 80
            axSummaries.append(redactedAXNodeSummary(w, depth: 0, maxDepth: 4, budget: &budget))
          }
          geminiInfo["redacted_ax_windows"] = axSummaries
        }
      }
    } else {
      addCheck(
        "gemini_app",
        "warn",
        L("官方 Gemini.app 当前未运行。", "Official Gemini.app is not currently running.")
      )
    }

    let cliLink = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/gemini-worker")
    let cliTarget = try? fm.destinationOfSymbolicLink(atPath: cliLink.path)
    let shellWrapper = ClientIntegration.resolvedHomeDirectory()
      .appendingPathComponent(".local/bin/gemini-worker-shell-mcp")
    let cliInfo: [String: Any] = [
      "path": cliLink.path,
      "installed": fm.fileExists(atPath: cliLink.path),
      "target": cliTarget ?? NSNull(),
      "shell_mcp_wrapper_path": shellWrapper.path,
      "shell_mcp_wrapper_installed": fm.isExecutableFile(atPath: shellWrapper.path),
    ]

    let cachedUpdate = UpdateChecker.loadCached(inDataDir: client.dataDir)?.dictionary(
      currentVersion: client.clientVersion, source: "cache", lang: configuredLang)
    if let upd = cachedUpdate, (upd["update_available"] as? Bool) == true,
      let latest = upd["latest_version"] as? String
    {
      addCheck(
        "update", "info",
        L(
          "发现新版本 v\(latest)（当前 v\(client.clientVersion)）",
          "Update available: v\(latest) (current v\(client.clientVersion))",
          lang: configuredLang))
    }

    let connectStatus = ClientIntegration.inspectStatus(dataDir: client.dataDir)
    let driftedClients = (connectStatus["drifted_clients"] as? [String]) ?? []
    let configOverrides = (connectStatus["overrides"] as? [[String: Any]]) ?? []
    if !driftedClients.isEmpty || !configOverrides.isEmpty {
      var notes: [String] = []
      if !driftedClients.isEmpty {
        notes.append("drifted=\(driftedClients.joined(separator: ","))")
      }
      if !configOverrides.isEmpty {
        notes.append("overrides=\(configOverrides.count)")
      }
      addCheck("client_connect", "warn", notes.joined(separator: "; "))
    }

    let readySnap = client.runnerSnapshot()
    let selfHealInfo = readySnap?["self_heal"] as? [String: Any]
    let incidentURL = client.dataDir.appendingPathComponent("self-heal-incident.json")
    let hasIncidentFile = fm.fileExists(atPath: incidentURL.path)
    if let sh = selfHealInfo {
      let circuitOpen = (sh["circuit_open"] as? Bool) == true
      let livenessStalled = (sh["liveness_stalled_s"] as? Int ?? 0) > 0
      let shStatus = sh["status"] as? String ?? "healthy"
      if circuitOpen || livenessStalled {
        let reason =
          (sh["circuit_reason"] as? String)
          ?? (livenessStalled ? "serial_queue_stalled(\(sh["liveness_stalled_s"] ?? 0)s)" : shStatus)
        addCheck("self_heal", "warn", "status=\(shStatus), reason=\(reason)")
      } else {
        addCheck(
          "self_heal", "ok",
          "status=\(shStatus), l3_restarts_1h=\(sh["l3_restarts_1h"] ?? 0)/\(sh["l3_max_restarts_1h"] ?? 2)"
        )
      }
    } else if hasIncidentFile {
      addCheck("self_heal", "warn", "incident_file=\(incidentURL.path)")
    }

    let loadedPrefs = try? Preferences.load(client.configURL)
    let flowCfg = loadedPrefs?.googleFlowConfig ?? GoogleFlowConfig()
    let flowSpec = GoogleFlowDiscovery.resolveServer(config: flowCfg)
    let doubleEscEnabled = loadedPrefs?.doubleEscKillSwitch ?? Preferences.defaultDoubleEscKillSwitch
    let physicalGateEnabled = loadedPrefs?.physicalConfirmGate ?? Preferences.defaultPhysicalConfirmGate
    addCheck(
      "security_guardrails",
      "ok",
      "double_esc_kill_switch=\(doubleEscEnabled), physical_confirm_gate=\(physicalGateEnabled), secret_redaction=enabled, observation_anchoring=enabled"
    )
    var googleFlowInfo: [String: Any] = [
      "enabled": flowCfg.enabled,
      "available": flowSpec != nil,
      "video_resolution": flowCfg.videoResolution,
      "max_credits": flowCfg.maxCredits,
    ]
    if let flowSpec {
      googleFlowInfo["source"] = flowSpec.source
      googleFlowInfo["command"] = flowSpec.command
      addCheck(
        "google_flow",
        "ok",
        flowCfg.enabled
          ? "enabled=true, source=\(flowSpec.source), res=\(flowCfg.videoResolution), max_credits=\(flowCfg.maxCredits)"
          : "installed (source=\(flowSpec.source)) but disabled in settings"
      )
    } else {
      addCheck(
        "google_flow",
        "info",
        L(
          "未检测到本机 google-flow-mcp；图片与视频任务将直接使用 Gemini App 额度。",
          "Local google-flow-mcp not detected; image/video jobs will route directly to Gemini App.",
          lang: configuredLang
        )
      )
    }

    let shellMCPCfg = loadedPrefs?.shellMCP ?? ShellMCPConfig()
    let shellRootsCount = shellMCPCfg.allowedRoots.count
    var missingShellRootsCount = 0
    for root in shellMCPCfg.allowedRoots {
      guard let canonical = ShellMCPPolicy.canonicalizeRoot(root) else {
        missingShellRootsCount += 1
        continue
      }
      var isDir: ObjCBool = false
      if !fm.fileExists(atPath: canonical, isDirectory: &isDir) || !isDir.boolValue {
        missingShellRootsCount += 1
      }
    }
    let rgAvailable = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg"].contains {
      fm.isExecutableFile(atPath: $0)
    }
    let shellLogDir = client.dataDir.appendingPathComponent("shell-logs", isDirectory: true)
    let shellLogDirExists = fm.fileExists(atPath: shellLogDir.path)
    var shellLogDirMode: String? = nil
    var shellLogDirSecure: Bool? = nil
    if shellLogDirExists,
      let attrs = try? fm.attributesOfItem(atPath: shellLogDir.path),
      let perms = attrs[.posixPermissions] as? NSNumber
    {
      let mode = perms.intValue & 0o777
      shellLogDirMode = String(format: "%04o", mode)
      shellLogDirSecure = (mode == 0o700)
    }
    var shellConfigValid = true
    var shellConfigError: String? = nil
    do {
      try shellMCPCfg.validate()
    } catch let e as Problem {
      shellConfigValid = false
      shellConfigError = e.message
    } catch {
      shellConfigValid = false
      shellConfigError = error.localizedDescription
    }
    let shellCheckStatus: String
    if !shellMCPCfg.enabled {
      shellCheckStatus = shellConfigValid ? "info" : "warn"
    } else if !shellConfigValid || shellRootsCount == 0 || missingShellRootsCount > 0 || shellLogDirSecure == false {
      shellCheckStatus = "warn"
    } else {
      shellCheckStatus = "ok"
    }
    addCheck(
      "shell_mcp",
      shellCheckStatus,
      "enabled=\(shellMCPCfg.enabled), config_valid=\(shellConfigValid), allowed_roots_count=\(shellRootsCount), missing_roots=\(missingShellRootsCount), rg_available=\(rgAvailable), log_dir_exists=\(shellLogDirExists)"
        + (shellLogDirMode.map { ", log_dir_mode=\($0)" } ?? "")
        + (shellConfigError.map { ", config_error=\($0)" } ?? "")
    )
    var shellMCPInfo: [String: Any] = [
      "enabled": shellMCPCfg.enabled,
      "config_valid": shellConfigValid,
      "allowed_roots_count": shellRootsCount,
      "missing_allowed_roots_count": missingShellRootsCount,
      "rg_available": rgAvailable,
      "log_dir_exists": shellLogDirExists,
    ]
    if let shellConfigError {
      shellMCPInfo["config_error"] = shellConfigError
    }
    if let shellLogDirMode {
      shellMCPInfo["log_dir_mode"] = shellLogDirMode
    }
    if let shellLogDirSecure {
      shellMCPInfo["log_dir_secure"] = shellLogDirSecure
    }

    addCheck(
      "gemini_hygiene",
      "info",
      L(
        "建议保持 Gemini 历史记录（Gemini Apps Activity）开启以防显式模型静默回退到 Auto；并行多工作区编码时建议关闭 Gemini 记忆/个性化智能服务以防跨会话串台。",
        "Keep Gemini History (Apps Activity) ON so explicit models do not silently fall back to Auto; disable Gemini Memory / Personal Intelligence during concurrent coding tasks to avoid cross-conversation bleed.",
        lang: configuredLang
      )
    )

    var report: [String: Any] = [
      "app_version": client.clientVersion,
      "macos_version": osVer,
      "arch": arch,
      "locale": Locale.preferredLanguages.first ?? "en",
      "configured_language": configuredLang.rawValue,
      "resolved_language": configuredLang.resolved.rawValue,
      "bundle_path": bundleURL.path,
      "bundle_id": resolvedBundleIdentifier,
      "codesign_mode": codesignMode,
      "accessibility_trusted": trusted,
      "runner_online": online,
      "data_dir": client.dataDir.path,
      "config_path": client.configURL.path,
      "config_valid": configValid,
      "config_error": configErr ?? NSNull(),
      "mcp_tools": ["generate_image": client.mcpGenerateImageEnabled()],
      "model_aliases": builtInModelAliases,
      "connect_status": connectStatus,
      "log_file": WorkerLogger.logFile.path,
      "queue_db": queueInfo,
      "gemini_app": geminiInfo,
      "cli_symlink": cliInfo,
      "google_flow": googleFlowInfo,
      "shell_mcp": shellMCPInfo,
      "security_guardrails": [
        "double_esc_kill_switch": doubleEscEnabled,
        "physical_confirm_gate": physicalGateEnabled,
        "secret_redaction": true,
        "observation_anchoring": true,
      ],
      "self_heal": selfHealInfo ?? NSNull(),
      "self_heal_incident_file": hasIncidentFile ? incidentURL.path : NSNull(),
      "update": cachedUpdate ?? NSNull(),
      "checks": checks,
    ]
    if let ready = readySnap,
      let drift = UpdateChecker.detectLocalVersionDrift(
        clientVersion: client.clientVersion,
        daemonVersion: ready["version"] as? String,
        lang: configuredLang
      )
    {
      for (k, v) in drift { report[k] = v }
    }
    return report
  }
}
