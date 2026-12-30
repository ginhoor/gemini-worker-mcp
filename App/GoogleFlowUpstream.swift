import Darwin
import Foundation

// MARK: - Google Flow UDS HTTP IPC v1 + Legacy Stdio MCP Upstream Federation (Flow-First Media Routing + Gemini App Fallback)

struct GoogleFlowConfig: Equatable {
  var enabled: Bool = Preferences.defaultGoogleFlowEnabled
  var command: String = ""
  var videoResolution: String = Preferences.defaultGoogleFlowVideoResolution
  var maxCredits: Int = Preferences.defaultGoogleFlowMaxCredits
}

struct GoogleFlowServerSpec: Equatable {
  let command: String
  let args: [String]
  let env: [String: String]
  let source: String
}

enum GoogleFlowDiscovery {
  static let supportedImageAspectRatios: Set<String> = [
    "1:1", "16:9", "9:16", "4:3", "3:4", "3:2", "2:3", "4:5", "5:4",
    "21:9", "4:1", "8:1", "1:4", "1:8",
  ]

  static let supportedVideoAspectRatios: Set<String> = ["16:9", "9:16"]

  static func defaultMCPConfigPaths(homeDir: String) -> [String] {
    [
      "\(homeDir)/.gemini/config/mcp_config.json",
      "\(homeDir)/.claude.json",
      "\(homeDir)/.cursor/mcp.json",
      "\(homeDir)/.config/opencode/opencode.json",
    ]
  }

  /// Discover a local `google-flow-mcp` stdio server without hardcoding any personal paths.
  /// Resolution priority:
  ///   1. Explicit `settings.json` `google_flow_command`
  ///   2. Environment variable `GEMINI_WORKER_GOOGLE_FLOW_BIN`
  ///   3. `~/.local/bin/google-flow-mcp`
  ///   4. `google-flow-mcp` on Homebrew / system `PATH`
  ///   5. Existing local MCP client configs (`mcpServers.google_flow` / `google-flow`)
  static func resolveServer(
    config: GoogleFlowConfig,
    env: [String: String] = ProcessInfo.processInfo.environment,
    homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
    mcpConfigPaths: [String]? = nil
  ) -> GoogleFlowServerSpec? {
    let fm = FileManager.default

    func expand(_ raw: String) -> String {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed == "~" { return homeDir }
      if trimmed.hasPrefix("~/") { return homeDir + String(trimmed.dropFirst()) }
      return trimmed
    }

    func executableSpec(_ path: String, args: [String] = ["mcp"], envMap: [String: String] = [:], source: String)
      -> GoogleFlowServerSpec?
    {
      let expanded = expand(path)
      guard !expanded.isEmpty, fm.isExecutableFile(atPath: expanded) else { return nil }
      return GoogleFlowServerSpec(command: expanded, args: args, env: envMap, source: source)
    }

    // 1. Explicit setting in settings.json
    if !config.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      if let spec = executableSpec(config.command, source: "settings") {
        return spec
      }
      return nil
    }

    // 2. Explicit environment override (useful for tests & custom setups)
    if let envBin = env["GEMINI_WORKER_GOOGLE_FLOW_BIN"], !envBin.isEmpty {
      if let spec = executableSpec(envBin, source: "env") {
        return spec
      }
    }

    // 3. Standard ~/.local/bin symlink
    if let spec = executableSpec("\(homeDir)/.local/bin/google-flow-mcp", source: "local_bin") {
      return spec
    }

    // 4. Standard PATH & Homebrew locations
    var searchDirs = ["/opt/homebrew/bin", "/usr/local/bin"]
    if let pathEnv = env["PATH"] {
      for dir in pathEnv.split(separator: ":").map(String.init) where !dir.isEmpty {
        if !searchDirs.contains(dir) { searchDirs.append(dir) }
      }
    }
    for dir in searchDirs {
      if let spec = executableSpec("\(dir)/google-flow-mcp", source: "path") {
        return spec
      }
    }

    // 5. Discover from existing local MCP client configs
    let configFiles = mcpConfigPaths ?? defaultMCPConfigPaths(homeDir: homeDir)
    for filePath in configFiles {
      guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let servers = root["mcpServers"] as? [String: Any]
      else { continue }
      for key in ["google_flow", "google-flow", "google_flow_mcp", "google-flow-mcp"] {
        guard let entry = servers[key] as? [String: Any],
          (entry["disabled"] as? Bool) != true,
          let cmd = entry["command"] as? String, !cmd.isEmpty
        else { continue }
        let args = (entry["args"] as? [String]) ?? ["mcp"]
        let envMap = (entry["env"] as? [String: String]) ?? [:]
        if let spec = executableSpec(cmd, args: args, envMap: envMap, source: "mcp_config") {
          return spec
        }
      }
    }

    return nil
  }

  /// Resolve Google Flow's local UDS socket path (`worker.sock`) without hardcoding personal paths.
  static func resolveSocketPath(
    spec: GoogleFlowServerSpec? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment,
    homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path
  ) -> String {
    func expand(_ raw: String) -> String {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed == "~" { return homeDir }
      if trimmed.hasPrefix("~/") { return homeDir + String(trimmed.dropFirst()) }
      return trimmed
    }
    if let s = spec?.env["GOOGLE_FLOW_WORKER_SOCK"], !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return expand(s)
    }
    if let h = spec?.env["GOOGLE_FLOW_WORKER_HOME"], !h.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return (expand(h) as NSString).appendingPathComponent("worker.sock")
    }
    if let s = env["GOOGLE_FLOW_WORKER_SOCK"], !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return expand(s)
    }
    if let h = env["GOOGLE_FLOW_WORKER_HOME"], !h.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return (expand(h) as NSString).appendingPathComponent("worker.sock")
    }
    return "\(homeDir)/Library/Application Support/Google Flow Worker/worker.sock"
  }

  /// Resolve Google Flow's runtime home directory.
  static func resolveWorkerHome(
    spec: GoogleFlowServerSpec? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment,
    homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path
  ) -> String {
    func expand(_ raw: String) -> String {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed == "~" { return homeDir }
      if trimmed.hasPrefix("~/") { return homeDir + String(trimmed.dropFirst()) }
      return trimmed
    }
    if let h = spec?.env["GOOGLE_FLOW_WORKER_HOME"], !h.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return expand(h)
    }
    if let h = env["GOOGLE_FLOW_WORKER_HOME"], !h.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return expand(h)
    }
    return "\(homeDir)/Library/Application Support/Google Flow Worker"
  }

  /// Build an augmented PATH so LaunchServices-launched `.app` bundles can resolve `#!/usr/bin/env node`
  /// when running Node-based MCP servers such as `google-flow-mcp`.
  static func augmentedPath(
    baseEnv: [String: String] = ProcessInfo.processInfo.environment,
    homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path
  ) -> String {
    let preferred = [
      "/opt/homebrew/bin",
      "/opt/homebrew/sbin",
      "/usr/local/bin",
      "\(homeDir)/.local/bin",
      "\(homeDir)/.volta/bin",
      "\(homeDir)/.fnm/current/bin",
      "\(homeDir)/.asdf/shims",
      "/usr/bin",
      "/bin",
      "/usr/sbin",
      "/sbin",
    ]
    var parts: [String] = []
    for p in preferred where !parts.contains(p) {
      parts.append(p)
    }
    if let existing = baseEnv["PATH"] {
      for p in existing.split(separator: ":").map(String.init)
      where !p.isEmpty && !parts.contains(p) {
        parts.append(p)
      }
    }
    return parts.joined(separator: ":")
  }
}

