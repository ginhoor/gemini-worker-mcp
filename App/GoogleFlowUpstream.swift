import Foundation

// MARK: - Google Flow MCP Upstream Federation (Flow-First Media Routing + Gemini App Fallback)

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

  /// Evaluate a `flow_health` response under Option A (auto-launch allowed):
  /// - Allow proceeding when Chrome is not yet running (`chrome_running == false`) so Flow can auto-launch it.
  /// - Fail fast if explicitly blocked (login/CAPTCHA) or credits already exhausted for a paid video request.
  static func preflightHealthFailure(health: [String: Any], kind: String) -> String? {
    if (health["blocked"] as? Bool) == true {
      let action = (health["action_required"] as? String)
        ?? (health["auth_state"] as? String)
        ?? "blocked"
      return "flow_blocked:\(action)"
    }
    if let auth = health["auth_state"] as? String,
      ["logged_out", "sign_in_required", "captcha", "challenge"].contains(auth.lowercased())
    {
      return "flow_auth_required:\(auth)"
    }
    if kind == "video", (health["credits_exhausted"] as? Bool) == true {
      let reason = (health["credits_exhausted_reason"] as? String) ?? "credits_exhausted"
      return "flow_credits_exhausted:\(reason)"
    }
    return nil
  }

  /// Extract downloaded local file paths from a Google Flow MCP tool payload (`downloads[].path` or `output_paths`).
  static func extractDownloadPaths(from payload: [String: Any]) -> [String] {
    var paths: [String] = []
    if let downloads = payload["downloads"] as? [[String: Any]] {
      for item in downloads {
        if let p = item["path"] as? String, !p.isEmpty, !paths.contains(p) {
          paths.append(p)
        }
      }
    }
    if paths.isEmpty, let outputs = payload["output_paths"] as? [String] {
      for p in outputs where !p.isEmpty && !paths.contains(p) {
        paths.append(p)
      }
    }
    return paths
  }

  /// Build a `CollectedReply` from local media files produced by Google Flow MCP.
  /// Validates every file using the same native magic-byte / ImageIO / AVFoundation checks as Gemini App capture.
  static func ingestFlowOutput(
    kind: String,
    payload: [String: Any]
  ) throws -> CollectedReply {
    let paths = extractDownloadPaths(from: payload)
    try require(!paths.isEmpty, "flow_no_downloaded_files")

    let flowModel = (payload["model"] as? String) ?? (kind == "video" ? "omni" : "nano-banana-3")
    let flowJobID = (payload["job_id"] as? String) ?? ""
    let estCredits = payload["estimated_credits"] as? Int
    let creditsAfter = (payload["credits_after"] as? Int) ?? (payload["credits_remaining"] as? Int)

    var summaryParts = ["Generated via Google Flow MCP (\(flowModel))"]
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

enum GoogleFlowUpstream {
  /// Execute a single media generation attempt against Google Flow MCP (zero retries to prevent double billing).
  /// Returns a validated `CollectedReply` ready for `QueueStore.finishReply`, or throws a descriptive `Problem`
  /// so `DesktopQueue` can cleanly fall back to Gemini App.
  static func execute(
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

    // Fast pre-flight health check (Option A: allows Chrome auto-launch if not running,
    // fails fast if auth/CAPTCHA blocked or credits already exhausted for paid video).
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