struct GoogleFlowUDSPlan: Equatable {
  let endpoint: String  // "/v1/jobs/video" | "/v1/jobs/animate" | "/v1/jobs/image"
  let kind: String      // "video" | "image"
  let body: [String: Any]

  static func == (lhs: GoogleFlowUDSPlan, rhs: GoogleFlowUDSPlan) -> Bool {
    guard lhs.endpoint == rhs.endpoint, lhs.kind == rhs.kind else { return false }
    guard
      let ld = try? JSONSerialization.data(withJSONObject: lhs.body, options: [.sortedKeys]),
      let rd = try? JSONSerialization.data(withJSONObject: rhs.body, options: [.sortedKeys])
    else { return false }
    return ld == rd
  }
}

struct GoogleFlowToolPlan: Equatable {
  let toolName: String
  let kind: String  // "video" | "image"
  let arguments: [String: Any]

  static func == (lhs: GoogleFlowToolPlan, rhs: GoogleFlowToolPlan) -> Bool {
    guard lhs.toolName == rhs.toolName, lhs.kind == rhs.kind else { return false }
    guard
      let ld = try? JSONSerialization.data(withJSONObject: lhs.arguments, options: [.sortedKeys]),
      let rd = try? JSONSerialization.data(withJSONObject: rhs.arguments, options: [.sortedKeys])
    else { return false }
    return ld == rd
  }
}

enum FlowCircuitScope: Equatable {
  case none
  case kindOnly(String)
  case allMedia
}

enum GoogleFlowRouter {
  /// Classify whether a Flow failure is global/environmental (so other queued `--provider auto` jobs
  /// should spill over immediately to Gemini App during cooldown) vs single-job transient (only that job falls back).
  static func classifyFailureCircuitScope(code: String, kind: String) -> FlowCircuitScope {
    let lower = code.lowercased()
    if lower.contains("flow_blocked")
      || lower.contains("flow_auth_required")
      || lower.contains("flow_spawn_failed")
      || lower.contains("worker_blocked")
      || lower.contains("captcha")
      || lower.contains("sign_in_required")
      || lower.contains("logged_out")
    {
      return .allMedia
    }
    if lower.contains("credits_exhausted")
      || lower.contains("flow_tool_unavailable")
    {
      return .kindOnly(kind)
    }
    return .none
  }

  /// Decide whether a queued media request should be attempted via Google Flow MCP first.
  static func shouldAttemptFlow(request: Request, config: GoogleFlowConfig) -> Bool {
    let isMedia = request.expectVideo == true || request.expectImage == true
    guard isMedia else { return false }
    if request.flowAttempted == true { return false }
    let provider = (request.mediaProvider ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if provider == "gemini" { return false }
    if provider == "flow" { return true }
    return config.enabled
  }

  /// Decide whether a queued media request must be held in the Google Flow queue (and withheld from Gemini App)
  /// when all Flow parallel slots are currently occupied. Prevents burst `--provider auto` batches from
  /// prematurely spilling over onto Gemini App quota while Flow is healthy and actively draining jobs.
  static func shouldHoldInFlowQueue(
    request: Request,
    config: GoogleFlowConfig,
    serverAvailable: Bool,
    circuitOpenForKind: Bool
  ) -> Bool {
    guard shouldAttemptFlow(request: request, config: config) else { return false }
    let provider = (request.mediaProvider ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if provider == "flow" { return serverAvailable }
    guard serverAvailable else { return false }
    return !circuitOpenForKind
  }

  /// Build the exact MCP `tools/call` payload for Google Flow given its advertised `tools/list` names.
  /// Returns `nil` (with a fallback reason) if the upstream server doesn't support the requested tool/parameters.
  static func buildToolPlan(
    request: Request,
    jobID: String,
    availableTools: Set<String>,
    config: GoogleFlowConfig
  ) -> Result<GoogleFlowToolPlan, Problem> {
    let rawPrompt = (request.mediaRawPrompt ?? request.prompt ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rawPrompt.isEmpty else {
      return .failure(Problem("flow_empty_prompt"))
    }

    if request.expectVideo == true {
      guard availableTools.contains("flow_generate_video") else {
        return .failure(Problem("flow_tool_unavailable:flow_generate_video"))
      }
      let aspect = (request.videoAspectRatio ?? "16:9")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard GoogleFlowDiscovery.supportedVideoAspectRatios.contains(aspect) else {
        return .failure(Problem("flow_unsupported_video_aspect_ratio:\(aspect)"))
      }
      let isGif = (request.videoFormat ?? "video").lowercased() == "gif"
      let duration = isGif ? 3 : min(max(request.videoDuration ?? 10, 3), 15)
      let resolution = isGif ? "360p" : (config.videoResolution == "360p" ? "360p" : "720p")
      let timeoutS = min(max(request.timeout ?? 300, 60), 600)
      var args: [String: Any] = [
        "prompt": rawPrompt,
        "model": "omni",
        "aspect_ratio": aspect,
        "resolution": resolution,
        "duration": duration,
        "count": 1,
        "download_quality": isGif ? "gif" : "original",
        "max_credits": max(0, min(config.maxCredits, 1000)),
        "timeout_s": timeoutS,
        "wait": true,
        "request_id": "gw-\(jobID)",
      ]
      if let attachments = request.attachments, !attachments.isEmpty {
        args["attachments"] = attachments
      }
      return .success(GoogleFlowToolPlan(toolName: "flow_generate_video", kind: "video", arguments: args))
    }

    if request.expectImage == true {
      guard availableTools.contains("flow_generate_image") else {
        return .failure(Problem("flow_tool_unavailable:flow_generate_image"))
      }
      let aspect = (request.imageAspectRatio ?? "1:1")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard GoogleFlowDiscovery.supportedImageAspectRatios.contains(aspect) else {
        return .failure(Problem("flow_unsupported_image_aspect_ratio:\(aspect)"))
      }
      let timeoutS = min(max(request.timeout ?? 180, 60), 300)
      var args: [String: Any] = [
        "prompt": rawPrompt,
        "model": "nano-banana-3",
        "aspect_ratio": aspect,
        "resolution": "2K",
        "count": 1,
        "download_quality": "original",
        "max_credits": max(0, min(config.maxCredits, 1000)),
        "timeout_s": timeoutS,
        "wait": true,
        "request_id": "gw-\(jobID)",
      ]
      if let attachments = request.attachments, !attachments.isEmpty {
        args["attachments"] = attachments
      }
      return .success(GoogleFlowToolPlan(toolName: "flow_generate_image", kind: "image", arguments: args))
    }

    return .failure(Problem("not_a_media_request"))
  }

  /// Build the Stage 1/2 UDS HTTP IPC v1 request plan (`/v1/jobs/video`, `/v1/jobs/animate`, or `/v1/jobs/image`).
  static func buildUDSPlan(
    request: Request,
    jobID: String,
    config: GoogleFlowConfig
  ) -> Result<GoogleFlowUDSPlan, Problem> {
    let rawPrompt = (request.mediaRawPrompt ?? request.prompt ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let count = min(max(request.flowCount ?? 1, 1), 4)
    let maxCredits = min(max(request.flowMaxCredits ?? config.maxCredits, 0), 10000)

    if request.expectVideo == true {
      let aspect = (request.videoAspectRatio ?? "16:9")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard GoogleFlowDiscovery.supportedVideoAspectRatios.contains(aspect) else {
        return .failure(Problem("flow_unsupported_video_aspect_ratio:\(aspect)"))
      }
      let isGif = (request.videoFormat ?? "video").lowercased() == "gif"
      let duration = isGif ? 3 : min(max(request.videoDuration ?? 8, 3), 15)
      let defaultRes = config.videoResolution == "360p" ? "360p" : "720p"
      let resolution = isGif ? "360p" : (request.flowResolution ?? defaultRes)
      let model = (request.flowModel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
        $0.isEmpty ? nil : $0
      } ?? "omni"
      let dlQuality = (request.flowDownloadQuality?.trimmingCharacters(in: .whitespacesAndNewlines))
        .flatMap { $0.isEmpty ? nil : $0 } ?? (isGif ? "gif" : "original")
      let timeoutS = min(max(request.timeout ?? 300, 30), 600)

      if let startFrame = request.flowStartFrame?.trimmingCharacters(in: .whitespacesAndNewlines),
        !startFrame.isEmpty
      {
        var body: [String: Any] = [
          "start_frame": startFrame,
          "prompt": rawPrompt.isEmpty
            ? "Smooth natural cinematic motion transitioning cleanly between frames."
            : rawPrompt,
          "model": model,
          "aspect_ratio": aspect,
          "resolution": resolution,
          "duration": duration,
          "count": count,
          "download_quality": dlQuality,
          "max_credits": maxCredits,
          "timeout_s": timeoutS,
          "request_id": "gw-\(jobID)",
          "accept_upload_terms": true,
        ]
        if let endFrame = request.flowEndFrame?.trimmingCharacters(in: .whitespacesAndNewlines),
          !endFrame.isEmpty
        {
          body["end_frame"] = endFrame
        }
        return .success(GoogleFlowUDSPlan(endpoint: "/v1/jobs/animate", kind: "video", body: body))
      }

      guard !rawPrompt.isEmpty else {
        return .failure(Problem("flow_empty_prompt"))
      }
      var body: [String: Any] = [
        "prompt": rawPrompt,
        "model": model,
        "aspect_ratio": aspect,
        "resolution": resolution,
        "duration": duration,
        "count": count,
        "download_quality": dlQuality,
        "max_credits": maxCredits,
        "timeout_s": timeoutS,
        "request_id": "gw-\(jobID)",
        "accept_upload_terms": true,
      ]
      if let attachments = request.attachments, !attachments.isEmpty {
        body["attachments"] = attachments
      }
      return .success(GoogleFlowUDSPlan(endpoint: "/v1/jobs/video", kind: "video", body: body))
    }

    if request.expectImage == true {
      guard !rawPrompt.isEmpty else {
        return .failure(Problem("flow_empty_prompt"))
      }
      let aspect = (request.imageAspectRatio ?? "1:1")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard GoogleFlowDiscovery.supportedImageAspectRatios.contains(aspect) else {
        return .failure(Problem("flow_unsupported_image_aspect_ratio:\(aspect)"))
      }
      let model = (request.flowModel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
        $0.isEmpty ? nil : $0
      } ?? "nano-banana-3"
      let resolution = (request.flowResolution?.trimmingCharacters(in: .whitespacesAndNewlines))
        .flatMap { $0.isEmpty ? nil : $0.uppercased() } ?? "2K"
      let thinking = (request.flowThinking?.trimmingCharacters(in: .whitespacesAndNewlines))
        .flatMap { $0.isEmpty ? nil : $0.lowercased() } ?? "medium"
      let dlQuality = (request.flowDownloadQuality?.trimmingCharacters(in: .whitespacesAndNewlines))
        .flatMap { $0.isEmpty ? nil : $0.lowercased() } ?? "original"
      let timeoutS = min(max(request.timeout ?? 180, 30), 300)
      var body: [String: Any] = [
        "prompt": rawPrompt,
        "model": model,
        "aspect_ratio": aspect,
        "resolution": resolution,
        "thinking": thinking,
        "count": count,
        "download_quality": dlQuality,
        "max_credits": maxCredits,
        "timeout_s": timeoutS,
        "request_id": "gw-\(jobID)",
        "accept_upload_terms": true,
      ]
      if let attachments = request.attachments, !attachments.isEmpty {
        body["attachments"] = attachments
      }
      return .success(GoogleFlowUDSPlan(endpoint: "/v1/jobs/image", kind: "image", body: body))
    }

    return .failure(Problem("not_a_media_request"))
  }

  /// Evaluate a `GET /v1/health` (UDS IPC v1) or legacy `flow_health` response:
  /// - Allow proceeding when Chrome is not yet running so Flow can auto-launch it on demand.
  /// - Fail fast if explicitly blocked (login/CAPTCHA) or credits already exhausted for a paid video request.
  static func preflightHealthFailure(health: [String: Any], kind: String) -> String? {
    if let state = health["state"] as? String, state.lowercased() == "blocked" {
      let reason = (health["blocked_reason"] as? String) ?? "blocked"
      return "flow_blocked:\(reason)"
    }
    if (health["blocked"] as? Bool) == true {
      let action = (health["action_required"] as? String)
        ?? (health["blocked_reason"] as? String)
        ?? (health["auth_state"] as? String)
        ?? "blocked"
      return "flow_blocked:\(action)"
    }
    if let auth = health["auth_state"] as? String,
      ["logged_out", "sign_in_required", "captcha", "challenge", "needs_login", "human_verification"]
        .contains(auth.lowercased())
    {
      return "flow_auth_required:\(auth)"
    }
    if kind == "video", (health["credits_exhausted"] as? Bool) == true {
      let reason = (health["credits_exhausted_reason"] as? String) ?? "credits_exhausted"
      return "flow_credits_exhausted:\(reason)"
    }
    return nil
  }

  /// Extract downloaded local file paths from a Google Flow UDS (`outputs[]`/`videos[]`/`images[]`)
  /// or legacy MCP tool payload (`downloads[].path` / `output_paths`).
  static func extractDownloadPaths(from payload: [String: Any]) -> [String] {
    var paths: [String] = []
    func appendFromArray(_ arr: [[String: Any]]?) {
      guard let arr else { return }
      for item in arr {
        if let p = item["path"] as? String, !p.isEmpty, !paths.contains(p) {
          paths.append(p)
        }
      }
    }
    appendFromArray(payload["outputs"] as? [[String: Any]])
    if paths.isEmpty {
      appendFromArray(payload["downloads"] as? [[String: Any]])
    }
    if paths.isEmpty {
      appendFromArray(payload["videos"] as? [[String: Any]])
      appendFromArray(payload["images"] as? [[String: Any]])
    }
    if paths.isEmpty, let outputs = payload["output_paths"] as? [String] {
      for p in outputs where !p.isEmpty && !paths.contains(p) {
        paths.append(p)
      }
    }
    return paths
  }

  /// Build a `CollectedReply` from local media files produced by Google Flow (UDS or legacy MCP).
  /// Validates every file using the same native magic-byte / ImageIO / AVFoundation checks as Gemini App capture.
  static func ingestFlowOutput(
    kind: String,
    payload: [String: Any]
  ) throws -> CollectedReply {
    let paths = extractDownloadPaths(from: payload)
    try require(!paths.isEmpty, "flow_no_downloaded_files")

    let providerMeta = payload["provider_meta"] as? [String: Any]
    let flowModel =
      (providerMeta?["model"] as? String)
      ?? (payload["model"] as? String)
      ?? (kind == "video" ? "omni" : "nano-banana-3")
    let flowJobID = (payload["job_id"] as? String) ?? ""
    let estCredits = payload["estimated_credits"] as? Int
    let creditsAfter = (payload["credits_after"] as? Int) ?? (payload["credits_remaining"] as? Int)

    var summaryParts = ["Generated via Google Flow (\(flowModel))"]
    if !flowJobID.isEmpty { summaryParts.append("flow_job_id=\(flowJobID)") }
    if let estCredits { summaryParts.append("estimated_credits=\(estCredits)") }
    if let creditsAfter { summaryParts.append("credits_remaining=\(creditsAfter)") }

    var reply = CollectedReply(
      text: summaryParts.joined(separator: " · "),
      actualModel: "google-flow:\(flowModel)"
    )

    if kind == "video" {
      for p in paths.prefix(ReplyVideo.maxCount) {
        let url = URL(fileURLWithPath: p)
        guard FileManager.default.fileExists(atPath: url.path) else { continue }
        let video = try ReplyVideo.inspectAndBuild(fileURL: url)
        reply.videos.append(video)
      }
      try require(!reply.videos.isEmpty, "flow_invalid_video_output")
    } else {
      var totalSize = 0
      for p in paths.prefix(ReplyImage.maxCount) {
        let url = URL(fileURLWithPath: p)
        guard FileManager.default.fileExists(atPath: url.path),
          let raw = try? Data(contentsOf: url)
        else { continue }
        let img = try autoreleasepool { try ReplyImage.encode(raw) }
        totalSize += img.png.count
        try require(totalSize <= ReplyImage.maxBytes, "image_too_large")
        reply.images.append(img)
      }
      try require(!reply.images.isEmpty, "flow_invalid_image_output")
    }

    return reply
  }
}

// MARK: - Minimal Zero-Dependency Stdio MCP JSON-RPC 2.0 Client

final class StdioMCPClient {
  private let spec: GoogleFlowServerSpec
  private let process = Process()
  private let stdinPipe = Pipe()
  private let stdoutPipe = Pipe()
  private let stderrPipe = Pipe()
  private let ioLock = NSLock()
  private var stdoutBuffer = Data()
  private var pendingLines: [Data] = []
  private var stderrBuffer = Data()
  private var eofReached = false
  private let lineSignal = DispatchSemaphore(value: 0)
  private var nextID = 1
  private var started = false

  init(spec: GoogleFlowServerSpec) {
    self.spec = spec
  }

  deinit {
    close()
  }

  func start() throws {
    guard !started else { return }
    process.executableURL = URL(fileURLWithPath: spec.command)
    process.arguments = spec.args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = GoogleFlowDiscovery.augmentedPath(baseEnv: env)
    for (k, v) in spec.env { env[k] = v }
    process.environment = env
    process.standardInput = stdinPipe
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
      guard let self else { return }
      let chunk = handle.availableData
      self.ioLock.lock()
      if chunk.isEmpty {
        self.eofReached = true
        self.ioLock.unlock()
        self.lineSignal.signal()
        handle.readabilityHandler = nil
        return
      }
      self.stdoutBuffer.append(chunk)
      var newLines = 0
      while let nl = self.stdoutBuffer.firstIndex(of: 0x0A) {
        let line = Data(self.stdoutBuffer[..<nl])
        self.stdoutBuffer.removeSubrange(...nl)
        if !line.isEmpty {
          self.pendingLines.append(line)
          newLines += 1
        }
      }
      self.ioLock.unlock()
      for _ in 0..<newLines {
        self.lineSignal.signal()
      }
    }

    stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
      guard let self else { return }
      let chunk = handle.availableData
      if chunk.isEmpty {
        handle.readabilityHandler = nil
        return
      }
      self.ioLock.lock()
      if self.stderrBuffer.count < 8192 {
        self.stderrBuffer.append(chunk.prefix(8192 - self.stderrBuffer.count))
      }
      self.ioLock.unlock()
    }

    do {
      try process.run()
      started = true
    } catch {
      throw Problem("flow_spawn_failed:\(error.localizedDescription)")
    }
  }

  func close() {
    stdoutPipe.fileHandleForReading.readabilityHandler = nil
    stderrPipe.fileHandleForReading.readabilityHandler = nil
    try? stdinPipe.fileHandleForWriting.close()
    if started && process.isRunning {
      process.terminate()
      let deadline = Date().addingTimeInterval(2.0)
      while process.isRunning && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
      }
      if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
      }
    }
    started = false
  }

  private func sendJSON(_ obj: [String: Any]) throws {
    var data = try JSONSerialization.data(withJSONObject: obj)
    data.append(0x0A)
    try stdinPipe.fileHandleForWriting.write(contentsOf: data)
  }

  private func readNextLine(timeoutSeconds: Double, isCancelled: () -> Bool) throws -> Data {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while true {
      if isCancelled() {
        close()
        throw Problem("canceled_by_user")
      }
      ioLock.lock()
      if !pendingLines.isEmpty {
        let line = pendingLines.removeFirst()
        ioLock.unlock()
        return line
      }
      let isEOF = eofReached
      let errSnippet = String(decoding: stderrBuffer, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      ioLock.unlock()
      if isEOF {
        let detail = errSnippet.isEmpty ? "eof" : String(errSnippet.prefix(200))
        throw Problem("flow_mcp_closed:\(detail)")
      }
      let remaining = deadline.timeIntervalSinceNow
      if remaining <= 0 {
        close()
        throw Problem("flow_mcp_timeout")
      }
      _ = lineSignal.wait(timeout: .now() + min(remaining, 0.4))
    }
  }

  func request(
    method: String,
    params: [String: Any] = [:],
    timeoutSeconds: Double = 30.0,
    isCancelled: () -> Bool = { false }
  ) throws -> [String: Any] {
    let reqID = nextID
    nextID += 1
    try sendJSON([
      "jsonrpc": "2.0",
      "id": reqID,
      "method": method,
      "params": params,
    ])
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while true {
      let remaining = max(0.1, deadline.timeIntervalSinceNow)
      let line = try readNextLine(timeoutSeconds: remaining, isCancelled: isCancelled)
      guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
        continue
      }
      guard let respID = msg["id"] as? Int, respID == reqID else {
        // Ignore server notifications or unrelated frames.
        continue
      }
      if let errObj = msg["error"] as? [String: Any] {
        let errMsg = (errObj["message"] as? String) ?? "rpc_error"
        throw Problem("flow_rpc_error:\(errMsg)")
      }
      guard let result = msg["result"] as? [String: Any] else {
        throw Problem("flow_invalid_rpc_result")
      }
      return result
    }
  }

  func initializeAndListTools(isCancelled: () -> Bool = { false }) throws -> Set<String> {
    try start()
    _ = try request(
      method: "initialize",
      params: [
        "protocolVersion": "2024-11-05",
        "capabilities": [String: Any](),
        "clientInfo": ["name": "gemini-worker-mcp", "version": resolvedAppVersion],
      ],
      timeoutSeconds: 15.0,
      isCancelled: isCancelled
    )
    try sendJSON(["jsonrpc": "2.0", "method": "notifications/initialized"])
    let toolsResult = try request(
      method: "tools/list",
      params: [:],
      timeoutSeconds: 15.0,
      isCancelled: isCancelled
    )
    let toolArray = (toolsResult["tools"] as? [[String: Any]]) ?? []
    return Set(toolArray.compactMap { $0["name"] as? String })
  }

  func callTool(
    name: String,
    arguments: [String: Any],
    timeoutSeconds: Double,
    isCancelled: () -> Bool = { false }
  ) throws -> [String: Any] {
    let result = try request(
      method: "tools/call",
      params: ["name": name, "arguments": arguments],
      timeoutSeconds: timeoutSeconds,
      isCancelled: isCancelled
    )
    let isError = (result["isError"] as? Bool) == true
    let blocks = (result["content"] as? [[String: Any]]) ?? []
    let text = blocks.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }
      .joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)

    if isError {
      let detail = text.isEmpty ? "tool_error" : String(text.prefix(300))
      throw Problem("flow_tool_error:\(detail)")
    }
    if let structured = result["structuredContent"] as? [String: Any] {
      return structured
    }
    if let data = text.data(using: .utf8),
      let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    {
      if let errStr = parsed["error"] as? String, !errStr.isEmpty, (parsed["state"] as? String) != "done" {
        throw Problem("flow_error:\(errStr)")
      }
      return parsed
    }
    throw Problem("flow_non_json_response:\(String(text.prefix(160)))")
  }
}

// MARK: - Zero-Dependency Native POSIX AF_UNIX HTTP/1.1 Client (Google Flow IPC v1)

struct FlowUDSHTTPResponse {
  let statusCode: Int
  let json: [String: Any]
  let rawBody: Data
}

enum FlowUDSEnsureResult: Equatable {
  case ready
  case unsupportedLegacy
  case failed(String)
}

private final class BoundedPipeAccumulator: @unchecked Sendable {
  private let lock = NSLock()
  private var buffer = Data()
  private let maxBytes: Int

  init(maxBytes: Int = 65536) {
    self.maxBytes = max(1, maxBytes)
  }

  func append(_ chunk: Data) {
    guard !chunk.isEmpty else { return }
    lock.lock()
    defer { lock.unlock() }
    if buffer.count < maxBytes {
      let remaining = maxBytes - buffer.count
      buffer.append(chunk.prefix(remaining))
    }
  }

  func snapshot() -> Data {
    lock.lock()
    defer { lock.unlock() }
    return buffer
  }
}

final class FlowUDSClient {
  let socketPath: String
  let workerHome: String
  let serverSpec: GoogleFlowServerSpec

  init(serverSpec: GoogleFlowServerSpec, socketPath: String? = nil, workerHome: String? = nil) {
    self.serverSpec = serverSpec
    self.socketPath = socketPath ?? GoogleFlowDiscovery.resolveSocketPath(spec: serverSpec)
    self.workerHome = workerHome ?? GoogleFlowDiscovery.resolveWorkerHome(spec: serverSpec)
  }

  private func connectSocket() throws -> Int32 {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw Problem("flow_uds_socket_error:\(errno)")
    }
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
    guard !pathBytes.isEmpty && pathBytes.count < maxSunPath else {
      Darwin.close(fd)
      throw Problem("flow_uds_socket_path_too_long")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
      for (i, b) in pathBytes.enumerated() {
        rawBuf[i] = b
      }
      rawBuf[pathBytes.count] = 0
    }

    let addrLen = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + pathBytes.count + 1)
    let rc = withUnsafePointer(to: &addr) { ptr -> Int32 in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.connect(fd, sa, addrLen)
      }
    }
    if rc != 0 {
      let errCode = errno
      Darwin.close(fd)
      if errCode == ENOENT || errCode == ECONNREFUSED {
        throw Problem("flow_uds_not_listening:\(errCode)")
      }
      throw Problem("flow_uds_connect_error:\(errCode)")
    }
    return fd
  }

  private func writeAll(fd: Int32, data: Data, deadline: Date) throws {
    try data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return }
      var offset = 0
      while offset < data.count {
        let remainingMs = Int32(max(1, min(1000, deadline.timeIntervalSinceNow * 1000)))
        if deadline.timeIntervalSinceNow <= 0 {
          throw Problem("flow_uds_write_timeout")
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pr = Darwin.poll(&pfd, 1, remainingMs)
        if pr < 0 {
          if errno == EINTR { continue }
          throw Problem("flow_uds_write_poll_error:\(errno)")
        }
        if pr == 0 { continue }
        let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
        if n < 0 {
          if errno == EINTR { continue }
          throw Problem("flow_uds_write_error:\(errno)")
        }
        if n == 0 { throw Problem("flow_uds_write_eof") }
        offset += n
      }
    }
  }

  private func readResponse(fd: Int32, timeoutSeconds: Double, isCancelled: () -> Bool) throws -> Data {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 16384)
    let maxBytes = 4 * 1024 * 1024
    while true {
      if isCancelled() {
        throw Problem("canceled_by_user")
      }
      let remaining = deadline.timeIntervalSinceNow
      if remaining <= 0 {
        throw Problem("flow_uds_timeout")
      }
      var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let waitMs = Int32(max(10, min(200, remaining * 1000)))
      let pr = Darwin.poll(&pfd, 1, waitMs)
      if pr < 0 {
        if errno == EINTR { continue }
        throw Problem("flow_uds_read_poll_error:\(errno)")
      }
      if pr == 0 { continue }
      let n = Darwin.read(fd, &chunk, chunk.count)
      if n < 0 {
        if errno == EINTR { continue }
        throw Problem("flow_uds_read_error:\(errno)")
      }
      if n == 0 {
        break
      }
      buffer.append(contentsOf: chunk[0..<n])
      if buffer.count > maxBytes {
        throw Problem("flow_uds_response_too_large")
      }
    }
    return buffer
  }

  private static func decodeChunked(_ data: Data) -> Data {
    var out = Data()
    var idx = data.startIndex
    let crlf = Data([0x0D, 0x0A])
    while idx < data.endIndex {
      guard let lineEnd = data.range(of: crlf, in: idx..<data.endIndex) else { break }
      let sizeStr = String(decoding: data[idx..<lineEnd.lowerBound], as: UTF8.self)
        .split(separator: ";").first.map(String.init)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard let chunkLen = Int(sizeStr, radix: 16) else { break }
      idx = lineEnd.upperBound
      if chunkLen == 0 { break }
      let endIdx = min(data.endIndex, idx + chunkLen)
      out.append(data[idx..<endIdx])
      idx = endIdx
      if idx + 2 <= data.endIndex && data[idx] == 0x0D && data[idx + 1] == 0x0A {
        idx += 2
      }
    }
    return out
  }

  func request(
    method: String,
    path: String,
    body: [String: Any]? = nil,
    timeoutSeconds: Double = 15.0,
    isCancelled: () -> Bool = { false }
  ) throws -> FlowUDSHTTPResponse {
    let fd = try connectSocket()
    defer { Darwin.close(fd) }

    var bodyBytes = Data()
    if let body {
      bodyBytes = try JSONSerialization.data(withJSONObject: body)
    }

    var reqHeader = "\(method) \(path) HTTP/1.1\r\n"
    reqHeader += "Host: localhost\r\n"
    reqHeader += "Accept: application/json\r\n"
    reqHeader += "Connection: close\r\n"
    if body != nil {
      reqHeader += "Content-Type: application/json\r\n"
      reqHeader += "Content-Length: \(bodyBytes.count)\r\n"
    }
    reqHeader += "\r\n"

    var rawReq = Data(reqHeader.utf8)
    rawReq.append(bodyBytes)

    let writeDeadline = Date().addingTimeInterval(min(timeoutSeconds, 10.0))
    try writeAll(fd: fd, data: rawReq, deadline: writeDeadline)
    let rawResp = try readResponse(fd: fd, timeoutSeconds: timeoutSeconds, isCancelled: isCancelled)

    let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
    guard let headerEnd = rawResp.range(of: sep) else {
      throw Problem("flow_uds_malformed_http")
    }
    let headerText = String(decoding: rawResp[..<headerEnd.lowerBound], as: UTF8.self)
    var bodyData = Data(rawResp[headerEnd.upperBound...])

    let headerLines = headerText.components(separatedBy: "\r\n")
    guard let statusLine = headerLines.first else {
      throw Problem("flow_uds_missing_status")
    }
    let statusParts = statusLine.split(separator: " ")
    guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
      throw Problem("flow_uds_invalid_status")
    }

    var isChunked = false
    for line in headerLines.dropFirst() {
      let lower = line.lowercased()
      if lower.hasPrefix("transfer-encoding:") && lower.contains("chunked") {
        isChunked = true
      }
    }
    if isChunked {
      bodyData = Self.decodeChunked(bodyData)
    }

    let parsed = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
    return FlowUDSHTTPResponse(statusCode: statusCode, json: parsed, rawBody: bodyData)
  }

  /// Ensure the resident Google Flow UDS IPC v1 worker is listening (never launches Chrome).
  func ensureWorker(isCancelled: () -> Bool = { false }) -> FlowUDSEnsureResult {
    // Avoid probing the user's real live socket during isolated unit tests with mock scripts.
    let explicitTestSocket =
      serverSpec.env["GOOGLE_FLOW_WORKER_SOCK"] != nil
      || serverSpec.env["GOOGLE_FLOW_WORKER_HOME"] != nil
    let shouldProbeFirst = serverSpec.source != "test" || explicitTestSocket

    if shouldProbeFirst {
      if let health = try? request(method: "GET", path: "/v1/health", timeoutSeconds: 1.5, isCancelled: isCancelled),
        health.statusCode == 200,
        (health.json["ok"] as? Bool) == true,
        (health.json["ipc_version"] as? String) == "1"
      {
        return .ready
      }
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: serverSpec.command)
    proc.arguments = ["ensure-worker"]
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = GoogleFlowDiscovery.augmentedPath(baseEnv: env)
    env["GOOGLE_FLOW_WORKER_HOME"] = workerHome
    env["GOOGLE_FLOW_WORKER_SOCK"] = socketPath
    for (k, v) in serverSpec.env { env[k] = v }
    proc.environment = env

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = stdoutPipe
    proc.standardError = stderrPipe

    let outAcc = BoundedPipeAccumulator(maxBytes: 65536)
    let errAcc = BoundedPipeAccumulator(maxBytes: 65536)
    let outFH = stdoutPipe.fileHandleForReading
    let errFH = stderrPipe.fileHandleForReading

    // Drain stdout/stderr asynchronously before proc.run() so >64 KiB output can never deadlock the pipe.
    outFH.readabilityHandler = { fh in
      let chunk = fh.availableData
      if chunk.isEmpty {
        fh.readabilityHandler = nil
        return
      }
      outAcc.append(chunk)
    }
    errFH.readabilityHandler = { fh in
      let chunk = fh.availableData
      if chunk.isEmpty {
        fh.readabilityHandler = nil
        return
      }
      errAcc.append(chunk)
    }
    defer {
      outFH.readabilityHandler = nil
      errFH.readabilityHandler = nil
    }

    do {
      try proc.run()
    } catch {
      return .failed("flow_spawn_failed:\(error.localizedDescription)")
    }

    let deadline = Date().addingTimeInterval(8.0)
    while proc.isRunning {
      if isCancelled() {
        proc.terminate()
        return .failed("canceled_by_user")
      }
      if Date() >= deadline {
        proc.terminate()
        return .failed("flow_ensure_worker_timeout")
      }
      Thread.sleep(forTimeInterval: 0.03)
    }

    proc.waitUntilExit()
    outFH.readabilityHandler = nil
    errFH.readabilityHandler = nil
    while true {
      let chunk = outFH.availableData
      if chunk.isEmpty { break }
      outAcc.append(chunk)
    }
    while true {
      let chunk = errFH.availableData
      if chunk.isEmpty { break }
      errAcc.append(chunk)
    }
    let outData = outAcc.snapshot()
    let errData = errAcc.snapshot()
    let outText = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

    if let parsed = (try? JSONSerialization.jsonObject(with: Data(outText.utf8)) as? [String: Any]) {
      if (parsed["ok"] as? Bool) == true && (parsed["ready"] as? Bool) == true
        && (parsed["ipc_version"] as? String) == "1"
      {
        return .ready
      }
      if let ipcVer = parsed["ipc_version"] as? String, ipcVer != "1" {
        return .unsupportedLegacy
      }
      if let errCode = parsed["error"] as? String, !errCode.isEmpty {
        return .failed("flow_ensure_worker_failed:\(errCode)")
      }
    }

    if proc.terminationStatus != 0 {
      let combined = (outText + " " + errText).lowercased()
      if outText.isEmpty || combined.contains("usage") || combined.contains("unknown") || combined.contains("invalid") {
        return .unsupportedLegacy
      }
      return .failed("flow_ensure_worker_exit:\(proc.terminationStatus)")
    }

    if let health = try? request(method: "GET", path: "/v1/health", timeoutSeconds: 1.5, isCancelled: isCancelled),
      health.statusCode == 200,
      (health.json["ok"] as? Bool) == true,
      (health.json["ipc_version"] as? String) == "1"
    {
      return .ready
    }
    return .unsupportedLegacy
  }
}

enum GoogleFlowUpstream {
  static func isValidFlowJobID(_ id: String) -> Bool {
    let bytes = Array(id.utf8)
    guard !bytes.isEmpty && bytes.count <= 96 else { return false }
    if id.contains("..") { return false }
    for b in bytes {
      let isUpper = b >= 65 && b <= 90
      let isLower = b >= 97 && b <= 122
      let isDigit = b >= 48 && b <= 57
      let isAllowedPunct = b == 46 || b == 95 || b == 58 || b == 45 // . _ : -
      if !(isUpper || isLower || isDigit || isAllowedPunct) {
        return false
      }
    }
    return true
  }

  private static func isPreConnectUDSError(_ message: String) -> Bool {
    return message.hasPrefix("flow_uds_not_listening")
      || message.hasPrefix("flow_uds_connect_error")
      || message.hasPrefix("flow_uds_socket_error")
      || message == "flow_uds_socket_path_too_long"
  }

  private static func isSocketDisconnectUDSError(_ message: String) -> Bool {
    return message.hasPrefix("flow_uds_not_listening")
      || message.hasPrefix("flow_uds_connect_error")
  }

  private static func sleepInterruptible(_ seconds: Double, isCancelled: () -> Bool) -> Bool {
    let until = Date().addingTimeInterval(max(0.0, seconds))
    while Date() < until {
      if isCancelled() { return false }
      Thread.sleep(forTimeInterval: min(0.025, max(0.005, until.timeIntervalSinceNow)))
    }
    return !isCancelled()
  }

  /// Execute a single media generation attempt against Google Flow (zero retries to prevent double billing).
  /// Primary transport: resident UDS HTTP IPC v1 (`worker.sock` + on-demand `ensure-worker`, zero cold MCP subprocess).
  /// Graceful legacy fallback: falls back to stdio MCP ONLY when an older pre-UDS `google-flow-mcp` binary is detected.
  static func execute(
    request: Request,
    jobID: String,
    config: GoogleFlowConfig,
    serverSpec: GoogleFlowServerSpec,
    isCancelled: () -> Bool,
    pollTimeoutOverride: Double? = nil
  ) throws -> CollectedReply {
    let udsClient = FlowUDSClient(serverSpec: serverSpec)
    switch udsClient.ensureWorker(isCancelled: isCancelled) {
    case .ready:
      return try executeViaUDS(
        client: udsClient,
        request: request,
        jobID: jobID,
        config: config,
        isCancelled: isCancelled,
        pollTimeoutOverride: pollTimeoutOverride
      )
    case .unsupportedLegacy:
      if request.flowStartFrame != nil {
        throw Problem("flow_uds_unavailable:animate_requires_uds_ipc_v1")
      }
      return try executeViaLegacyStdioMCP(
        request: request,
        jobID: jobID,
        config: config,
        serverSpec: serverSpec,
        isCancelled: isCancelled
      )
    case .failed(let reason):
      throw Problem(reason)
    }
  }

  private static func mapUDSErrorProblem(_ resp: FlowUDSHTTPResponse) -> Problem {
    if let errObj = resp.json["error"] as? [String: Any] {
      let code = (errObj["code"] as? String) ?? "http_\(resp.statusCode)"
      let msg = (errObj["message"] as? String) ?? code
      switch code {
      case "credits_exhausted":
        return Problem("flow_credits_exhausted:\(msg)")
      case "flow_blocked":
        return Problem("flow_blocked:\(msg)")
      case "credit_cap_exceeded":
        return Problem("flow_credit_cap_exceeded:\(msg)")
      default:
        return Problem("flow_\(code):\(msg)")
      }
    }
    return Problem("flow_http_error:\(resp.statusCode)")
  }

  private static func executeViaUDS(
    client: FlowUDSClient,
    request: Request,
    jobID: String,
    config: GoogleFlowConfig,
    isCancelled: () -> Bool,
    pollTimeoutOverride: Double? = nil
  ) throws -> CollectedReply {
    let plan: GoogleFlowUDSPlan
    switch GoogleFlowRouter.buildUDSPlan(request: request, jobID: jobID, config: config) {
    case .success(let p):
      plan = p
    case .failure(let err):
      throw err
    }

    // Fast preflight health check (<5ms, never launches Chrome).
    let healthResp = try client.request(
      method: "GET",
      path: "/v1/health",
      timeoutSeconds: 5.0,
      isCancelled: isCancelled
    )
    if healthResp.statusCode == 200,
      let blockReason = GoogleFlowRouter.preflightHealthFailure(health: healthResp.json, kind: plan.kind)
    {
      throw Problem(blockReason)
    }

    // Enqueue job over UDS. Pre-connect dial errors are safe for provider=auto fallback;
    // post-connect write/read/timeout/malformed errors are marked flow_unconfirmed so
    // DesktopQueue never double-executes on Gemini App after Flow may have accepted the job.
    let submitResp: FlowUDSHTTPResponse
    do {
      submitResp = try client.request(
        method: "POST",
        path: plan.endpoint,
        body: plan.body,
        timeoutSeconds: 15.0,
        isCancelled: isCancelled
      )
    } catch let p as Problem {
      if p.message == "canceled_by_user" || isPreConnectUDSError(p.message) {
        throw p
      }
      throw Problem("flow_unconfirmed:submit_\(p.message)")
    }
    guard submitResp.statusCode == 202 || submitResp.statusCode == 200 else {
      throw mapUDSErrorProblem(submitResp)
    }
    guard let flowJobID = submitResp.json["job_id"] as? String,
      Self.isValidFlowJobID(flowJobID)
    else {
      throw Problem("flow_unconfirmed:invalid_job_id")
    }

    let totalTimeout =
      pollTimeoutOverride ?? Double(min(max((request.timeout ?? 300) + 120, 120), 780))
    let deadline = Date().addingTimeInterval(totalTimeout)
    var current = submitResp.json
    var consecutivePollErrors = 0
    let maxPollRetries = 3

    while true {
      let state = (current["state"] as? String) ?? ""
      switch state {
      case "done":
        do {
          return try GoogleFlowRouter.ingestFlowOutput(kind: plan.kind, payload: current)
        } catch let p as Problem {
          // Flow already completed and may have billed credits; never trigger Gemini App fallback.
          throw Problem("flow_unconfirmed:ingest_\(p.message)")
        }
      case "canceled":
        throw Problem("canceled_by_user")
      case "unconfirmed":
        let errMsg = (current["error"] as? String) ?? "unconfirmed"
        throw Problem("flow_unconfirmed:\(errMsg)")
      case "error":
        let errCode = (current["error_code"] as? String) ?? ""
        let errMsg = (current["error"] as? String) ?? "flow_error"
        if errCode == "credits_exhausted" || errMsg.contains("credits_exhausted") {
          throw Problem("flow_credits_exhausted:\(errMsg)")
        }
        if errCode == "flow_blocked" || errMsg.contains("flow_blocked") {
          throw Problem("flow_blocked:\(errMsg)")
        }
        throw Problem("flow_error:\(errMsg)")
      default:
        break
      }

      if isCancelled() {
        _ = try? client.request(
          method: "POST",
          path: "/v1/jobs/\(flowJobID)/cancel",
          body: ["force": false],
          timeoutSeconds: 5.0
        )
        throw Problem("canceled_by_user")
      }
      let remaining = deadline.timeIntervalSinceNow
      if remaining <= 0 {
        throw Problem("flow_unconfirmed:flow_timeout")
      }

      let waitSec = min(25, max(1, Int(ceil(remaining))))
      do {
        let pollResp = try client.request(
          method: "GET",
          path: "/v1/jobs/\(flowJobID)?wait_seconds=\(waitSec)",
          timeoutSeconds: min(Double(waitSec) + 10.0, max(1.0, remaining + 1.0)),
          isCancelled: isCancelled
        )
        if pollResp.statusCode == 200 {
          consecutivePollErrors = 0
          current = pollResp.json
        } else if pollResp.statusCode >= 500 {
          consecutivePollErrors += 1
          if consecutivePollErrors > maxPollRetries {
            throw Problem("flow_unconfirmed:poll_http_\(pollResp.statusCode)")
          }
          let backoff = min(0.15 * Double(consecutivePollErrors), max(0.05, deadline.timeIntervalSinceNow))
          if !sleepInterruptible(backoff, isCancelled: isCancelled) {
            _ = try? client.request(
              method: "POST",
              path: "/v1/jobs/\(flowJobID)/cancel",
              body: ["force": false],
              timeoutSeconds: 5.0
            )
            throw Problem("canceled_by_user")
          }
        } else {
          // Non-200 4xx after POST 202 (e.g. 404): never fall back to Gemini App.
          let mapped = mapUDSErrorProblem(pollResp).message
          throw Problem("flow_unconfirmed:poll_\(mapped)")
        }
      } catch let p as Problem where p.message == "canceled_by_user" {
        _ = try? client.request(
          method: "POST",
          path: "/v1/jobs/\(flowJobID)/cancel",
          body: ["force": false],
          timeoutSeconds: 5.0
        )
        throw p
      } catch let p as Problem where p.message.hasPrefix("flow_unconfirmed:") {
        throw p
      } catch let p as Problem {
        consecutivePollErrors += 1
        if consecutivePollErrors > maxPollRetries {
          throw Problem("flow_unconfirmed:poll_\(p.message)")
        }
        if isSocketDisconnectUDSError(p.message) {
          _ = client.ensureWorker(isCancelled: isCancelled)
        }
        let backoff = min(0.15 * Double(consecutivePollErrors), max(0.05, deadline.timeIntervalSinceNow))
        if !sleepInterruptible(backoff, isCancelled: isCancelled) {
          _ = try? client.request(
            method: "POST",
            path: "/v1/jobs/\(flowJobID)/cancel",
            body: ["force": false],
            timeoutSeconds: 5.0
          )
          throw Problem("canceled_by_user")
        }
      } catch {
        throw Problem("flow_unconfirmed:poll_\(error.localizedDescription)")
      }
    }
  }

  /// Legacy pre-Stage-1 stdio MCP bridge (retained ONLY for backward-compatible graceful fallback
  /// when an older `google-flow-mcp` installation without UDS IPC v1 is encountered).
  private static func executeViaLegacyStdioMCP(
    request: Request,
    jobID: String,
    config: GoogleFlowConfig,
    serverSpec: GoogleFlowServerSpec,
    isCancelled: () -> Bool
  ) throws -> CollectedReply {
    let client = StdioMCPClient(spec: serverSpec)
    defer { client.close() }

    let availableTools = try client.initializeAndListTools(isCancelled: isCancelled)
    let plan: GoogleFlowToolPlan
    switch GoogleFlowRouter.buildToolPlan(
      request: request,
      jobID: jobID,
      availableTools: availableTools,
      config: config
    ) {
    case .success(let p):
      plan = p
    case .failure(let err):
      throw err
    }

    if availableTools.contains("flow_health") {
      if let health = try? client.callTool(
        name: "flow_health",
        arguments: [:],
        timeoutSeconds: 12.0,
        isCancelled: isCancelled
      ),
        let blockReason = GoogleFlowRouter.preflightHealthFailure(health: health, kind: plan.kind)
      {
        throw Problem(blockReason)
      }
    }

    let callTimeout = Double(min(max((request.timeout ?? 300) + 120, 120), 780))
    let payload = try client.callTool(
      name: plan.toolName,
      arguments: plan.arguments,
      timeoutSeconds: callTimeout,
      isCancelled: isCancelled
    )

    if let state = payload["state"] as? String, state != "done" {
      let errMsg = (payload["error"] as? String) ?? "state=\(state)"
      throw Problem("flow_incomplete:\(errMsg)")
    }

    return try GoogleFlowRouter.ingestFlowOutput(kind: plan.kind, payload: payload)
  }
}
