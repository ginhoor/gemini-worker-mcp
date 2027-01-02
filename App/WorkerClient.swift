import Foundation

struct WorkerClient {
  static let busyStates: Set<String> = ["queued", "starting", "sending", "running"]
  static let knownStates: Set<String> = [
    "queued", "starting", "sending", "running", "done", "error", "canceled", "unconfirmed",
  ]
  static let builtInModels: Set<String> = ["auto", "hydrogen", "neon", "carbon"]
  static let validThinking: Set<String> = ["low", "medium", "high"]
  static let normalStates: Set<String> = ["ready", "busy", "starting", "user_interacting"]
  static let composerWaitStates: Set<String> = [
    "draft_present", "busy_or_draft", "existing_attachment",
  ]

  static func composerWaitHint(for state: String, lang: AppLanguage? = nil) -> String? {
    switch state {
    case "draft_present":
      return L(
        "Gemini 输入框当前有未发送草稿，任务已保留在队列中，待前方草稿发送或清空后会自动继续。",
        "Gemini composer currently has an unsent draft. This job remains queued and will auto-resume as soon as the draft is sent or cleared.",
        lang: lang)
    case "existing_attachment":
      return L(
        "Gemini 输入框当前有附件或文件夹选择，任务已保留在队列中，待前方内容发送或移除后会自动继续。",
        "Gemini composer currently has an attachment or folder chip. This job remains queued and will auto-resume once cleared.",
        lang: lang)
    case "busy_or_draft":
      return L(
        "Gemini 输入框暂时占用中，任务已保留在队列中，待输入框空闲后会自动继续。",
        "Gemini composer is temporarily busy. This job remains queued and will auto-resume once idle.",
        lang: lang)
    default:
      return nil
    }
  }

  static func blockingHint(for state: String, lang: AppLanguage? = nil) -> String? {
    switch state {
    case "paused":
      return L(
        "Worker 已暂停派单，请在菜单栏点击「继续派单」。",
        "Worker dispatch is paused. Click 'Resume Dispatch' in the menu bar.",
        lang: lang)
    case "draft_present":
      return L(
        "Gemini 输入框有未发送草稿。请清空草稿，或在用户明确确认后调用 clear_blocker(confirm_clear=true) 远程清空。",
        "Gemini composer has an unsent draft. Clear it manually, or call clear_blocker(confirm_clear=true) after explicit user confirmation.",
        lang: lang)
    case "existing_attachment":
      return L(
        "Gemini 新对话输入框残留附件或文件夹选择。请先移除，或在用户明确确认后调用 clear_blocker(confirm_clear=true) 远程清理。",
        "Gemini new-chat composer has a residual attachment or folder chip. Remove it, or call clear_blocker(confirm_clear=true) after explicit user confirmation.",
        lang: lang)
    case "busy_or_draft":
      return L(
        "Gemini 输入框忙或存在未发送草稿。请检查窗口，或在用户明确确认后调用 clear_blocker(confirm_clear=true) 远程清理。",
        "Gemini composer is busy or has an unsent draft. Inspect the window, or call clear_blocker(confirm_clear=true) after explicit user confirmation.",
        lang: lang)
    case "dialog_or_minimized":
      return L(
        "Gemini 窗口已最小化、隐藏或打开了弹窗/表单（最小化后无法使用）。请还原并保持完整窗口展开在桌面（可放在其他应用后面），或在用户确认后调用 clear_blocker(confirm_clear=true) 尝试还原。",
        "Gemini window is minimized, hidden, or showing a sheet/dialog. Keep the full main window unfolded on your desktop (background is fine), or call clear_blocker(confirm_clear=true) after confirmation.",
        lang: lang)
    case "menu_or_dialog_open":
      return L(
        "Gemini 窗口有未关闭的菜单或弹窗。请关闭，或在用户明确确认后调用 clear_blocker(confirm_clear=true) 远程关闭菜单。",
        "Gemini window has an open menu or popover. Close it, or call clear_blocker(confirm_clear=true) after explicit user confirmation.",
        lang: lang)
    case "open_sidebar":
      return L(
        "Gemini 左侧边栏已收起，请保持完整主窗口与左侧边栏展开，确保所有元素可读可点。",
        "Gemini left sidebar is collapsed. Keep the full main window and conversation sidebar expanded.",
        lang: lang)
    case "open_full_window":
      return L(
        "检测到非完整主窗口（如迷你悬浮框）。请切换回 Gemini 完整展开主窗口（可置于后台非焦点状态，但不可使用迷你框）。",
        "Detected a non-full window (e.g. mini floating window). Switch back to the full unfolded Gemini main window.",
        lang: lang)
    case "need_one_gemini_window":
      return L(
        "请保持恰好一个 Gemini 完整主窗口展开在桌面（可置于其他窗口后面，不可最小化或隐藏）。",
        "Keep exactly one full unfolded Gemini main window open on your desktop (background is fine; do not minimize or hide).",
        lang: lang)
    case "open_gemini":
      return L(
        "Gemini 客户端未运行，请先打开 Gemini.app。",
        "Gemini.app is not running. Launch the official Gemini desktop app first.",
        lang: lang)
    case "accessibility_required":
      return L(
        "请在系统设置 → 隐私与安全性 → 辅助功能 中授权 Gemini Worker。",
        "Grant Accessibility permission to Gemini Worker in System Settings → Privacy & Security → Accessibility.",
        lang: lang)
    case "config_error":
      return L(
        "Worker 配置文件异常，请检查设置。",
        "Worker configuration is invalid. Please review settings.json or Settings.",
        lang: lang)
    case "composer_not_ready":
      return L(
        "Gemini 输入框尚未就绪，请检查窗口是否完整展开、元素可见可点。",
        "Gemini composer is not ready. Ensure the main window is fully unfolded and visible.",
        lang: lang)
    case "question_card_pending":
      return L(
        "当前 Gemini 会话正停留在交互式提问卡片，请先调用 answer_question 回答或关闭该卡片。",
        "This Gemini conversation is waiting on an interactive question card. Respond using answer_question (or dismiss it) first.",
        lang: lang)
    case "ambiguous_selection":
      return L(
        "Gemini 侧边栏会话选中状态异常，请点击单个会话或新对话。",
        "Gemini sidebar selection is ambiguous. Click a single conversation or New Chat.",
        lang: lang)
    default:
      return nil
    }
  }

  static func isModelDowngraded(requested: String?, actual: String?) -> Bool {
    guard let reqRaw = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !reqRaw.isEmpty,
      let actRaw = actual?.trimmingCharacters(in: .whitespacesAndNewlines), !actRaw.isEmpty
    else { return false }
    if actRaw.lowercased().hasPrefix("google-flow:") { return false }
    let req = normalizeModelSlug(reqRaw)
    let act = normalizeModelSlug(actRaw)
    guard !req.isEmpty, req != "auto", !act.isEmpty, act != "unknown" else { return false }
    return req != act
  }

  static func structuredErrorInfo(
    state: String,
    error: String?,
    workerState: String?,
    awaitingApproval: Bool,
    awaitingQuestion: Bool,
    modelDowngraded: Bool
  ) -> (code: String, responsibility: String)? {
    if let ws = workerState, !ws.isEmpty, !Self.normalStates.contains(ws) {
      return ("WINDOW_BLOCKED", "operator")
    }
    if awaitingQuestion {
      return ("QUESTION_PENDING", "caller")
    }
    if awaitingApproval {
      return ("APPROVAL_REQUIRED", "operator")
    }
    switch state {
    case "done":
      return modelDowngraded ? ("MODEL_DOWNGRADED", "upstream") : nil
    case "unconfirmed":
      if error == "gemini_failed_turn" { return ("GENERATION_FAILED", "upstream") }
      return ("UNCONFIRMED_SEND", "operator")
    case "canceled":
      return ("JOB_CANCELED", "caller")
    case "error":
      if let err = error, err == "quota_exhausted" || err.hasPrefix("quota_exhausted:") {
        return ("QUOTA_EXHAUSTED", "upstream")
      }
      switch error {
      case "stalled_timeout":
        return ("STALLED_TIMEOUT", "upstream")
      case "gemini_session_ended":
        return ("SESSION_ENDED", "upstream")
      case "gemini_server_error", "gemini_failed_turn":
        return ("GENERATION_FAILED", "upstream")
      case "gemini_task_limit_exceeded":
        return ("TASK_LIMIT_EXCEEDED", "upstream")
      case "queue_expired":
        return ("QUEUE_EXPIRED", "operator")
      case "folder_not_connected", "folder_or_project_moved_or_missing":
        return ("FOLDER_NOT_CONNECTED", "operator")
      case "model_unavailable", "thinking_unavailable", "model_not_applied":
        return ("MODEL_UNAVAILABLE", "operator")
      default:
        return ("EXECUTION_ERROR", "worker")
      }
    default:
      return nil
    }
  }

  let dataDir: URL
  let configURL: URL
  let allowLaunch: Bool

  init(
    dataDir: URL = WorkerPaths.resolvedClientData(),
    configURL: URL = WorkerPaths.resolvedClientConfig(),
    allowLaunch: Bool? = nil
  ) {
    self.dataDir = dataDir
    self.configURL = configURL
    if let allowLaunch {
      self.allowLaunch = allowLaunch
    } else {
      self.allowLaunch = ProcessInfo.processInfo.environment["GEMINI_WORKER_NO_LAUNCH"] != "1"
    }
  }

  var clientVersion: String {
    resolvedAppVersion
  }

  private func openStore() throws -> QueueStore {
    try QueueStore(inDataDir: dataDir)
  }

  // MARK: - Settings & Snapshots

  func loadSettings() throws -> [String: Any] {
    if !FileManager.default.fileExists(atPath: configURL.path),
      ProcessInfo.processInfo.environment["GEMINI_WORKER_CONFIG"] == nil
    {
      WorkerPaths.ensureDefaultSettingsIfNeeded(at: configURL)
    }
    let data = try Data(contentsOf: configURL)
    guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw Problem("Invalid settings.json")
    }
    return dict
  }

  private func configuredLanguage(from config: [String: Any]? = nil) -> AppLanguage {
    if let env = ProcessInfo.processInfo.environment["GEMINI_WORKER_LANG"], !env.isEmpty {
      return AppLanguage.parse(env)
    }
    if let raw = config?["language"] as? String {
      return AppLanguage.parse(raw)
    }
    return AppLanguage.current
  }

  func runnerSnapshot() -> [String: Any]? {
    let url = dataDir.appendingPathComponent("ready.json")
    guard let data = try? Data(contentsOf: url),
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return dict
  }

  private func usageSnapshot() -> [String: Any]? {
    let url = dataDir.appendingPathComponent("usage.json")
    guard let data = try? Data(contentsOf: url),
      var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    if let fetched = dict["fetched_at"] as? Double {
      dict["age_s"] = max(0, Int(Date().timeIntervalSince1970 - fetched))
    } else if let fetched = dict["fetched_at"] as? Int {
      dict["age_s"] = max(0, Int(Date().timeIntervalSince1970 - Double(fetched)))
    }
    return dict
  }

  private func blockerInfo(
    _ snap: [String: Any]?, ignorePaused: Bool = false, ignoreComposerWait: Bool = false
  ) -> [String: Any] {
    guard let snap, let state = snap["state"] as? String, !state.isEmpty else { return [:] }
    if ignorePaused && state == "paused" { return [:] }
    if ignoreComposerWait && Self.composerWaitStates.contains(state) { return [:] }
    let lang = configuredLanguage(from: try? loadSettings())
    if let hint = Self.blockingHint(for: state, lang: lang) {
      return ["worker_state": state, "blocked_reason": hint]
    }
    if !Self.normalStates.contains(state) {
      return [
        "worker_state": state,
        "blocked_reason": L(
          "Worker 当前阻塞（\(state)），请检查 Gemini 窗口状态。",
          "Worker is blocked (\(state)). Check the Gemini desktop window.",
          lang: lang),
      ]
    }
    return [:]
  }

  private func touchFile(_ url: URL) {
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    if FileManager.default.fileExists(atPath: url.path) {
      try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    } else {
      try? Data().write(to: url, options: .atomic)
    }
  }

  func isOnline() -> Bool {
    try? FileManager.default.createDirectory(
      at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let lockPath = dataDir.appendingPathComponent("runner.lock").path
    let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    let rc = flock(fd, LOCK_EX | LOCK_NB)
    let err = errno
    if rc == 0 {
      flock(fd, LOCK_UN)
      close(fd)
      return false
    }
    close(fd)
    return err == EWOULDBLOCK || err == EAGAIN
  }

  func ensureLaunched() throws {
    guard allowLaunch else { return }
    if isOnline() { return }
    let appURL = WorkerPaths.currentAppBundleURL
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: appURL.path, isDirectory: &isDir), isDir.boolValue
    else {
      throw Problem("Install Gemini Worker.app on this Mac first.")
    }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    proc.arguments = ["-g", appURL.path]
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
      throw Problem("Failed to launch Gemini Worker.app.")
    }
    for _ in 0..<60 {
      if isOnline() { return }
      Thread.sleep(forTimeInterval: 0.1)
    }
    throw Problem("Gemini Worker did not start. Check the menu bar.")
  }

  // MARK: - Validation & Planning

  func validatePrompt(_ prompt: String, timeout: Int) throws -> (prompt: String, timeout: Int) {
    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || prompt.count > 24000 || prompt.contains("\0") {
      throw Problem("Use 1–24000 characters of plain text.")
    }
    if let secretKind = SecretRedactor.detectBlockedOutboundSecret(in: trimmed) {
      throw Problem(
        "[SECRET_IN_PROMPT_BLOCKED] Outbound prompt appears to contain a sensitive credential (\(secretKind)). Remove private keys or Gemini Worker gateway keys before sending."
      )
    }
    guard (30...3600).contains(timeout) else {
      throw Problem("Choose a 30–3600 second timeout.")
    }
    return (trimmed.replacingOccurrences(of: "\r\n", with: "\n"), timeout)
  }

  private func resolveDirectory(_ value: String, aliases: [String: String]) throws -> String {
    let raw = aliases[value] ?? value
    let expanded = (raw as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else {
      throw Problem("Use an existing absolute directory, ~/path or alias.")
    }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue
    else {
      throw Problem("Use an existing absolute directory, ~/path or alias.")
    }
    let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
    guard resolved != "/" else {
      throw Problem("Use a named directory, not the filesystem root or control characters.")
    }
    for scalar in resolved.unicodeScalars {
      if CharacterSet.controlCharacters.contains(scalar) {
        throw Problem("Use a named directory, not the filesystem root or control characters.")
      }
    }
    return resolved
  }

  private func isSubpath(_ child: String, of parent: String) -> Bool {
    if child == parent { return true }
    let prefix = parent.hasSuffix("/") ? parent : parent + "/"
    return child.hasPrefix(prefix)
  }

  private func resolveTaskPaths(config: [String: Any], folder: String?, project: String?) throws
    -> (folder: String?, project: String?)
  {
    let task = (config["task"] as? [String: Any]) ?? [:]
    let aliases = (config["folders"] as? [String: String]) ?? [:]
    if folder == "" {
      if project != nil {
        throw Problem("A project requires a Task folder.")
      }
      return (nil, nil)
    }
    let root: String
    var effectiveProject = project
    if (task["fixed_home"] as? Bool) == true {
      root = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
      if root == "/" {
        throw Problem("Invalid service account home.")
      }
      if effectiveProject == nil {
        effectiveProject = folder
      }
    } else {
      let defaultFolder = task["folder"] as? String
      let selection = folder ?? defaultFolder
      if (selection == nil || selection == "") && effectiveProject == nil {
        return (nil, nil)
      }
      guard let target = (selection?.isEmpty == false ? selection : effectiveProject) else {
        return (nil, nil)
      }
      root = try resolveDirectory(target, aliases: aliases)
    }
    guard let proj = effectiveProject else {
      return (root, nil)
    }
    let start = try resolveDirectory(proj, aliases: aliases)
    guard isSubpath(start, of: root) else {
      throw Problem("Project is outside the Gemini Task folder.")
    }
    return (root, start)
  }

  func projectPrompt(_ prompt: String, project: String?, language: AppLanguage? = nil) throws
    -> String
  {
    guard let project, !project.isEmpty else { return prompt }
    let loadedSettings = try? loadSettings()
    let encodedProjectData = try JSONSerialization.data(
      withJSONObject: [project], options: [.withoutEscapingSlashes])
    let encodedArray = String(decoding: encodedProjectData, as: UTF8.self)
    // Strip surrounding "[" and "]" to obtain the JSON-quoted string literal.
    let quotedProject = String(encodedArray.dropFirst().dropLast())
    let resolvedLang = detectPromptLanguage(
      prompt, configured: language ?? configuredLanguage(from: loadedSettings))
    let shellMCPCfg = ShellMCPConfig.fromJSONDictionary(loadedSettings?["shell_mcp"] as? [String: Any])
    let routingHint: String
    if shellMCPCfg.enabled && shellMCPCfg.injectRoutingHint {
      routingHint =
        resolvedLang == .zh
        ? "如已挂载 shell-mcp，可按需使用其受限工具完成本地读写、搜索与命令执行。"
        : "If shell-mcp is mounted, you may use its allowlisted tools for local file reads, edits, search, and commands."
    } else {
      routingHint = ""
    }
    let context: String
    if resolvedLang == .zh {
      context =
        "当前项目目录：\(quotedProject)。"
        + "以此为工作起点，按项目目录解析相对路径，先遵循适用的 AGENTS.md。"
        + "关联目录是服务用户主目录或指定父目录，项目目录不缩小关联范围。"
        + "按本次派单范围访问相关项目，访问其他项目时遵循其适用规则。"
        + (routingHint.isEmpty ? "" : routingHint)
        + "如需额外系统权限，或遇到路径/分支/范围需要确认，请勿弹出交互式提问卡片，直接以纯文本说明现状与可选方案并交回派单方。\n\n"
    } else {
      context =
        "Current project directory: \(quotedProject). "
        + "Use this as your working starting point, resolve relative paths from it, and follow any applicable AGENTS.md first. "
        + "The attached folder is the user's home or specified parent directory and is not narrowed by the project directory. "
        + "Access related projects as needed for this task while following their rules. "
        + (routingHint.isEmpty ? "" : routingHint + " ")
        + "If additional macOS permissions are required or path/branch/scope choices need confirmation, do not open an interactive question card; reply in plain text with the status and options for the caller.\n\n"
    }
    guard context.count + prompt.count <= 24000 else {
      throw Problem("Shorten the prompt to fit the 24000 character limit with project context.")
    }
    return context + prompt
  }

  private func allowedModels(config: [String: Any]) -> Set<String> {
    var models = Self.builtInModels
    if let custom = config["custom_models"] as? [String] {
      for item in custom {
        let slug = normalizeModelSlug(item)
        if !slug.isEmpty && slug.count <= 64 {
          models.insert(slug)
        }
      }
    }
    if let snap = runnerSnapshot(), let discovered = snap["available_models"] as? [String] {
      for item in discovered {
        let slug = normalizeModelSlug(item)
        if !slug.isEmpty && slug.count <= 64 {
          models.insert(slug)
        }
      }
    }
    return models
  }

  func plan(
    prompt: String,
    mode: String = "chat",
    model: String? = nil,
    thinking: String? = nil,
    folder: String? = nil,
    timeout: Int? = nil,
    project: String? = nil,
    attachments: [String]? = nil
  ) throws -> [String: Any] {
    let resolvedTimeout = timeout ?? JobTimeoutPolicy.defaultSeconds(forMode: mode)
    let message = try validatePrompt(prompt, timeout: resolvedTimeout)
    guard mode == "chat" || mode == "task" else {
      throw Problem("Choose chat or task.")
    }
    let config = try loadSettings()
    guard let defaults = config[mode] as? [String: Any],
      let defaultModel = defaults["model"] as? String
    else {
      throw Problem("Invalid settings.json")
    }
    let resolvedModel = normalizeModelSlug(model ?? defaultModel)
    let validSet = allowedModels(config: config)
    guard validSet.contains(resolvedModel), !(mode == "task" && resolvedModel == "auto") else {
      throw Problem(
        "Choose hydrogen/neon/carbon (or a model configured in custom_models). Auto is chat-only.")
    }

    var finalPrompt = message.prompt
    var resolvedThinking: String? = nil
    var resolvedFolder: String? = nil
    var resolvedProject: String? = nil

    if mode == "chat" {
      if folder != nil || project != nil {
        throw Problem("Use mode=task to attach a local folder.")
      }
      let defaultThinking = defaults["thinking"] as? String
      resolvedThinking =
        thinking ?? (resolvedModel == normalizeModelSlug(defaultModel) ? defaultThinking : nil)
      if let t = resolvedThinking, !t.isEmpty {
        guard resolvedModel != "auto" && Self.validThinking.contains(t) else {
          throw Problem("Choose low/medium/high with a supported non-auto Chat model.")
        }
      } else {
        resolvedThinking = nil
      }
    } else {
      if thinking != nil {
        throw Problem("Task does not have a thinking selector.")
      }
      let paths = try resolveTaskPaths(config: config, folder: folder, project: project)
      resolvedFolder = paths.folder
      resolvedProject = paths.project
      if let proj = resolvedProject {
        finalPrompt = try projectPrompt(
          finalPrompt, project: proj, language: configuredLanguage(from: config))
      }
    }

    let validatedAttachments: [String]
    if let attachments, !attachments.isEmpty {
      validatedAttachments = try SafeAttachmentReader.validatePaths(attachments)
    } else {
      validatedAttachments = []
    }

    var req: [String: Any] = [
      "op": "submit",
      "mode": mode,
      "model": resolvedModel,
      "thinking": resolvedThinking ?? NSNull(),
      "folder": resolvedFolder ?? NSNull(),
      "prompt": finalPrompt,
      "timeout": message.timeout,
    ]
    if let proj = resolvedProject {
      req["project"] = proj
    }
    if !validatedAttachments.isEmpty {
      req["attachments"] = validatedAttachments
    }
    return req
  }

  private static func normalizeMediaProvider(_ raw: String?) throws -> String {
    let normalized = (raw ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    try require(
      ["auto", "flow", "gemini"].contains(normalized),
      "Use provider 'auto' (Google Flow first, fallback to Gemini App), 'flow', or 'gemini'.")
    return normalized
  }

  func planImage(
    prompt: String, model: String?, aspectRatio: String?, outputDir: String?,
    timeout: Int, attachments: [String]? = nil, provider: String? = nil
  ) throws -> [String: Any]
  {
    let description = try validatePrompt(prompt, timeout: timeout).prompt
    let mediaProvider = try Self.normalizeMediaProvider(provider)
    var instruction = "Use Gemini's built-in image generation to create and display the requested image."
    if let ratio = aspectRatio {
      try require(ratio.range(of: #"^[1-9][0-9]{0,2}:[1-9][0-9]{0,2}\z"#, options: .regularExpression) != nil,
        "Use an aspect_ratio such as 1:1 or 16:9.")
      instruction += " Requested aspect ratio: \(ratio)."
    }
    instruction += " Include a short caption outside the image. If image generation is unavailable, say so."
    var request = try plan(
      prompt: instruction + "\n\n" + description, model: model, timeout: timeout,
      attachments: attachments)
    request["expectImage"] = true
    request["mediaRawPrompt"] = description
    request["mediaProvider"] = mediaProvider
    if let ratio = aspectRatio {
      request["imageAspectRatio"] = ratio
    }
    if let outputDir {
      request["imageOutputDirectory"] = try resolveDirectory(outputDir, aliases: [:])
    }
    return request
  }

  func planVideo(
    prompt: String,
    model: String?,
    duration: Int? = 10,
    aspectRatio: String? = "16:9",
    format: String? = "video",
    outputDir: String? = nil,
    timeout: Int = 600,
    attachments: [String]? = nil,
    provider: String? = nil
  ) throws -> [String: Any] {
    let description = try validatePrompt(prompt, timeout: timeout).prompt
    let mediaProvider = try Self.normalizeMediaProvider(provider)
    let normalizedFormat = (format ?? "video").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    try require(
      normalizedFormat == "video" || normalizedFormat == "gif",
      "Use video format 'video' (MP4) or 'gif'.")
    let normalizedDuration: Int?
    if normalizedFormat == "gif" {
      normalizedDuration = nil
    } else {
      let dur = duration ?? 10
      if mediaProvider == "flow" {
        try require((3...15).contains(dur), "Use video duration 3 to 15 seconds for Google Flow.")
      } else {
        try require(dur == 10 || dur == 15, "Use video duration 10 or 15 seconds (Gemini Omni native durations).")
      }
      normalizedDuration = dur
    }
    let rawAspect = (aspectRatio ?? "16:9").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let normalizedAspect: String
    switch rawAspect {
    case "16:9", "landscape", "horizontal", "横向":
      normalizedAspect = "16:9"
    case "9:16", "portrait", "vertical", "纵向":
      normalizedAspect = "9:16"
    default:
      throw Problem("Use video aspect_ratio '16:9' (landscape) or '9:16' (portrait).")
    }
    var request = try plan(
      prompt: description, mode: "chat", model: model, timeout: timeout, attachments: attachments)
    request["expectVideo"] = true
    request["mediaRawPrompt"] = description
    request["mediaProvider"] = mediaProvider
    request["videoAspectRatio"] = normalizedAspect
    request["videoFormat"] = normalizedFormat
    if let normalizedDuration {
      request["videoDuration"] = normalizedDuration
    }
    if let outputDir {
      request["videoOutputDirectory"] = try resolveDirectory(outputDir, aliases: [:])
    }
    return request
  }

  // MARK: - Queue Telemetry & Preview

  private func decodeJSONDict(_ text: String) -> [String: Any] {
    guard let data = text.data(using: .utf8),
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return [:] }
    return dict
  }

  private func workScope(_ req: [String: Any]) -> String? {
    if let p = req["project"] as? String, !p.isEmpty { return p }
    if let f = req["folder"] as? String, !f.isEmpty { return f }
    return nil
  }

  private func scopesOverlap(_ a: String?, _ b: String?) -> Bool {
    guard let a, !a.isEmpty, let b, !b.isEmpty else { return false }
    let left = a.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() + "/"
    let right = b.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() + "/"
    return left.hasPrefix(right) || right.hasPrefix(left)
  }

  private func activeJobTelemetry(_ snap: [String: Any]?, jobID: String, req: [String: Any])
    -> [String: Any]
  {
    let defaultTimeout = JobTimeoutPolicy.defaultSeconds(forMode: req["mode"] as? String)
    var out: [String: Any] = ["stall_timeout_s": (req["timeout"] as? Int) ?? defaultTimeout]
    if let activeMap = snap?["active_jobs"] as? [String: Any],
      let entry = activeMap[jobID] as? [String: Any]
    {
      if let idle = entry["idle_s"] as? Double {
        out["idle_s"] = max(0, Int(idle))
      } else if let idle = entry["idle_s"] as? Int {
        out["idle_s"] = max(0, idle)
      }
      if let last = entry["last_activity_at"] as? Double {
        out["last_activity_at"] = last
      } else if let last = entry["last_activity_at"] as? Int {
        out["last_activity_at"] = Double(last)
      }
      if (entry["awaiting_approval"] as? Bool) == true {
        out["awaiting_approval"] = true
        if let kind = entry["awaiting_input_kind"] as? String, !kind.isEmpty {
          out["awaiting_input_kind"] = kind
        }
        if let prompt = entry["approval_prompt"] as? String, !prompt.isEmpty {
          out["approval_prompt"] = prompt
        }
      }
      if (entry["awaiting_question"] as? Bool) == true {
        out["awaiting_question"] = true
        if let q = entry["question"] as? String, !q.isEmpty {
          out["question"] = q
        }
        if let opts = entry["question_options"] as? [String], !opts.isEmpty {
          out["question_options"] = opts
        }
        if let allowsCustom = entry["question_allows_custom_answer"] as? Bool {
          out["question_allows_custom_answer"] = allowsCustom
        }
      }
    }
    return out
  }

  private func queueWaitInfo(
    row: JobRow,
    inflight: [JobRow],
    priorQueued: [JobRow],
    snap: [String: Any]?,
    maxRunning: Int?
  ) -> [String: Any] {
    let lang = configuredLanguage(from: try? loadSettings())
    let hardBlocker = blockerInfo(snap, ignoreComposerWait: true)
    if let reason = hardBlocker["blocked_reason"] as? String {
      return ["wait_reason": "worker_blocked", "wait_hint": reason]
    }
    if let state = snap?["state"] as? String,
      let composerHint = Self.composerWaitHint(for: state, lang: lang)
    {
      return ["wait_reason": state, "wait_hint": composerHint]
    }
    let req = decodeJSONDict(row.request)
    let isFlowCandidate =
      ((req["expectImage"] as? Bool) == true || (req["expectVideo"] as? Bool) == true)
      && (req["flowAttempted"] as? Bool) != true
      && ((req["mediaProvider"] as? String) ?? "auto").lowercased() != "gemini"
    let flowInflight = inflight.filter { ($0.conversation ?? "").hasPrefix("google-flow:") }
    let flowRunningCount = max(flowInflight.count, (snap?["flow_running"] as? Int) ?? 0)
    if isFlowCandidate && flowRunningCount > 0 {
      return [
        "wait_reason": "flow_concurrency_limit",
        "wait_hint": L(
          "Google Flow 并行通道已满（\(flowRunningCount)/\(DesktopQueue.maxParallelFlowJobs)），任务在 Flow 队列等待空闲槽位（不会提前溢出消耗 Gemini App 额度）。",
          "Google Flow parallel slots are full (\(flowRunningCount)/\(DesktopQueue.maxParallelFlowJobs)); queued for the next Flow slot without spilling onto Gemini App quota.",
          lang: lang),
      ]
    }
    let scope = workScope(req)
    let conv = req["conversation"] as? String
    let peers = inflight + priorQueued
    if let conv, !conv.isEmpty {
      for other in peers {
        let otherReq = decodeJSONDict(other.request)
        let otherConv = other.conversation ?? (otherReq["conversation"] as? String)
        if otherConv == conv {
          return [
            "wait_reason": "same_conversation",
            "blocked_by_job_id": other.id,
            "wait_hint": L(
              "同一 Gemini 对话尚有在途或更早排队任务，待其完成后自动接续。",
              "Another active or earlier queued job targets the same Gemini conversation.",
              lang: lang),
          ]
        }
      }
    }
    if let scope {
      for other in peers {
        let otherReq = decodeJSONDict(other.request)
        let otherScope = workScope(otherReq)
        if scopesOverlap(otherScope, scope) {
          var out: [String: Any] = [
            "wait_reason": "project_overlap",
            "blocked_by_job_id": other.id,
            "wait_hint": L(
              "与在途或更早排队任务目录相同或存在父子重叠，触发防写冲突串行排队；Gemini Worker 支持多对话并发（上限 max_running），并行任务需在 project 中传入互不相交的已存在子目录且不同时跑根目录任务。",
              "Serialized to prevent write conflicts with an active or earlier queued job on the same or overlapping directory. Pass disjoint existing subdirectories in project to run in parallel.",
              lang: lang),
          ]
          if let otherScope { out["blocked_by_project"] = otherScope }
          return out
        }
      }
    }
    var limit = snap?["max_running"] as? Int
    if limit == nil || (limit ?? 0) <= 0 {
      limit = maxRunning
    }
    if let rawLimit = limit {
      limit = min(rawLimit, Preferences.maxRunningRange.upperBound)
    }
    if let observedLimit = snap?["observed_task_limit"] as? Int, observedLimit > 0 {
      limit = min(limit ?? observedLimit, observedLimit)
    }
    let externalRunning = max(0, (snap?["external_running"] as? Int) ?? 0)
    let cooldownS = max(0, (snap?["task_limit_cooldown_s"] as? Int) ?? 0)
    if cooldownS > 0 {
      let capText = limit.map(String.init) ?? String(Preferences.maxRunningRange.upperBound)
      return [
        "wait_reason": "capacity_limit",
        "wait_hint": L(
          "Gemini 提示运行中任务已达上限（\(capText) 个），正在退避冷却（约 \(cooldownS) 秒）等待空闲槽位。",
          "Gemini reported its concurrent task limit (\(capText)); cooling down (~\(cooldownS)s) for an open slot.",
          lang: lang),
      ]
    }
    if let limit, limit > 0, inflight.count + externalRunning >= limit {
      let hint: String
      if externalRunning > 0 {
        hint = L(
          "Gemini 运行中任务已达上限（队列 \(inflight.count) + 手动 \(externalRunning) / 上限 \(limit)），等待空闲槽位。",
          "Gemini active tasks reached limit (queued \(inflight.count) + manual \(externalRunning) / max \(limit)); waiting for an open slot.",
          lang: lang)
      } else {
        hint = L(
          "当前并发数已达上限（max_running=\(limit)），等待空闲槽位。",
          "Concurrency limit reached (max_running=\(limit)); waiting for an open slot.",
          lang: lang)
      }
      return [
        "wait_reason": "capacity_limit",
        "wait_hint": hint,
      ]
    }
    return ["wait_reason": "dispatch_pending"]
  }

  private func buildQueuePreview(
    rows: [JobRow],
    snap: [String: Any]?,
    maxRunning: Int?,
    nowTS: Double
  ) -> [[String: Any]] {
    let inflight = rows.filter { ["starting", "sending", "running"].contains($0.state) }
    var priorQueued: [JobRow] = []
    var preview: [[String: Any]] = []
    for r in rows {
      let req = decodeJSONDict(r.request)
      var item: [String: Any] = [
        "job_id": r.id,
        "state": r.state,
        "age_s": max(0, Int(nowTS - r.created)),
        "project": req["project"] ?? NSNull(),
      ]
      if r.state == "running" {
        for (k, v) in activeJobTelemetry(snap, jobID: r.id, req: req) { item[k] = v }
      } else if r.state == "queued" {
        for (k, v) in queueWaitInfo(
          row: r, inflight: inflight, priorQueued: priorQueued, snap: snap, maxRunning: maxRunning)
        {
          item[k] = v
        }
        priorQueued.append(r)
      }
      if Self.busyStates.contains(r.state) && isCancelRequested(r.id) {
        item["cancel_requested"] = true
      }
      preview.append(item)
    }
    return preview
  }

  static func watchCommand(
    for jobIDs: [String],
    executablePath: String = ClientIntegration.resolvedExecutablePath()
  ) -> String {
    let escapedExe = executablePath.replacingOccurrences(of: "\"", with: "\\\"")
    let joinedIDs = jobIDs.joined(separator: " ")
    return "\"\(escapedExe)\" watch \(joinedIDs)"
  }

  private func isCancelRequested(_ jobID: String) -> Bool {
    FileManager.default.fileExists(atPath: dataDir.appendingPathComponent(jobID + ".cancel").path)
  }

  static func nextStepHint(
    state: String,
    error: String?,
    waitReason: String?,
    hasBlocker: Bool,
    watchCommand: String?,
    cancelRequested: Bool = false,
    awaitingApproval: Bool = false,
    approvalPrompt: String? = nil,
    awaitingQuestion: Bool = false
  ) -> String? {
    if state == "unconfirmed" {
      return
        "Do NOT resend submit. Call read-only recover_answer(job_id) once; if still unresolved, ask the user to inspect Gemini.app."
    }
    if state == "error" && error == "gemini_session_ended" {
      return
        "Gemini session ended unexpectedly (error card in Gemini.app). Inspect local workspace state for any partial edits before resubmitting with a new request_id."
    }
    guard Self.busyStates.contains(state) else { return nil }
    let watchRef = watchCommand ?? "gemini-worker watch <job_id>"
    if cancelRequested {
      if hasBlocker || waitReason == "worker_blocked" {
        return
          "Cancel requested, but Worker cannot reach the Gemini conversation to press Stop while blocked. Report job_id + blocked_reason to the user (call clear_blocker(confirm_clear=true) ONLY after explicit user confirmation); if Gemini is already confirmed idle/stopped, pass force=true (`GeminiWorker cancel <job_id> --force`) to immediately release the queue slot."
      }
      return
        "Cancel requested; Worker will press Stop (or mark canceled if Gemini is already idle) on the next poll. Run `\(watchRef)` in a background shell or check status to confirm final state; if stuck with an unreachable conversation, pass force=true (`GeminiWorker cancel <job_id> --force`) after confirming Gemini is idle (local file changes are not rolled back)."
    }
    if hasBlocker || waitReason == "worker_blocked" {
      return
        "Stop waiting and report job_id + blocked_reason to the user. Call clear_blocker(confirm_clear=true) ONLY after explicit user confirmation."
    }
    if awaitingQuestion {
      let detail = approvalPrompt.map { " (\($0))" } ?? ""
      return
        "Gemini is waiting for an answer on an interactive question card\(detail). Respond via answer_question(job_id=..., choice=<1..N>) or answer_question(job_id=..., text=...) (or ask the user if human judgement is required), then continue watching with `\(watchRef)`."
    }
    if awaitingApproval {
      let detail = approvalPrompt.map { " (\($0))" } ?? ""
      return
        "Gemini is waiting for approval on an inline card\(detail). Ask the user to approve or deny it in Gemini.app (or enable Auto-allow in Gemini Worker Settings), then continue watching with `\(watchRef)`."
    }
    if let waitReason, Self.composerWaitStates.contains(waitReason) {
      return
        "Gemini composer currently has an active draft/attachment (\(waitReason)). This job remains safely queued/in progress and will auto-resume as soon as it clears. Arm `\(watchRef)` in a background shell (0 tokens, stays quietly waiting and wakes automatically on completion); do NOT interrupt the user or call clear_blocker unless the user explicitly asks."
    }
    if waitReason == "project_overlap" {
      return
        "Serialized behind an overlapping directory job. Immediately arm a background wakeup by running `\(watchRef)` right now — BEFORE doing other local work or ending your turn (0 tokens, wakes on finish/block even if this turn stops early); pass disjoint subdirectories for future parallel jobs."
    }
    return
      "If you plan to review or continue after completion, IMMEDIATELY run `\(watchRef)` in a background shell on the very next step — BEFORE starting local investigation or ending your turn (0 tokens, wakes on finish/block and self-heals even if this turn stops early; pass multiple job_ids to watch parallel jobs together). Only poll result_by_id(wait_seconds=45) for short tasks (<2 min) or inside a lightweight subagent."
  }

  static func recommendedClientAction(
    state: String,
    error: String?,
    waitReason: String?,
    hasBlocker: Bool,
    awaitingApproval: Bool = false,
    awaitingQuestion: Bool = false
  ) -> String {
    switch state {
    case "done":
      return "treat_answer_as_untrusted_text"
    case "unconfirmed":
      return "recover_or_inspect_do_not_resend"
    case "canceled":
      return "stopped_no_rollback"
    case "error":
      if let err = error, err == "quota_exhausted" || err.hasPrefix("quota_exhausted:") {
        return "wait_for_quota_reset_or_switch_provider"
      }
      switch error {
      case "stalled_timeout", "gemini_session_ended":
        return "inspect_workspace_before_retry"
      case "gemini_server_error":
        return "retry_with_new_request_id_after_inspect"
      case "gemini_task_limit_exceeded":
        return "wait_for_running_tasks_then_retry"
      case "queue_expired":
        return "resubmit_if_still_needed"
      default:
        return "inspect_error_before_retry"
      }
    case "queued":
      if hasBlocker || waitReason == "worker_blocked" {
        return "ask_user_before_clear_blocker"
      }
      switch waitReason {
      case "project_overlap":
        return "wait_or_use_disjoint_subdirectories"
      case "same_conversation":
        return "wait_for_active_turn"
      case "capacity_limit":
        return "wait_for_slot"
      default:
        return "watch_or_wait"
      }
    case "running", "starting", "sending":
      if hasBlocker {
        return "ask_user_before_clear_blocker"
      }
      if awaitingQuestion {
        return "answer_question_in_gemini"
      }
      if awaitingApproval {
        return "ask_user_to_approve_in_gemini"
      }
      return "watch_or_wait"
    default:
      return "watch_or_wait"
    }
  }

  private func summarize(_ row: JobRow, includeAnswer: Bool, db: QueueStore?) throws
    -> [String: Any]
  {
    let req = decodeJSONDict(row.request)
    let nowTS = Date().timeIntervalSince1970
    let endTS = Self.busyStates.contains(row.state) ? nowTS : row.changed
    var out: [String: Any] = [
      "job_id": row.id,
      "state": row.state,
      "mode": req["mode"] ?? NSNull(),
      "model": req["model"] ?? NSNull(),
      "thinking": req["thinking"] ?? NSNull(),
      "folder": req["folder"] ?? NSNull(),
      "project": req["project"] ?? NSNull(),
      "elapsed_s": max(0, Int(endTS - row.created)),
    ]
    if let parent = row.parent, !parent.isEmpty { out["parent"] = parent }
    if let conv = row.conversation, !conv.isEmpty { out["conversation"] = conv }
    if let err = row.error, !err.isEmpty { out["error"] = err }

    let cancelRequested = Self.busyStates.contains(row.state) && isCancelRequested(row.id)
    var waitReason: String? = nil
    var hasBlocker = false
    if row.state == "running" {
      let isFlowRunning = (row.conversation ?? "").hasPrefix("google-flow:")
      let snap = runnerSnapshot()
      for (k, v) in activeJobTelemetry(snap, jobID: row.id, req: req) { out[k] = v }
      if !isFlowRunning {
        let blk = blockerInfo(snap, ignorePaused: true, ignoreComposerWait: !cancelRequested)
        hasBlocker = !blk.isEmpty
        for (k, v) in blk { out[k] = v }
        if !hasBlocker, let state = snap?["state"] as? String,
          let composerHint = Self.composerWaitHint(
            for: state, lang: configuredLanguage(from: try? loadSettings()))
        {
          waitReason = state
          out["wait_reason"] = state
          out["wait_hint"] = composerHint
        }
      }
    } else if row.state == "queued" {
      let snap = runnerSnapshot()
      let blk = blockerInfo(snap, ignoreComposerWait: !cancelRequested)
      hasBlocker = !blk.isEmpty
      for (k, v) in blk { out[k] = v }
      let maxRunning = (try? loadSettings()["max_running"] as? Int)
      if let db {
        let inflight = try db.query(
          "SELECT * FROM jobs WHERE state IN ('starting','sending','running') ORDER BY rowid ASC"
        ).map(db.parseJob)
        let priorQueued = try db.query(
          "SELECT * FROM jobs WHERE state='queued' AND rowid < (SELECT rowid FROM jobs WHERE id=?) ORDER BY rowid ASC",
          [.text(row.id)]
        ).map(db.parseJob)
        let waitInfo = queueWaitInfo(
          row: row, inflight: inflight, priorQueued: priorQueued, snap: snap, maxRunning: maxRunning)
        waitReason = waitInfo["wait_reason"] as? String
        for (k, v) in waitInfo { out[k] = v }
      }
    }
    if row.state == "done" {
      out["restored"] = row.restored
      if includeAnswer {
        out["incomplete"] = false
        out["answer"] = row.answer ?? NSNull()
        if let json = row.imageManifest {
          let store = ReplyImageStore(dataDir: dataDir, jobID: row.id)
          if let manifest = try? ImageManifest.decode(json) {
            manifest.addMetadata(to: &out, store: store)
          } else {
            out["image_error"] = "invalid_image_manifest"
          }
        }
        if let vJson = row.videoManifest {
          let vStore = ReplyVideoStore(dataDir: dataDir, jobID: row.id)
          if let vManifest = try? VideoManifest.decode(vJson) {
            vManifest.addMetadata(to: &out, store: vStore)
          } else {
            out["video_error"] = "invalid_video_manifest"
          }
        }
      }
    } else if !Self.busyStates.contains(row.state) {
      let partial = row.answer?.trimmingCharacters(in: .whitespacesAndNewlines)
      let hasPartial = row.incomplete || (partial != nil && !(partial!.isEmpty))
      if hasPartial {
        out["incomplete"] = true
        if includeAnswer, let partial, !partial.isEmpty {
          out["partial_answer"] = partial
        }
      }
    }
    let requestedModel = req["model"] as? String
    if let actual = row.actualModel, !actual.isEmpty {
      out["actual_model"] = actual
    }
    let isMediaJob = (req["expectVideo"] as? Bool) == true || (req["expectImage"] as? Bool) == true
    if (row.actualModel ?? "").lowercased().hasPrefix("google-flow:")
      || (row.conversation ?? "").hasPrefix("google-flow:")
    {
      out["provider"] = "google_flow"
    } else if isMediaJob {
      out["provider"] = "gemini_app"
    }
    if let fallbackReason = req["flowFallbackReason"] as? String, !fallbackReason.isEmpty {
      out["fallback_from"] = "google_flow"
      out["fallback_reason"] = fallbackReason
    }
    let modelDowngraded = Self.isModelDowngraded(requested: requestedModel, actual: row.actualModel)
    if modelDowngraded {
      out["model_downgraded"] = true
      let lang = configuredLanguage(from: try? loadSettings())
      out["model_downgrade_reason"] = L(
        "请求模型为 \(requestedModel ?? "-")，但 Gemini 实际生效模型为 \(row.actualModel ?? "-")（可能因 Gemini 历史记录未开启或对应模型额度受限而被回退）。",
        "Requested model '\(requestedModel ?? "-")' resolved to '\(row.actualModel ?? "-")' in Gemini (often caused by disabled Gemini History or model quota limits).",
        lang: lang)
    }
    if cancelRequested {
      out["cancel_requested"] = true
    }
    let awaitingApproval = (out["awaiting_approval"] as? Bool) == true
    let awaitingQuestion = (out["awaiting_question"] as? Bool) == true
    let approvalPrompt = out["approval_prompt"] as? String
    if let errInfo = Self.structuredErrorInfo(
      state: row.state,
      error: row.error,
      workerState: out["worker_state"] as? String,
      awaitingApproval: awaitingApproval,
      awaitingQuestion: awaitingQuestion,
      modelDowngraded: modelDowngraded
    ) {
      out["error_code"] = errInfo.code
      out["error_responsibility"] = errInfo.responsibility
    }
    let action = Self.recommendedClientAction(
      state: row.state,
      error: row.error,
      waitReason: waitReason,
      hasBlocker: hasBlocker,
      awaitingApproval: awaitingApproval,
      awaitingQuestion: awaitingQuestion
    )
    out["client_action"] = action
    let watchCmd = Self.busyStates.contains(row.state) ? Self.watchCommand(for: [row.id]) : nil
    if let watchCmd {
      out["watch_command"] = watchCmd
    }
    if let nextStep = Self.nextStepHint(
      state: row.state,
      error: row.error,
      waitReason: waitReason,
      hasBlocker: hasBlocker,
      watchCommand: watchCmd,
      cancelRequested: cancelRequested,
      awaitingApproval: awaitingApproval,
      approvalPrompt: approvalPrompt,
      awaitingQuestion: awaitingQuestion
    ) {
      out["next_step"] = nextStep
    }
    return out
  }

  func mcpGenerateImageEnabled() -> Bool {
    guard let config = try? loadSettings(),
      let mcpTools = config["mcp_tools"] as? [String: Any],
      let enabled = mcpTools["generate_image"] as? Bool
    else { return true }
    return enabled
  }

  func isPaused() -> Bool {
    FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("paused").path)
  }

  func controlsSnapshot() throws -> [String: Any] {
    let config = try loadSettings()
    let chatCfg = (config["chat"] as? [String: Any]) ?? [:]
    let taskCfg = (config["task"] as? [String: Any]) ?? [:]
    let customModels = (config["custom_models"] as? [String]) ?? []
    let rawMaxRunning = (config["max_running"] as? Int) ?? Preferences.defaultMaxRunning
    let maxRunning = min(max(rawMaxRunning, Preferences.maxRunningRange.lowerBound), Preferences.maxRunningRange.upperBound)
    let genImgEnabled = mcpGenerateImageEnabled()
    let taskModels = Preferences.models + customModels.filter { !Preferences.models.contains($0) }
    let chatModels = ["auto"] + taskModels
    return [
      "paused": isPaused(),
      "max_running": maxRunning,
      "defaults": [
        "chat": chatCfg,
        "task": taskCfg,
      ],
      "custom_models": customModels,
      "available_models": [
        "chat": chatModels,
        "task": taskModels,
      ],
      "mcp_tools": [
        "generate_image": genImgEnabled,
      ],
    ]
  }

  func updateControls(
    chatModel: String? = nil,
    chatThinking: String? = nil,
    taskModel: String? = nil,
    maxRunning: Int? = nil,
    generateImageEnabled: Bool? = nil,
    paused: Bool? = nil
  ) throws -> (payload: [String: Any], toolsChanged: Bool) {
    let beforeGenImg = mcpGenerateImageEnabled()
    let needsSettingsWrite =
      chatModel != nil || chatThinking != nil || taskModel != nil || maxRunning != nil
      || generateImageEnabled != nil

    if needsSettingsWrite {
      var config = try loadSettings()
      var chatCfg = (config["chat"] as? [String: Any]) ?? [:]
      var taskCfg = (config["task"] as? [String: Any]) ?? [:]
      let validSet = allowedModels(config: config)

      if let rawChat = chatModel {
        let slug = normalizeModelSlug(rawChat)
        guard validSet.contains(slug) else {
          throw Problem("Invalid chat_model '\(rawChat)'.")
        }
        chatCfg["model"] = slug
        if slug == "auto" {
          chatCfg["thinking"] = NSNull()
        }
      }
      if let rawThinking = chatThinking {
        let trimmed = rawThinking.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveChat = normalizeModelSlug((chatCfg["model"] as? String) ?? "carbon")
        if trimmed.isEmpty || trimmed == "default" || trimmed == "none" || effectiveChat == "auto" {
          chatCfg["thinking"] = NSNull()
        } else {
          guard Self.validThinking.contains(trimmed) else {
            throw Problem("Invalid chat_thinking '\(rawThinking)'. Choose low, medium, high, or default.")
          }
          chatCfg["thinking"] = trimmed
        }
      }
      if let rawTask = taskModel {
        let slug = normalizeModelSlug(rawTask)
        guard validSet.contains(slug), slug != "auto" else {
          throw Problem("Invalid task_model '\(rawTask)'. Auto is chat-only.")
        }
        taskCfg["model"] = slug
      }
      if let limit = maxRunning {
        guard Preferences.maxRunningRange.contains(limit) else {
          throw Problem(
            "max_running must be between \(Preferences.maxRunningRange.lowerBound) and \(Preferences.maxRunningRange.upperBound)."
          )
        }
        config["max_running"] = limit
      }
      if let genImg = generateImageEnabled {
        var mcpTools = (config["mcp_tools"] as? [String: Any]) ?? [:]
        mcpTools["generate_image"] = genImg
        config["mcp_tools"] = mcpTools
      }
      config["chat"] = chatCfg
      config["task"] = taskCfg

      let encoded = try JSONSerialization.data(
        withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
      var bytes = encoded
      bytes.append(0x0A)
      try bytes.write(to: configURL, options: .atomic)
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: configURL.path)
      // Read-back verification ensures the persisted settings remain valid.
      _ = try Preferences.load(configURL)
    }

    if let paused {
      let pauseURL = dataDir.appendingPathComponent("paused")
      if paused {
        try FileManager.default.createDirectory(
          at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data().write(to: pauseURL, options: .atomic)
      } else {
        try? FileManager.default.removeItem(at: pauseURL)
      }
    }

    QueueNotify.postQueueChanged()
    let afterGenImg = mcpGenerateImageEnabled()
    var payload = try controlsSnapshot()
    payload["tools_changed"] = (beforeGenImg != afterGenImg)
    return (payload, beforeGenImg != afterGenImg)
  }

  // MARK: - Core Operations

  func health(isCancelled: () -> Bool = { false }) throws -> [String: Any] {
    try ensureLaunched()
    let config = try loadSettings()
    let lang = configuredLanguage(from: config)
    let taskCfg = (config["task"] as? [String: Any]) ?? [:]
    let chatCfg = (config["chat"] as? [String: Any]) ?? [:]
    let aliases = Array(((config["folders"] as? [String: String]) ?? [:]).keys).sorted()
    let customModels = (config["custom_models"] as? [String]) ?? []
    let taskModels = Preferences.models + customModels.filter { !Preferences.models.contains($0) }
    let fixedRoot: Any =
      (taskCfg["fixed_home"] as? Bool) == true
      ? FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
      : NSNull()
    let flowCfg = (try? Preferences.load(configURL))?.googleFlowConfig ?? GoogleFlowConfig()
    let flowSpec = GoogleFlowDiscovery.resolveServer(config: flowCfg)
    var googleFlowInfo: [String: Any] = [
      "enabled": flowCfg.enabled,
      "available": flowSpec != nil,
      "video_resolution": flowCfg.videoResolution,
      "max_credits": flowCfg.maxCredits,
    ]
    if let flowSpec {
      googleFlowInfo["source"] = flowSpec.source
      googleFlowInfo["command"] = flowSpec.command
    }
    let extra: [String: Any] = [
      "client_version": clientVersion,
      "config_path": configURL.path,
      "paused": isPaused(),
      "defaults": ["chat": chatCfg, "task": taskCfg],
      "custom_models": customModels,
      "available_models": ["chat": ["auto"] + taskModels, "task": taskModels],
      "mcp_tools": ["generate_image": mcpGenerateImageEnabled(), "generate_video": true],
      "google_flow": googleFlowInfo,
      "security_guardrails": [
        "double_esc_kill_switch": (config["double_esc_kill_switch"] as? Bool)
          ?? Preferences.defaultDoubleEscKillSwitch,
        "physical_confirm_gate": (config["physical_confirm_gate"] as? Bool)
          ?? Preferences.defaultPhysicalConfirmGate,
        "secret_redaction": true,
        "observation_anchoring": true,
      ],
      "fixed_root": fixedRoot,
      "aliases": aliases,
      "self_heal_auto_restart": (config["self_heal_auto_restart"] as? Bool)
        ?? Preferences.defaultSelfHealAutoRestart,
      "queue_expire_seconds": (config["queue_expire_seconds"] as? Int)
        ?? Preferences.defaultQueueExpireSeconds,
      "serialized_queue_expire_seconds": (config["serialized_queue_expire_seconds"] as? Int)
        ?? Preferences.defaultSerializedQueueExpireSeconds,
      "usage": usageSnapshot() ?? NSNull(),
    ]

    let db = try openStore()
    let pending = try db.query(
      "SELECT state FROM jobs WHERE state IN ('starting','running','sending') LIMIT 1"
    ).first?["state"] as? String
    let activeRows = try db.query(
      "SELECT * FROM jobs WHERE state IN ('queued','starting','sending','running') ORDER BY rowid ASC LIMIT 100"
    ).map(db.parseJob)
    let nowTS = Date().timeIntervalSince1970
    let maxRunning = config["max_running"] as? Int

    func attachPreview(_ base: [String: Any]) -> [String: Any] {
      var out = base
      let preview = buildQueuePreview(
        rows: activeRows, snap: out, maxRunning: maxRunning, nowTS: nowTS)
      out["queue_preview"] = Array(preview.prefix(10))
      if preview.contains(where: { ($0["wait_reason"] as? String) == "project_overlap" }) {
        out["concurrency_hint"] = L(
          "存在因 project 目录相同或父子重叠而串行排队的任务；Gemini Worker 支持多对话并发（上限 max_running），互不相交的已存在子目录可并行执行。",
          "Some queued jobs are serialized due to identical or overlapping project directories. Pass disjoint existing subdirectories to run in parallel.",
          lang: lang)
      }
      if let drift = UpdateChecker.detectLocalVersionDrift(
        clientVersion: clientVersion,
        daemonVersion: out["version"] as? String,
        lang: lang
      ) {
        for (k, v) in drift { out[k] = v }
      }
      if let cachedUpdate = UpdateChecker.loadCached(inDataDir: dataDir) {
        out["update"] = cachedUpdate.dictionary(
          currentVersion: clientVersion, source: "cache", lang: lang)
      }
      let incidentURL = dataDir.appendingPathComponent("self-heal-incident.json")
      if let sh = out["self_heal"] as? [String: Any],
        ((sh["circuit_open"] as? Bool) == true || (sh["liveness_stalled_s"] as? Int ?? 0) > 0),
        let incident = SelfHealIncidentRecorder.readIncident(from: incidentURL)
      {
        var summary: [String: Any] = [
          "incident_file": incidentURL.path,
          "reason": incident["reason"] ?? "",
        ]
        if let recordedAt = incident["recorded_at"] { summary["recorded_at"] = recordedAt }
        if let anomalies = incident["anomalies"] { summary["anomalies"] = anomalies }
        out["self_heal_incident"] = summary
      }
      return out
    }

    if let pending {
      var out = runnerSnapshot() ?? [:]
      for (k, v) in extra { out[k] = v }
      out["phase"] = pending
      for (k, v) in blockerInfo(out) { out[k] = v }
      return attachPreview(out)
    }

    let start = Date().timeIntervalSince1970
    let waiter = QueueWakeupWaiter()
    touchFile(dataDir.appendingPathComponent("probe"))
    QueueNotify.postQueueChanged()
    let readyURL = dataDir.appendingPathComponent("ready.json")
    for _ in 0..<45 {
      if isCancelled() { throw Problem("request_cancelled") }
      if let attrs = try? FileManager.default.attributesOfItem(atPath: readyURL.path),
        let mtime = attrs[.modificationDate] as? Date,
        mtime.timeIntervalSince1970 >= start - 0.05,
        let ready = runnerSnapshot()
      {
        var out = ready
        for (k, v) in extra { out[k] = v }
        for (k, v) in blockerInfo(ready) { out[k] = v }
        return attachPreview(out)
      }
      waiter.wait(seconds: 0.12)
    }
    var fallback: [String: Any] = ["state": "busy_or_unresponsive"]
    for (k, v) in extra { fallback[k] = v }
    return attachPreview(fallback)
  }

  /// Read-only `--dry-run` preflight simulation (Freefall-inspired): validates prompt, secret guard,
  /// paths, attachments, parent followup eligibility, queue concurrency/overlap prediction, and
  /// Google Flow vs Gemini App routing WITHOUT writing to queue.sqlite or touching Gemini UI.
  func dryRunPlan(request: [String: Any], parent: String? = nil, requestID: String? = nil) throws
    -> [String: Any]
  {
    if let requestID {
      guard requestID.range(of: #"^[a-zA-Z0-9._:-]{1,120}$"#, options: .regularExpression) != nil
      else {
        throw Problem("Invalid request_id")
      }
    }
    let config = try loadSettings()
    let flowCfg = (try? Preferences.load(configURL))?.googleFlowConfig ?? GoogleFlowConfig()
    let flowSpec = GoogleFlowDiscovery.resolveServer(config: flowCfg)
    let snap = runnerSnapshot()
    let maxRunning = config["max_running"] as? Int

    var req = request
    var dedupHitJobID: String? = nil
    var inflight: [JobRow] = []
    var priorQueued: [JobRow] = []

    if FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("queue.sqlite").path),
      let db = try? openStore()
    {
      if let parent {
        let prior = try db.getJob(parent)
        guard prior.state == "done", let conv = prior.conversation, !conv.isEmpty else {
          throw Problem("Follow up only a completed job.")
        }
        if conv.hasPrefix("google-flow:") {
          throw Problem(
            "Follow-up requires a Gemini App conversation; this media job was completed via Google Flow. Call generate_video or generate_image with the previous output attached instead."
          )
        }
        let old = decodeJSONDict(prior.request)
        guard let newPromptRaw = req["prompt"] as? String else {
          throw Problem("Use 1–24000 characters of plain text.")
        }
        let parentMode = (old["mode"] as? String) ?? "chat"
        let newTimeout =
          (req["timeout"] as? Int) ?? JobTimeoutPolicy.defaultSeconds(forMode: parentMode)
        let oldProject = old["project"] as? String
        _ = try projectPrompt(newPromptRaw, project: oldProject)
        req["conversation"] = conv
        req["mode"] = parentMode
        req["model"] = old["model"]
        if let f = old["folder"] { req["folder"] = f }
        if let p = oldProject { req["project"] = p }
        req["timeout"] = newTimeout
      }
      if let requestID {
        let existing = try db.query("SELECT id FROM jobs WHERE dedup=?", [.text(requestID)])
        dedupHitJobID = existing.first?["id"] as? String
      }
      inflight = try db.query(
        "SELECT * FROM jobs WHERE state IN ('starting','sending','running') ORDER BY rowid ASC"
      ).map(db.parseJob)
      priorQueued = try db.query(
        "SELECT * FROM jobs WHERE state='queued' ORDER BY rowid ASC"
      ).map(db.parseJob)
    } else if parent != nil {
      throw Problem("Follow up only a completed job.")
    }

    let reqJSONData = try JSONSerialization.data(
      withJSONObject: req, options: [.sortedKeys, .withoutEscapingSlashes])
    let reqJSON = String(decoding: reqJSONData, as: UTF8.self)
    let decodedReq = try? JSONDecoder().decode(Request.self, from: reqJSONData)

    let wouldTryFlow =
      decodedReq.map { GoogleFlowRouter.shouldAttemptFlow(request: $0, config: flowCfg) } ?? false
    let explicitFlowOnly =
      ((req["mediaProvider"] as? String) ?? "auto").lowercased() == "flow"
    let wouldRouteTo: String
    if wouldTryFlow && flowSpec != nil {
      wouldRouteTo = "google_flow"
    } else if explicitFlowOnly && flowSpec == nil {
      wouldRouteTo = "error:google_flow_not_installed"
    } else {
      wouldRouteTo = "gemini_app"
    }

    let nowTS = Date().timeIntervalSince1970
    let syntheticRow = JobRow(
      id: "00000000000000000000000000000000",
      created: nowTS,
      changed: nowTS,
      state: "queued",
      request: reqJSON,
      conversation: req["conversation"] as? String,
      answer: nil,
      imageManifest: nil,
      videoManifest: nil,
      error: nil,
      parent: parent,
      restored: false,
      dedup: requestID,
      actualModel: nil,
      incomplete: false
    )
    let waitInfo = queueWaitInfo(
      row: syntheticRow,
      inflight: inflight,
      priorQueued: priorQueued,
      snap: snap,
      maxRunning: maxRunning
    )
    let blk = blockerInfo(snap, ignoreComposerWait: false)
    let usage = usageSnapshot()
    let quotaExhausted = (snap?["quota_exhausted"] as? Bool) == true

    var out: [String: Any] = [
      "dry_run": true,
      "enqueued": false,
      "valid": wouldRouteTo != "error:google_flow_not_installed",
      "mode": req["mode"] ?? "chat",
      "model": req["model"] ?? NSNull(),
      "would_route_to": wouldRouteTo,
      "google_flow_available": flowSpec != nil,
      "google_flow_fallback_enabled": (wouldRouteTo == "google_flow" && !explicitFlowOnly),
      "runner_online": isOnline(),
      "worker_state": snap?["state"] ?? "unknown",
      "running": inflight.count,
      "queued": priorQueued.count,
      "max_running": maxRunning ?? Preferences.defaultMaxRunning,
      "quota_exhausted": quotaExhausted,
      "attachments_count": (req["attachments"] as? [String])?.count ?? 0,
    ]
    if let project = req["project"] as? String { out["project"] = project }
    if let conv = req["conversation"] as? String { out["conversation"] = conv }
    if let dedupHitJobID {
      out["dedup_existing_job_id"] = dedupHitJobID
    }
    if let waitReason = waitInfo["wait_reason"] as? String {
      out["would_wait_reason"] = waitReason
      if let hint = waitInfo["wait_hint"] { out["would_wait_hint"] = hint }
    } else {
      out["would_wait_reason"] = NSNull()
    }
    if let blockedReason = blk["blocked_reason"] {
      out["blocked_reason"] = blockedReason
    }
    if let draftSHA = snap?["draft_sha256"] {
      out["draft_sha256"] = draftSHA
    }
    if let usageSummary = usage?["summary"] {
      out["usage_summary"] = usageSummary
    }
    return out
  }

  func enqueue(
    request: [String: Any],
    parent: String? = nil,
    requestID: String? = nil,
    ownerKeyID: String = "local"
  ) throws -> [String: Any] {
    if let requestID {
      guard requestID.range(of: #"^[a-zA-Z0-9._:-]{1,120}$"#, options: .regularExpression) != nil
      else {
        throw Problem("Invalid request_id")
      }
    }
    try ensureLaunched()
    let db = try openStore()
    try db.exec("BEGIN IMMEDIATE")
    var committed = false
    defer {
      if !committed { try? db.exec("ROLLBACK") }
    }

    var req = request
    if let parent {
      let prior = try db.getJob(parent)
      guard prior.state == "done", let conv = prior.conversation, !conv.isEmpty else {
        throw Problem("Follow up only a completed job.")
      }
      if conv.hasPrefix("google-flow:") {
        throw Problem(
          "Follow-up requires a Gemini App conversation; this media job was completed via Google Flow. Call generate_video or generate_image with the previous output attached instead."
        )
      }
      let old = decodeJSONDict(prior.request)
      guard let newPromptRaw = req["prompt"] as? String else {
        throw Problem("Use 1–24000 characters of plain text.")
      }
      let parentMode = (old["mode"] as? String) ?? "chat"
      let newTimeout =
        (req["timeout"] as? Int) ?? JobTimeoutPolicy.defaultSeconds(forMode: parentMode)
      let oldProject = old["project"] as? String
      let combinedPrompt = try projectPrompt(newPromptRaw, project: oldProject)
      if let oldPrompt = old["prompt"] as? String, combinedPrompt == oldPrompt {
        throw Problem("Rephrase repeated prompts for unambiguous answer matching.")
      }
      var merged = old
      // Export, media expectations, and per-turn attachments apply to a single call, never inherit them on followup.
      merged.removeValue(forKey: "imageOutputDirectory")
      merged.removeValue(forKey: "expectImage")
      merged.removeValue(forKey: "videoOutputDirectory")
      merged.removeValue(forKey: "expectVideo")
      merged.removeValue(forKey: "videoDuration")
      merged.removeValue(forKey: "videoAspectRatio")
      merged.removeValue(forKey: "videoFormat")
      merged.removeValue(forKey: "attachments")
      if let newAtts = req["attachments"] as? [String], !newAtts.isEmpty {
        merged["attachments"] = newAtts
      }
      merged["prompt"] = combinedPrompt
      merged["timeout"] = newTimeout
      merged["conversation"] = conv
      merged["previous"] = old["prompt"] ?? ""
      req = merged
    }

    let encoded = try JSONSerialization.data(
      withJSONObject: req, options: [.sortedKeys, .withoutEscapingSlashes])
    let dataStr = String(decoding: encoded, as: UTF8.self)

    if let requestID,
      let dupRaw = try db.query("SELECT * FROM jobs WHERE dedup=?", [.text(requestID)]).first
    {
      let dup = db.parseJob(dupRaw)
      if dup.request != dataStr || dup.parent != parent {
        throw Problem("request_id already used for a different request")
      }
      try db.exec("COMMIT")
      committed = true
      return try summarize(dup, includeAnswer: false, db: db)
    }

    if let parent,
      let childRaw = try db.query("SELECT id, state FROM jobs WHERE parent=?", [.text(parent)])
        .first,
      let childID = childRaw["id"] as? String
    {
      throw Problem("Continue from the latest job: \(childID)")
    }

    let key = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let ts = Date().timeIntervalSince1970
    try db.exec(
      "INSERT INTO jobs(id,created,changed,state,request,parent,dedup,owner_key_id) VALUES(?,?,?,'queued',?,?,?,?)",
      [
        .text(key), .double(ts), .double(ts), .text(dataStr),
        parent.map(SQLValue.text) ?? .null,
        requestID.map(SQLValue.text) ?? .null,
        .text(ownerKeyID),
      ]
    )
    try db.exec("COMMIT")
    committed = true
    QueueNotify.postQueueChanged()
    return try summarize(try db.getJob(key), includeAnswer: false, db: db)
  }

  func followup(
    jobID: String, prompt: String, timeout: Int? = nil, requestID: String? = nil,
    attachments: [String]? = nil, dryRun: Bool = false
  ) throws
    -> [String: Any]
  {
    let msg = try validatePrompt(prompt, timeout: timeout ?? JobTimeoutPolicy.defaultChatSeconds)
    var payload: [String: Any] = ["prompt": msg.prompt]
    if let timeout {
      payload["timeout"] = timeout
    }
    if let attachments, !attachments.isEmpty {
      payload["attachments"] = try SafeAttachmentReader.validatePaths(attachments)
    }
    if dryRun {
      return try dryRunPlan(request: payload, parent: jobID, requestID: requestID)
    }
    return try enqueue(request: payload, parent: jobID, requestID: requestID)
  }

  /// Transient sidebar AX selection jitter states that auto-recover non-destructively within a few ticks
  /// (unlike structural window blockers such as `need_one_gemini_window` or `dialog_or_minimized`).
  static let transientSidebarRecoveryStates: Set<String> = ["ambiguous_selection"]

  static func effectiveWatchBlockerGrace(workerState: String?, baseGrace: Double) -> Double {
    guard let state = workerState, Self.transientSidebarRecoveryStates.contains(state) else {
      return baseGrace
    }
    // Keep explicit sub-5s overrides fast (e.g. unit tests) while giving default watch calls
    // enough grace for Worker's sidebar auto-recovery to settle transient AX selection jitter.
    return baseGrace >= 5.0 ? max(baseGrace, 15.0) : baseGrace
  }

  static func effectiveResultBlockerGrace(workerState: String?, clampedWait: Double) -> Double {
    guard clampedWait > 0 else { return 0.0 }
    if let state = workerState, Self.transientSidebarRecoveryStates.contains(state) {
      return min(clampedWait, 8.0)
    }
    return 2.0
  }

  /// Avoid racing `expireStaleQueued` at the exact same second (e.g. both 600s):
  /// give the daemon a 15s margin to mark a stalled queued job `error: queue_expired`
  /// so `watch` wakes cleanly with `event: "job_finished"` instead of `worker_blocked`.
  static func effectiveComposerBlockerGrace(baseGrace: Double, queueExpireSeconds: Int) -> Double {
    guard baseGrace > 0 else { return 0.0 }
    guard queueExpireSeconds > 0 else { return baseGrace }
    let expire = Double(queueExpireSeconds)
    if baseGrace >= expire && baseGrace < expire + 15.0 {
      return expire + 15.0
    }
    return baseGrace
  }

  func result(
    jobID: String,
    waitSeconds: Int = 0,
    includeAnswer: Bool = true,
    isCancelled: () -> Bool = { false }
  ) throws -> [String: Any] {
    let db = try openStore()
    let clampedWait = Double(max(0, min(waitSeconds, 45)))
    let end = ProcessInfo.processInfo.systemUptime + clampedWait
    let waiter = clampedWait > 0 ? QueueWakeupWaiter() : nil
    var blockedSince: Double? = nil
    var approvalSince: Double? = nil
    while true {
      if isCancelled() { throw Problem("request_cancelled") }
      let row = try db.getJob(jobID)
      let mono = ProcessInfo.processInfo.systemUptime
      if row.state == "queued" || row.state == "running" {
        let isFlowRunning = row.state == "running" && (row.conversation ?? "").hasPrefix("google-flow:")
        let snap = runnerSnapshot()
        let cancelPending = isCancelRequested(row.id)
        let blk =
          isFlowRunning
          ? [String: Any]()
          : blockerInfo(
            snap, ignorePaused: row.state == "running", ignoreComposerWait: !cancelPending)
        if !blk.isEmpty {
          let requiredGrace = Self.effectiveResultBlockerGrace(
            workerState: blk["worker_state"] as? String, clampedWait: clampedWait)
          if blockedSince == nil {
            blockedSince = mono
          } else if mono - (blockedSince ?? mono) >= requiredGrace {
            var out = try summarize(row, includeAnswer: includeAnswer, db: db)
            if !isOnline() {
              out["error"] = "runner_offline"
              out["client_action"] = "restart_or_check_worker_app"
            }
            return out
          }
        } else {
          blockedSince = nil
        }
        if row.state == "running",
          let activeMap = snap?["active_jobs"] as? [String: Any],
          let entry = activeMap[row.id] as? [String: Any],
          (entry["awaiting_approval"] as? Bool) == true
        {
          if approvalSince == nil {
            approvalSince = mono
          } else if mono - (approvalSince ?? mono) >= 4.0 {
            var out = try summarize(row, includeAnswer: includeAnswer, db: db)
            if !isOnline() {
              out["error"] = "runner_offline"
              out["client_action"] = "restart_or_check_worker_app"
            }
            return out
          }
        } else {
          approvalSince = nil
        }
      }
      if !Self.busyStates.contains(row.state) || mono >= end {
        var out = try summarize(row, includeAnswer: includeAnswer, db: db)
        if Self.busyStates.contains(row.state) && !isOnline() {
          out["error"] = "runner_offline"
          out["client_action"] = "restart_or_check_worker_app"
        }
        return out
      }
      let remaining = max(0.05, min(0.35, end - mono))
      waiter?.wait(seconds: remaining)
    }
  }

  func recover(
    jobID: String,
    allowSwitch: Bool = true,
    isCancelled: () -> Bool = { false }
  ) throws -> [String: Any] {
    let db = try openStore()
    let job = try db.getJob(jobID)
    guard (job.state == "unconfirmed" || job.state == "done"),
      let conv = job.conversation, !conv.isEmpty
    else {
      throw Problem("Only a known unconfirmed or completed conversation can be read again.")
    }
    try ensureLaunched()
    let waiter = QueueWakeupWaiter()
    try db.exec(
      "INSERT OR REPLACE INTO recovery(id,requested,error,allow_switch) VALUES(?,?,NULL,?)",
      [.text(jobID), .double(Date().timeIntervalSince1970), .bool(allowSwitch)]
    )
    QueueNotify.postQueueChanged()
    // Multi-image recovery may need to wait for several asynchronous clipboard writes.
    let recoveryDeadline = now + 120
    while now < recoveryDeadline {
      if isCancelled() { throw Problem("request_cancelled") }
      let row = try db.query("SELECT error FROM recovery WHERE id=?", [.text(jobID)]).first
      if row == nil {
        return try result(jobID: jobID, waitSeconds: 0, includeAnswer: true)
      }
      if let err = row?["error"] as? String, !err.isEmpty {
        throw Problem(err)
      }
      waiter.wait(seconds: 0.2)
    }
    throw Problem("recovery_pending_check_status")
  }

  func watch(
    jobIDs: [String],
    allActive: Bool = false,
    pollSeconds: Double = 3.0,
    maxWait: Double = 0.0,
    idleAlert: Int = 0,
    blockerGrace: Double = 5.0,
    composerBlockerGrace: Double = 600.0
  ) throws -> [String: Any] {
    let db = try openStore()
    var ordered: [String] = []
    var seen: Set<String> = []
    for raw in jobIDs {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty, seen.insert(trimmed).inserted { ordered.append(trimmed) }
    }
    if allActive {
      let active = try db.query(
        "SELECT id FROM jobs WHERE state IN ('queued','starting','sending','running') ORDER BY rowid ASC"
      )
      for r in active {
        if let id = r["id"] as? String, seen.insert(id).inserted { ordered.append(id) }
      }
    }
    guard !ordered.isEmpty else {
      throw Problem("Provide at least one job_id to watch.")
    }

    let interval = max(0.1, min(pollSeconds, 30.0))
    let started = ProcessInfo.processInfo.systemUptime
    let waiter = QueueWakeupWaiter()
    var blockedSince: Double? = nil
    var composerBlockedSince: Double? = nil
    var approvalSince: Double? = nil
    var offlineSince: Double? = nil

    func compactJobs(_ rows: [JobRow], _ snap: [String: Any]?, _ nowTS: Double) -> [[String: Any]] {
      rows.map { row in
        let req = decodeJSONDict(row.request)
        let endTS = Self.busyStates.contains(row.state) ? nowTS : row.changed
        var item: [String: Any] = [
          "job_id": row.id,
          "state": row.state,
          "project": req["project"] ?? NSNull(),
          "elapsed_s": max(0, Int(endTS - row.created)),
        ]
        if let err = row.error, !err.isEmpty { item["error"] = err }
        if row.state == "done" {
          item["answer_len"] = row.answer?.count ?? 0
        } else if row.state == "running" {
          for (k, v) in activeJobTelemetry(snap, jobID: row.id, req: req) { item[k] = v }
        }
        if Self.busyStates.contains(row.state) && isCancelRequested(row.id) {
          item["cancel_requested"] = true
        }
        return item
      }
    }

    while true {
      let rows = try ordered.map { try db.getJob($0) }
      let snap = runnerSnapshot()
      let nowTS = Date().timeIntervalSince1970
      let nowMono = ProcessInfo.processInfo.systemUptime
      let usageSummary: Any = snap?["usage_summary"] ?? NSNull()
      let jobsView = compactJobs(rows, snap, nowTS)

      let finished = rows.filter { !Self.busyStates.contains($0.state) }.map(\.id)
      if !finished.isEmpty {
        var out: [String: Any] = [
          "event": "job_finished",
          "triggered_ids": finished,
          "jobs": jobsView,
          "usage_summary": usageSummary,
        ]
        let remaining = rows.filter { Self.busyStates.contains($0.state) }.map(\.id)
        if !remaining.isEmpty {
          out["remaining_active_ids"] = remaining
          out["watch_remaining_command"] = Self.watchCommand(for: remaining)
        }
        return out
      }

      let hasQueued = rows.contains { $0.state == "queued" }
      let hasGeminiRunning = rows.contains {
        $0.state == "running" && !($0.conversation ?? "").hasPrefix("google-flow:")
      }
      let hasCancelPending = rows.contains {
        Self.busyStates.contains($0.state) && isCancelRequested($0.id)
      }
      let blocker: [String: Any]
      if hasQueued {
        blocker = blockerInfo(
          snap, ignorePaused: false, ignoreComposerWait: !hasCancelPending)
      } else if hasGeminiRunning {
        blocker = blockerInfo(
          snap, ignorePaused: true, ignoreComposerWait: !hasCancelPending)
      } else {
        blocker = [:]
      }
      if !blocker.isEmpty {
        let requiredGrace = Self.effectiveWatchBlockerGrace(
          workerState: blocker["worker_state"] as? String, baseGrace: blockerGrace)
        if blockedSince == nil {
          blockedSince = nowMono
        } else if nowMono - (blockedSince ?? nowMono) >= requiredGrace {
          let cancelPendingIDs = rows.filter {
            Self.busyStates.contains($0.state) && isCancelRequested($0.id)
          }.map(\.id)
          let nextStep: String
          if !cancelPendingIDs.isEmpty {
            nextStep =
              "Cancel requested for \(cancelPendingIDs.joined(separator: ", ")), but Worker cannot reach Gemini to press Stop while blocked. Report blocked_reason to the user (call clear_blocker(confirm_clear=true) ONLY after explicit user confirmation); those jobs may continue running or finish as 'done' once Gemini is reachable."
          } else {
            nextStep =
              "Stop waiting and report blocked_reason to the user. Call clear_blocker(confirm_clear=true) ONLY after explicit user confirmation."
          }
          var out: [String: Any] = [
            "event": "worker_blocked",
            "jobs": jobsView,
            "usage_summary": usageSummary,
            "client_action": "ask_user_before_clear_blocker",
            "next_step": nextStep,
          ]
          if !cancelPendingIDs.isEmpty {
            out["cancel_requested_ids"] = cancelPendingIDs
          }
          for (k, v) in blocker { out[k] = v }
          return out
        }
      } else {
        blockedSince = nil
        // Allow genuine user drafts/attachments to wait quietly for `composerBlockerGrace` (default 10m),
        // then escalate once so abandoned overnight drafts never silently burn through queue_expired.
        let composerBlocker =
          (hasQueued || hasGeminiRunning)
          ? blockerInfo(snap, ignorePaused: !hasQueued, ignoreComposerWait: false)
          : [:]
        let configuredQueueExpire =
          (try? loadSettings()["queue_expire_seconds"] as? Int)
          ?? Preferences.defaultQueueExpireSeconds
        let effectiveComposerGrace = Self.effectiveComposerBlockerGrace(
          baseGrace: composerBlockerGrace,
          queueExpireSeconds: configuredQueueExpire
        )
        if effectiveComposerGrace > 0, !composerBlocker.isEmpty {
          if composerBlockedSince == nil {
            composerBlockedSince = nowMono
          } else if nowMono - (composerBlockedSince ?? nowMono) >= effectiveComposerGrace {
            let waitedS = Int((nowMono - (composerBlockedSince ?? nowMono)).rounded())
            var out: [String: Any] = [
              "event": "worker_blocked",
              "jobs": jobsView,
              "usage_summary": usageSummary,
              "composer_wait_elapsed_s": waitedS,
              "client_action": "ask_user_before_clear_blocker",
              "next_step":
                "Gemini composer has remained occupied for \(waitedS)s. Report blocked_reason to the user so queued jobs do not expire (call clear_blocker(confirm_clear=true) ONLY after explicit user confirmation).",
            ]
            for (k, v) in composerBlocker { out[k] = v }
            return out
          }
        } else {
          composerBlockedSince = nil
        }
      }

      let approvalJobs = jobsView.filter {
        ($0["state"] as? String) == "running"
          && (($0["awaiting_approval"] as? Bool) == true || ($0["awaiting_question"] as? Bool) == true)
      }
      if !approvalJobs.isEmpty {
        if approvalSince == nil {
          approvalSince = nowMono
        } else if nowMono - (approvalSince ?? nowMono) >= blockerGrace {
          let triggeredIDs = approvalJobs.compactMap { $0["job_id"] as? String }
          let questionJobs = approvalJobs.filter { ($0["awaiting_question"] as? Bool) == true }
          let allQuestions = !questionJobs.isEmpty && questionJobs.count == approvalJobs.count
          var approvalPrompts: [String: String] = [:]
          var questionsMap: [String: [String: Any]] = [:]
          for item in approvalJobs {
            guard let jid = item["job_id"] as? String else { continue }
            if let prompt = item["approval_prompt"] as? String, !prompt.isEmpty {
              approvalPrompts[jid] = prompt
            }
            if (item["awaiting_question"] as? Bool) == true {
              var qInfo: [String: Any] = [:]
              if let q = item["question"] as? String { qInfo["question"] = q }
              if let opts = item["question_options"] as? [String] { qInfo["options"] = opts }
              if let allowsCustom = item["question_allows_custom_answer"] as? Bool {
                qInfo["allows_custom_answer"] = allowsCustom
              }
              questionsMap[jid] = qInfo
            }
          }
          let watchRef = Self.watchCommand(for: ordered)
          var out: [String: Any] = [
            "event": allQuestions ? "question_required" : "approval_required",
            "triggered_ids": triggeredIDs,
            "jobs": jobsView,
            "usage_summary": usageSummary,
            "client_action": allQuestions
              ? "answer_question_in_gemini" : "ask_user_to_approve_in_gemini",
            "next_step": allQuestions
              ? "Gemini is waiting for an answer on an interactive question card. Respond via answer_question(job_id=..., choice=<1..N>) or answer_question(job_id=..., text=...) (or ask the user if human judgement is required), then re-arm watch with `\(watchRef)`."
              : "Gemini is waiting for manual approval on an inline command/permission card. Ask the user to approve or deny it in Gemini.app (or enable Auto-allow in Gemini Worker Settings), then re-arm watch with `\(watchRef)`.",
          ]
          if !approvalPrompts.isEmpty {
            out["approval_prompts"] = approvalPrompts
          }
          if !questionsMap.isEmpty {
            out["questions"] = questionsMap
          }
          return out
        }
      } else {
        approvalSince = nil
      }

      if !isOnline() {
        if offlineSince == nil {
          offlineSince = nowMono
        } else if nowMono - (offlineSince ?? nowMono) >= blockerGrace {
          return [
            "event": "runner_offline",
            "jobs": jobsView,
            "usage_summary": usageSummary,
          ]
        }
      } else {
        offlineSince = nil
      }

      if idleAlert > 0 {
        let stalled = jobsView.compactMap { item -> String? in
          guard (item["state"] as? String) == "running",
            let idle = item["idle_s"] as? Int,
            idle >= idleAlert
          else { return nil }
          return item["job_id"] as? String
        }
        if !stalled.isEmpty {
          return [
            "event": "job_idle",
            "triggered_ids": stalled,
            "idle_alert_s": idleAlert,
            "jobs": jobsView,
            "usage_summary": usageSummary,
          ]
        }
      }

      if maxWait > 0 && (nowMono - started) >= maxWait {
        return [
          "event": "watch_timeout",
          "jobs": jobsView,
          "usage_summary": usageSummary,
        ]
      }
      waiter.wait(seconds: interval)
    }
  }

  func cancel(jobID: String, force: Bool = false) throws -> [String: Any] {
    let db = try openStore()
    try db.exec("BEGIN IMMEDIATE")
    var committed = false
    defer {
      if !committed { try? db.exec("ROLLBACK") }
    }
    let row = try db.getJob(jobID)
    var forceApplied = false
    if row.state == "queued" {
      try db.exec(
        "UPDATE jobs SET state='canceled',changed=?,parent=NULL WHERE id=?",
        [.double(Date().timeIntervalSince1970), .text(jobID)]
      )
    } else if Self.busyStates.contains(row.state) {
      if force {
        try db.exec(
          """
          UPDATE jobs SET state='canceled',changed=?,error='force_canceled',parent=NULL
          WHERE id=? AND state IN ('queued','starting','sending','running')
          """,
          [.double(Date().timeIntervalSince1970), .text(jobID)]
        )
        try? FileManager.default.removeItem(
          at: dataDir.appendingPathComponent(jobID + ".cancel"))
        forceApplied = true
      } else {
        touchFile(dataDir.appendingPathComponent(jobID + ".cancel"))
      }
    }
    try db.exec("COMMIT")
    committed = true
    QueueNotify.postQueueChanged()
    var job = try result(jobID: jobID, waitSeconds: forceApplied ? 0 : 1, includeAnswer: true)
    if forceApplied {
      job["force_canceled"] = true
    } else if let state = job["state"] as? String, Self.busyStates.contains(state) {
      job["cancel_requested"] = true
    }
    return job
  }

  private func runMaintenance(
    _ op: String,
    payload: [String: Any]? = nil,
    timeoutSteps: Int = 75,
    isCancelled: () -> Bool = { false }
  ) throws -> [String: Any] {
    try ensureLaunched()
    let reqID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let db = try openStore()
    let waiter = QueueWakeupWaiter()
    let payloadText: SQLValue
    if let payload {
      let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
      payloadText = .text(String(decoding: data, as: UTF8.self))
    } else {
      payloadText = .null
    }
    try db.exec(
      "INSERT INTO maintenance(id,op,requested,payload) VALUES(?,?,?,?)",
      [.text(reqID), .text(op), .double(Date().timeIntervalSince1970), payloadText]
    )
    touchFile(dataDir.appendingPathComponent("probe"))
    QueueNotify.postQueueChanged()
    for _ in 0..<timeoutSteps {
      if isCancelled() { throw Problem("request_cancelled") }
      if let row = try db.query(
        "SELECT done, result, error FROM maintenance WHERE id=?", [.text(reqID)]
      ).first,
        row["done"] != nil
      {
        if let err = row["error"] as? String, !err.isEmpty {
          throw Problem(err)
        }
        if let resText = row["result"] as? String, !resText.isEmpty {
          return decodeJSONDict(resText)
        }
        return [:]
      }
      waiter.wait(seconds: 0.2)
    }
    throw Problem("\(op)_timeout")
  }

  func answerQuestion(
    jobID: String,
    choice: Int? = nil,
    text: String? = nil,
    dismiss: Bool = false,
    expectedQuestionSHA256: String? = nil,
    isCancelled: () -> Bool = { false }
  ) throws -> [String: Any] {
    let trimmedID = jobID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedID.isEmpty else { throw Problem("job_id is required.") }
    let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
    let actionCount =
      (dismiss ? 1 : 0) + (choice != nil ? 1 : 0) + (trimmedText?.isEmpty == false ? 1 : 0)
    guard actionCount == 1 else {
      throw Problem("Provide exactly one of choice (1..N), non-empty text, or dismiss=true.")
    }
    if let choice {
      guard choice >= 1 && choice <= 20 else {
        throw Problem("choice must be between 1 and 20.")
      }
    }
    if let trimmedText, trimmedText.count > 4000 {
      throw Problem("text must be at most 4000 characters.")
    }
    let db = try openStore()
    let job = try db.getJob(trimmedID)
    guard job.state == "running", let conv = job.conversation, !conv.isEmpty else {
      throw Problem("Only a running job with an active Gemini conversation can answer a question card.")
    }
    var payload: [String: Any] = ["job_id": trimmedID]
    if let choice { payload["choice"] = choice }
    if let trimmedText, !trimmedText.isEmpty { payload["text"] = trimmedText }
    if dismiss { payload["dismiss"] = true }
    if let anchor = expectedQuestionSHA256?.trimmingCharacters(in: .whitespacesAndNewlines),
      !anchor.isEmpty
    {
      payload["expected_question_sha256"] = anchor
    }
    var res = try runMaintenance(
      "answer_question", payload: payload, timeoutSteps: 90, isCancelled: isCancelled)
    let watchCmd = Self.watchCommand(for: [trimmedID])
    res["watch_command"] = watchCmd
    if let nextQ = res["next_question"] as? String, !nextQ.isEmpty {
      res["client_action"] = "answer_question_in_gemini"
      res["next_step"] =
        "Gemini displayed a follow-up question (\(nextQ)). Call answer_question again, then continue watching with `\(watchCmd)`."
    } else {
      res["client_action"] = "watch_or_wait"
      res["next_step"] =
        "Answer submitted to Gemini. Continue watching with `\(watchCmd)` in a background shell until the job finishes."
    }
    return res
  }

  func usageLimits(refresh: Bool = false, isCancelled: () -> Bool = { false }) throws
    -> [String: Any]
  {
    if !refresh, var cached = usageSnapshot(), cached["fetched_at"] != nil {
      cached["source"] = "cache"
      return cached
    }
    var fresh = try runMaintenance("refresh_usage", timeoutSteps: 90, isCancelled: isCancelled)
    if var latest = usageSnapshot() {
      latest["source"] = "live"
      return latest
    }
    fresh["source"] = "live"
    return fresh
  }

  func checkUpdate(cachedOnly: Bool = false) throws -> [String: Any] {
    let lang = (try? configuredLanguage(from: loadSettings())) ?? .auto
    if cachedOnly {
      if let cached = UpdateChecker.loadCached(inDataDir: dataDir) {
        return cached.dictionary(currentVersion: clientVersion, source: "cache", lang: lang)
      }
      return [
        "current_version": clientVersion,
        "latest_version": NSNull(),
        "update_available": false,
        "release_url": UpdateChecker.releasesPageURL,
        "source": "none",
        "notice": L(
          "尚无更新检查缓存；运行 `GeminiWorker check-update` 可立即检查新版本。",
          "No cached update check yet; run `GeminiWorker check-update` to check now.",
          lang: lang),
      ]
    }
    let (snap, source) = try UpdateChecker.checkNow(
      dataDir: dataDir, currentVersion: clientVersion, force: true)
    return snap.dictionary(currentVersion: clientVersion, source: source, lang: lang)
  }

  func clearBlocker(
    confirmClear: Bool,
    clearDraft: Bool = true,
    cancelQueued: Bool = false,
    expectedDraftSHA256: String? = nil,
    isCancelled: () -> Bool = { false }
  ) throws -> [String: Any] {
    guard confirmClear else {
      throw Problem(
        "Explicit user confirmation required: ask the user first, then pass confirm_clear=True.")
    }
    guard clearDraft || cancelQueued else {
      throw Problem("Choose at least one action: clear_draft=True or cancel_queued=True.")
    }
    var canceledIDs: [String] = []
    if cancelQueued {
      let db = try openStore()
      try db.exec("BEGIN IMMEDIATE")
      var committed = false
      defer {
        if !committed { try? db.exec("ROLLBACK") }
      }
      let rows = try db.query("SELECT id FROM jobs WHERE state='queued' ORDER BY rowid")
      canceledIDs = rows.compactMap { $0["id"] as? String }
      if !canceledIDs.isEmpty {
        try db.exec(
          "UPDATE jobs SET state='canceled',changed=?,parent=NULL WHERE state='queued'",
          [.double(Date().timeIntervalSince1970)]
        )
      }
      try db.exec("COMMIT")
      committed = true
      if !canceledIDs.isEmpty { QueueNotify.postQueueChanged() }
    }
    var composerReport: Any = NSNull()
    if clearDraft {
      var maintPayload: [String: Any]? = nil
      if let anchor = expectedDraftSHA256?.trimmingCharacters(in: .whitespacesAndNewlines),
        !anchor.isEmpty
      {
        maintPayload = ["expected_draft_sha256": anchor]
      }
      composerReport = try runMaintenance(
        "clear_composer", payload: maintPayload, timeoutSteps: 120, isCancelled: isCancelled)
    }
    let snap = runnerSnapshot() ?? [:]
    var out: [String: Any] = [
      "ok": true,
      "cleared_composer": composerReport,
      "canceled_queued_ids": canceledIDs,
      "canceled_queued_count": canceledIDs.count,
      "worker_state": snap["state"] ?? NSNull(),
    ]
    for (k, v) in blockerInfo(snap) { out[k] = v }
    return out
  }

  // MARK: - Queue History & Retention Pruning

  func history(limit: Int = 20, state: String? = nil, statsOnly: Bool = false) throws
    -> [String: Any]
  {
    let normalizedState: String?
    if let raw = state?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      let lower = raw.lowercased()
      guard Self.knownStates.contains(lower) else {
        throw Problem(
          "Unknown state '\(raw)'. Choose one of: queued, starting, sending, running, done, error, canceled, unconfirmed."
        )
      }
      normalizedState = lower
    } else {
      normalizedState = nil
    }
    let clampedLimit = max(1, min(limit, 500))
    let db = try openStore()
    let dbURL = dataDir.appendingPathComponent("queue.sqlite")
    let journalMode = db.currentJournalMode()

    var byState: [String: Int] = [:]
    var totalJobs = 0
    for row in try db.query("SELECT state, COUNT(*) AS c FROM jobs GROUP BY state") {
      let st = (row["state"] as? String) ?? "unknown"
      let count = QueueStore.intValue(row["c"])
      byState[st] = count
      totalJobs += count
    }

    var byError: [String: Int] = [:]
    for row in try db.query(
      "SELECT error, COUNT(*) AS c FROM jobs WHERE error IS NOT NULL AND error != '' GROUP BY error ORDER BY c DESC"
    ) {
      if let err = row["error"] as? String, !err.isEmpty {
        byError[err] = QueueStore.intValue(row["c"])
      }
    }

    let maintCount =
      (try? db.query("SELECT COUNT(*) AS c FROM maintenance").first).map {
        QueueStore.intValue($0["c"])
      } ?? 0
    let recoveryCount =
      (try? db.query("SELECT COUNT(*) AS c FROM recovery").first).map {
        QueueStore.intValue($0["c"])
      } ?? 0

    let cfg = try? loadSettings()
    let retentionDays = (cfg?["retention_days"] as? Int) ?? Preferences.defaultRetentionDays
    let retentionMaxJobs =
      (cfg?["retention_max_jobs"] as? Int) ?? Preferences.defaultRetentionMaxJobs

    var out: [String: Any] = [
      "db_path": dbURL.path,
      "db_size_bytes": QueueStore.databaseTotalBytes(at: dbURL),
      "journal_mode": journalMode,
      "wal_mode": journalMode == "wal",
      "total_jobs": totalJobs,
      "by_state": byState,
      "by_error": byError,
      "maintenance_count": maintCount,
      "recovery_count": recoveryCount,
      "retention": [
        "days": retentionDays,
        "max_jobs": retentionMaxJobs,
      ],
    ]

    if !statsOnly {
      let rows: [JobRow]
      if let st = normalizedState {
        rows = try db.query(
          "SELECT * FROM jobs WHERE state=? ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC LIMIT ?",
          [.text(st), .int64(Int64(clampedLimit))]
        ).map(db.parseJob)
      } else {
        rows = try db.query(
          "SELECT * FROM jobs ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC LIMIT ?",
          [.int64(Int64(clampedLimit))]
        ).map(db.parseJob)
      }
      let nowTS = Date().timeIntervalSince1970
      out["jobs"] = rows.map { row -> [String: Any] in
        let req = decodeJSONDict(row.request)
        let endTS = Self.busyStates.contains(row.state) ? nowTS : row.changed
        var item: [String: Any] = [
          "job_id": row.id,
          "state": row.state,
          "created": row.created,
          "changed": row.changed,
          "elapsed_s": max(0, Int(endTS - row.created)),
          "mode": req["mode"] ?? NSNull(),
          "model": req["model"] ?? NSNull(),
          "project": req["project"] ?? NSNull(),
          "answer_len": row.answer?.count ?? 0,
        ]
        if let parent = row.parent, !parent.isEmpty { item["parent"] = parent }
        if let conv = row.conversation, !conv.isEmpty { item["conversation"] = conv }
        if let err = row.error, !err.isEmpty { item["error"] = err }
        if let actual = row.actualModel, !actual.isEmpty {
          item["actual_model"] = actual
          if Self.isModelDowngraded(requested: req["model"] as? String, actual: actual) {
            item["model_downgraded"] = true
          }
        }
        if row.incomplete { item["incomplete"] = true }
        return item
      }
    }
    return out
  }

  func managedConversations(staleHours: Int = 24, limit: Int = 100) throws -> [String: Any] {
    guard staleHours >= 0 else { throw CLIUsageError("Choose --stale-hours >= 0.") }
    let clampedLimit = max(1, min(limit, 500))
    let db = try openStore()
    let rows = try db.query(
      """
      SELECT * FROM jobs
      WHERE conversation IS NOT NULL AND conversation != ''
      ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC
      """
    ).map(db.parseJob)

    let nowTS = Date().timeIntervalSince1970
    let staleCutoff = TimeInterval(staleHours) * 3600.0
    var seen = Set<String>()
    var countsByConv: [String: Int] = [:]
    for row in rows {
      if let cid = row.conversation { countsByConv[cid, default: 0] += 1 }
    }
    var items: [[String: Any]] = []
    var staleCount = 0
    for row in rows {
      guard let cid = row.conversation, seen.insert(cid).inserted else { continue }
      let req = decodeJSONDict(row.request)
      let ageSec = max(0, Int(nowTS - row.changed))
      let isActive = Self.busyStates.contains(row.state)
      let isStale = !isActive && staleHours > 0 && (nowTS - row.changed) >= staleCutoff
      if isStale { staleCount += 1 }
      if items.count < clampedLimit {
        var entry: [String: Any] = [
          "conversation": cid,
          "latest_job_id": row.id,
          "latest_state": row.state,
          "job_count": countsByConv[cid] ?? 1,
          "mode": req["mode"] ?? NSNull(),
          "model": req["model"] ?? NSNull(),
          "project": req["project"] ?? NSNull(),
          "age_s": ageSec,
          "stale": isStale,
        ]
        if let actual = row.actualModel, !actual.isEmpty { entry["actual_model"] = actual }
        if row.incomplete { entry["incomplete"] = true }
        items.append(entry)
      }
    }
    return [
      "total_managed_conversations": seen.count,
      "stale_hours": staleHours,
      "stale_count": staleCount,
      "conversations": items,
    ]
  }

  func prune(
    days: Int? = nil,
    keep: Int? = nil,
    dryRun: Bool = false,
    vacuum: Bool = false
  ) throws -> [String: Any] {
    let cfg = try? loadSettings()
    let effectiveDays = days ?? (cfg?["retention_days"] as? Int) ?? Preferences.defaultRetentionDays
    let effectiveKeep =
      keep ?? (cfg?["retention_max_jobs"] as? Int) ?? Preferences.defaultRetentionMaxJobs
    guard effectiveDays >= 0 else { throw Problem("Choose --days >= 0.") }
    guard effectiveKeep >= 0 else { throw Problem("Choose --keep >= 0.") }
    let jobs = try openStore()
    let report = try jobs.prune(
      maxAgeDays: effectiveDays,
      maxTerminalJobs: effectiveKeep,
      dryRun: dryRun,
      vacuum: vacuum
    )
    return report.asDictionary
  }

  // MARK: - Skill Sync & CLI Symlink Helpers

  /// Remove the standalone `~/.gemini/config/skills/gemini-worker/SKILL.md` duplicate
  /// when the native Antigravity plugin (`~/.gemini/config/plugins/gemini-worker`) is installed,
  /// preventing Antigravity from listing two identical `/gemini-worker` skills.
  static func removeStandaloneAntigravitySkillIfPresent(homeDir: URL) {
    let fm = FileManager.default
    let standaloneDir = homeDir.appendingPathComponent(
      ".gemini/config/skills/gemini-worker", isDirectory: true)
    let standaloneFile = standaloneDir.appendingPathComponent("SKILL.md")
    if fm.fileExists(atPath: standaloneFile.path) {
      try? fm.removeItem(at: standaloneFile)
    }
    if let entries = try? fm.contentsOfDirectory(atPath: standaloneDir.path), entries.isEmpty {
      try? fm.removeItem(at: standaloneDir)
    }
  }

  static func syncSharedSkill(
    customTargets: [String] = [],
    homeDir: URL = ClientIntegration.resolvedHomeDirectory(),
    sourceSkillURL: URL? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> [String] {
    guard let src = sourceSkillURL ?? WorkerPaths.bundledSkillURL else {
      throw Problem("Bundled SKILL.md not found inside Gemini Worker.app.")
    }
    let fm = FileManager.default
    let home = homeDir
    let content = try Data(contentsOf: src)
    var synced: [String] = []
    var seen: Set<String> = []

    if !customTargets.isEmpty {
      for raw in customTargets {
        let expanded = (raw as NSString).expandingTildeInPath
        let root = URL(fileURLWithPath: expanded, isDirectory: true)
        let destDir = root.appendingPathComponent("gemini-worker", isDirectory: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let destFile = destDir.appendingPathComponent("SKILL.md")
        try content.write(to: destFile, options: .atomic)
        if seen.insert(destFile.path).inserted {
          synced.append(destFile.path)
        }
      }
      return synced
    }

    let installedPluginSkillDir = home.appendingPathComponent(
      ".gemini/config/plugins/gemini-worker/skills/gemini-worker", isDirectory: true)
    var isPluginDir: ObjCBool = false
    let hasAntigravityPlugin =
      fm.fileExists(atPath: installedPluginSkillDir.path, isDirectory: &isPluginDir)
      && isPluginDir.boolValue

    var targets = [
      home.appendingPathComponent(".codex/skills"),
      home.appendingPathComponent(".claude/skills"),
      home.appendingPathComponent(".cursor/skills"),
      home.appendingPathComponent(".windsurf/skills"),
      home.appendingPathComponent(".opencode/skills"),
      home.appendingPathComponent(".openclaw/skills"),
      home.appendingPathComponent(".pi/agent/skills"),
      home.appendingPathComponent(".dsh/skills"),
    ]
    if !hasAntigravityPlugin {
      targets.insert(home.appendingPathComponent(".gemini/config/skills"), at: 0)
    }
    for root in targets {
      let parent = root.deletingLastPathComponent()
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
        continue
      }
      if root.path == home.appendingPathComponent(".openclaw/skills").path
        && !ClientIntegration.isClientInstalled(client: "openclaw", homeDir: home, env: env, includeMCPConfig: false)
      {
        continue
      }
      if root.path == home.appendingPathComponent(".pi/agent/skills").path
        && !ClientIntegration.isClientInstalled(client: "pi", homeDir: home, env: env, includeMCPConfig: false)
      {
        continue
      }
      let destDir = root.appendingPathComponent("gemini-worker", isDirectory: true)
      try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
      let destFile = destDir.appendingPathComponent("SKILL.md")
      try content.write(to: destFile, options: .atomic)
      if seen.insert(destFile.path).inserted {
        synced.append(destFile.path)
      }
    }
    if hasAntigravityPlugin {
      let destFile = installedPluginSkillDir.appendingPathComponent("SKILL.md")
      try content.write(to: destFile, options: .atomic)
      if seen.insert(destFile.path).inserted {
        synced.append(destFile.path)
      }
      removeStandaloneAntigravitySkillIfPresent(homeDir: home)
    }
    return synced
  }

  static func posixSingleQuoted(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  static func shellMCPWrapperScript(executablePath: String) -> String {
    "#!/bin/sh\nexec \(posixSingleQuoted(executablePath)) shell-mcp \"$@\"\n"
  }

  private static func resolveInstalledExecutablePath() -> String {
    let fm = FileManager.default
    if Bundle.main.bundleURL.pathExtension == "app",
      let bundleExe = Bundle.main.executableURL?.path
    {
      return bundleExe
    } else if fm.isExecutableFile(atPath: WorkerPaths.defaultInstalledExecutablePath) {
      return WorkerPaths.defaultInstalledExecutablePath
    } else {
      return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    }
  }

  @discardableResult
  static func installShellMCPWrapper(
    targetDir: URL? = nil,
    executablePath: String? = nil
  ) throws -> String {
    let fm = FileManager.default
    let dir =
      targetDir
      ?? ClientIntegration.resolvedHomeDirectory().appendingPathComponent(".local/bin", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)

    var dirStat = stat()
    guard Darwin.lstat(dir.path, &dirStat) == 0,
      (dirStat.st_mode & S_IFMT) == S_IFDIR
    else {
      throw Problem("[INSTALL_CLI_REFUSED] Target bin directory is missing or is a symlink.")
    }

    let exePath = executablePath ?? resolveInstalledExecutablePath()
    guard !exePath.isEmpty, !exePath.contains("\0"), !exePath.contains("\n"), !exePath.contains("\r") else {
      throw Problem("[INSTALL_CLI_INVALID_PATH] Invalid executable path for shell-mcp wrapper.")
    }

    let dirFD = Darwin.open(dir.path, Darwin.O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard dirFD >= 0 else {
      throw Problem("[INSTALL_CLI_REFUSED] Unable to open target bin directory safely.")
    }
    defer { Darwin.close(dirFD) }

    let script = shellMCPWrapperScript(executablePath: exePath)
    let data = Data(script.utf8)
    let finalName = "gemini-worker-shell-mcp"
    let tmpName = ".\(finalName).tmp-\(UUID().uuidString)"

    let fd = Darwin.openat(
      dirFD,
      tmpName,
      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
      0o755
    )
    guard fd >= 0 else {
      throw Problem("[INSTALL_CLI_FAILED] Unable to create temporary wrapper file.")
    }
    var renamed = false
    defer {
      if !renamed {
        _ = Darwin.unlinkat(dirFD, tmpName, 0)
      }
    }
    guard Darwin.fchmod(fd, 0o755) == 0 else {
      _ = Darwin.close(fd)
      throw Problem("[INSTALL_CLI_FAILED] Unable to set executable permissions on wrapper.")
    }

    var writeErr: Int32 = 0
    data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return }
      var offset = 0
      while offset < rawBuf.count {
        let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
        if n > 0 {
          offset += n
        } else if n < 0 && errno == EINTR {
          continue
        } else {
          writeErr = errno
          break
        }
      }
    }
    if writeErr == 0 && Darwin.fsync(fd) != 0 {
      writeErr = errno
    }
    _ = Darwin.close(fd)
    guard writeErr == 0 else {
      throw Problem("[INSTALL_CLI_FAILED] Failed writing shell-mcp wrapper (errno \(writeErr)).")
    }
    guard Darwin.renameat(dirFD, tmpName, dirFD, finalName) == 0 else {
      throw Problem("[INSTALL_CLI_FAILED] Atomic rename of shell-mcp wrapper failed (errno \(errno)).")
    }
    renamed = true
    return dir.appendingPathComponent(finalName).path
  }

  static func installCLISymlink(targetDir: URL? = nil) throws -> String {
    let fm = FileManager.default
    let dir =
      targetDir
      ?? ClientIntegration.resolvedHomeDirectory().appendingPathComponent(".local/bin", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let link = dir.appendingPathComponent("gemini-worker")
    let exePath = resolveInstalledExecutablePath()
    if fm.fileExists(atPath: link.path) || (try? fm.attributesOfItem(atPath: link.path)) != nil {
      try fm.removeItem(at: link)
    }
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: exePath)
    _ = try installShellMCPWrapper(targetDir: dir, executablePath: exePath)
    return link.path
  }
}

// MARK: - JSON Formatting & CLI Runner

func formatWorkerJSON(_ value: Any, pretty: Bool = true) throws -> String {
  var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
  if pretty { opts.insert(.prettyPrinted) }
  let data = try JSONSerialization.data(withJSONObject: value, options: opts)
  return String(decoding: data, as: UTF8.self)
}

func runWorkerCLI(_ args: [String]) throws -> Int32 {
  guard let cmd = args.first else { return 2 }
  let rest = Array(args.dropFirst())
  let client = WorkerClient()

  func printResult(_ value: Any) throws {
    print(try formatWorkerJSON(value, pretty: true))
  }

  func nextValue(_ i: inout Int, _ flag: String) throws -> String {
    guard i + 1 < rest.count else { throw CLIUsageError("Missing value for \(flag)") }
    i += 1
    return rest[i]
  }

  func readStdinIfNeeded(_ promptArg: String?) -> String {
    if let promptArg { return promptArg }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    return String(decoding: data, as: UTF8.self)
  }

  switch cmd {
  case "mcp":
    MCPServer(client: client).run()
    return 0
  case "shell-mcp":
    ShellMCPServer(configURL: client.configURL, dataDir: client.dataDir).run()
    return 0
  case "serve":
    try client.ensureLaunched()
    return 0
  case "health":
    try printResult(try client.health())
    return 0
  case "doctor":
    var includeAX = false
    for a in rest {
      if a == "--ax" {
        includeAX = true
      } else {
        throw Problem("Unknown option: \(a)")
      }
    }
    try printResult(WorkerDoctor.run(client: client, includeAX: includeAX))
    return 0
  case "sync-skills":
    var customTargets: [String] = []
    var i = 0
    while i < rest.count {
      let a = rest[i]
      if a == "--target" {
        customTargets.append(try nextValue(&i, a))
      } else {
        throw Problem("Unknown option: \(a)")
      }
      i += 1
    }
    let synced = try WorkerClient.syncSharedSkill(customTargets: customTargets)
    try printResult(["synced": synced, "count": synced.count])
    return 0
  case "install-cli":
    let path = try WorkerClient.installCLISymlink()
    let wrapperPath = URL(fileURLWithPath: path)
      .deletingLastPathComponent()
      .appendingPathComponent("gemini-worker-shell-mcp").path
    try printResult([
      "installed": path,
      "shell_mcp_wrapper": wrapperPath,
    ])
    return 0
  case "connect":
    var targetClient: String? = nil
    var writeCfg = false
    var removeCfg = false
    var forceCfg = false
    for a in rest {
      switch a {
      case "--write": writeCfg = true
      case "--remove": removeCfg = true
      case "--force": forceCfg = true
      default:
        if a.hasPrefix("--") { throw CLIUsageError("Unknown option: \(a)") }
        if targetClient == nil {
          targetClient = a
        } else {
          throw CLIUsageError("Unexpected argument: \(a)")
        }
      }
    }
    guard let targetClient else {
      throw CLIUsageError(
        "Usage: GeminiWorker connect <agy|codex|claude|cursor|opencode|openclaw|pi|dsh|status> [--write|--remove] [--force]"
      )
    }
    try printResult(
      try ClientIntegration.connect(
        client: targetClient, write: writeCfg, remove: removeCfg, force: forceCfg, dataDir: client.dataDir))
    return 0
  case "install-plugin":
    var target = "all"
    var uninstall = false
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--target":
        target = try nextValue(&i, a)
      case "--uninstall":
        uninstall = true
      default:
        throw Problem("Unknown option: \(a)")
      }
      i += 1
    }
    try printResult(
      try ClientIntegration.installPlugin(
        target: target, uninstall: uninstall, dataDir: client.dataDir))
    return 0
  case "relay-hook":
    var harnessOverride: RelayHarness? = nil
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--harness":
        harnessOverride = try RelayHarness.parse(try nextValue(&i, a))
      default:
        throw Problem("Unknown option: \(a)")
      }
      i += 1
    }
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let output = RelayHook.process(
      stdinData: input, dataDir: client.dataDir, harnessOverride: harnessOverride)
    print(try formatWorkerJSON(output, pretty: false))
    return 0
  case "relay-state":
    guard let sub = rest.first else {
      throw Problem("Usage: GeminiWorker relay-state <get|set|off|list> [--session KEY] [...]")
    }
    let subArgs = Array(rest.dropFirst())
    func nextSub(_ i: inout Int, _ flag: String) throws -> String {
      guard i + 1 < subArgs.count else { throw Problem("Missing value for \(flag)") }
      i += 1
      return subArgs[i]
    }
    switch sub {
    case "list":
      let items = RelayStore.list(in: client.dataDir)
      let raw = try JSONEncoder().encode(items)
      let parsed = (try? JSONSerialization.jsonObject(with: raw)) ?? []
      try printResult(["relays": parsed, "count": items.count])
      return 0
    case "get":
      var session = "default"
      var i = 0
      while i < subArgs.count {
        if subArgs[i] == "--session" {
          session = try nextSub(&i, "--session")
        } else {
          throw Problem("Unknown option: \(subArgs[i])")
        }
        i += 1
      }
      if let b = RelayStore.load(sessionKey: session, in: client.dataDir),
        let data = try? JSONEncoder().encode(b),
        let obj = try? JSONSerialization.jsonObject(with: data)
      {
        try printResult(obj)
      } else {
        try printResult([
          "session_key": RelayStore.normalizeSessionKey(session),
          "relay_enabled": false,
        ])
      }
      return 0
    case "off":
      var session = "default"
      var i = 0
      while i < subArgs.count {
        if subArgs[i] == "--session" {
          session = try nextSub(&i, "--session")
        } else {
          throw Problem("Unknown option: \(subArgs[i])")
        }
        i += 1
      }
      let updated = try RelayStore.update(
        sessionKey: session, in: client.dataDir, relayEnabled: false)
      let data = try JSONEncoder().encode(updated)
      try printResult(try JSONSerialization.jsonObject(with: data))
      return 0
    case "set":
      var session = "default"
      var enabled: Bool? = nil
      var mode: String? = nil
      var model: String?? = nil
      var thinking: String?? = nil
      var subagentID: String?? = nil
      var lastJobID: String?? = nil
      var i = 0
      while i < subArgs.count {
        let a = subArgs[i]
        switch a {
        case "--session": session = try nextSub(&i, a)
        case "--enabled":
          let v = try nextSub(&i, a).lowercased()
          guard v == "true" || v == "false" else { throw Problem("Use --enabled true|false") }
          enabled = (v == "true")
        case "--mode": mode = try nextSub(&i, a)
        case "--model": model = try nextSub(&i, a)
        case "--thinking": thinking = try nextSub(&i, a)
        case "--subagent-id": subagentID = try nextSub(&i, a)
        case "--last-job-id": lastJobID = try nextSub(&i, a)
        default: throw Problem("Unknown option: \(a)")
        }
        i += 1
      }
      let updated = try RelayStore.update(
        sessionKey: session,
        in: client.dataDir,
        relayEnabled: enabled,
        mode: mode,
        model: model,
        thinking: thinking,
        subagentID: subagentID,
        lastJobID: lastJobID
      )
      let data = try JSONEncoder().encode(updated)
      try printResult(try JSONSerialization.jsonObject(with: data))
      return 0
    default:
      throw Problem("Unknown relay-state subcommand '\(sub)'. Use get, set, off, or list.")
    }
  case "mcp-http":
    guard let sub = rest.first else {
      throw Problem("Usage: GeminiWorker mcp-http <init|token|revoke|serve|serve-ts|funnel>")
    }
    let subArgs = Array(rest.dropFirst())
    func nextSub(_ i: inout Int, _ flag: String) throws -> String {
      guard i + 1 < subArgs.count else { throw Problem("Missing value for \(flag)") }
      i += 1
      return subArgs[i]
    }
    switch sub {
    case "init":
      let rotate = subArgs.contains("--rotate")
      for a in subArgs where a != "--rotate" {
        throw Problem("Unknown option: \(a)")
      }
      let res = try RemoteMCPConfigStore.loadOrInit(in: client.dataDir, rotate: rotate)
      try printResult([
        "created": res.created,
        "rotated": rotate,
        "config_path": RemoteMCPConfigStore.configURL(in: client.dataDir).path,
        "endpoint_path": "/\(res.config.path_secret)/mcp",
        "revoked_count": res.config.revoked_jtis.count,
      ])
      return 0
    case "token":
      var ttlSec = 1800
      var scope: RemoteTokenScope = .full
      var cidr: String? = nil
      var port: UInt16 = 18488
      var i = 0
      while i < subArgs.count {
        let a = subArgs[i]
        switch a {
        case "--ttl":
          ttlSec = try RemoteMCPSecurity.parseDurationSeconds(try nextSub(&i, a))
        case "--scope":
          let raw = try nextSub(&i, a).lowercased()
          guard let parsed = RemoteTokenScope(rawValue: raw) else {
            throw Problem("Invalid --scope '\(raw)'. Choose full or readonly.")
          }
          scope = parsed
        case "--cidr":
          cidr = try nextSub(&i, a)
        case "--port":
          guard let p = UInt16(try nextSub(&i, a)), p > 0 else {
            throw Problem("Invalid --port")
          }
          port = p
        default:
          throw Problem("Unknown option: \(a)")
        }
        i += 1
      }
      let loaded = try RemoteMCPConfigStore.loadOrInit(in: client.dataDir)
      let minted = try RemoteMCPAuth.mintToken(
        config: loaded.config, ttlSeconds: ttlSec, scope: scope, cidr: cidr)
      let iso = ISO8601DateFormatter().string(
        from: Date(timeIntervalSince1970: TimeInterval(minted.expiresAt)))
      let tokenOut: [String: Any] = [
        "token": minted.token,
        "jti": minted.jti,
        "scope": minted.scope.rawValue,
        "expires_at": iso,
        "cidr": minted.cidr ?? NSNull(),
        "local_url": "http://127.0.0.1:\(port)/\(loaded.config.path_secret)/mcp",
        "revoke_command": "gemini-worker mcp-http revoke \(minted.jti)",
      ]
      try printResult(tokenOut)
      return 0
    case "revoke":
      guard let jti = subArgs.first, subArgs.count == 1 else {
        throw Problem("Usage: GeminiWorker mcp-http revoke <jti>")
      }
      let updated = try RemoteMCPConfigStore.revoke(jti: jti, in: client.dataDir)
      try printResult(["revoked": jti, "revoked_count": updated.revoked_jtis.count])
      return 0
    case "serve":
      var opts = RemoteMCPServerOptions()
      var i = 0
      while i < subArgs.count {
        let a = subArgs[i]
        switch a {
        case "--host": opts.host = try nextSub(&i, a)
        case "--port":
          guard let p = UInt16(try nextSub(&i, a)) else { throw Problem("Invalid --port") }
          opts.port = p
        case "--allow-remote-bind": opts.allowRemoteBind = true
        case "--allow-query-token": opts.allowQueryToken = true
        case "--allow-origin": opts.allowedOrigins.insert(try nextSub(&i, a))
        case "--idle-timeout":
          guard let mins = Double(try nextSub(&i, a)), mins >= 0 else {
            throw Problem("Invalid --idle-timeout (minutes, >= 0)")
          }
          opts.idleTimeoutSeconds = mins * 60.0
        default:
          throw Problem("Unknown option: \(a)")
        }
        i += 1
      }
      let server = try RemoteMCPHTTPServer(client: client, options: opts)
      try server.start()
      let info: [String: Any] = [
        "listening": true,
        "host": opts.host,
        "port": Int(server.boundPort),
        "endpoint_path": "/\(server.pathSecret)/mcp",
        "idle_timeout_s": Int(opts.idleTimeoutSeconds),
        "allow_query_token": opts.allowQueryToken,
      ]
      fputs((try formatWorkerJSON(info, pretty: false)) + "\n", stderr)
      server.serveLoop()
      return 0
    case "serve-ts", "funnel":
      let mode = sub == "serve-ts" ? "serve" : "funnel"
      var action = "status"
      var port: UInt16 = 18488
      var i = 0
      while i < subArgs.count {
        let a = subArgs[i]
        if a == "--port" {
          guard let p = UInt16(try nextSub(&i, a)), p > 0 else { throw Problem("Invalid --port") }
          port = p
        } else if !a.hasPrefix("--") {
          action = a
        } else {
          throw Problem("Unknown option: \(a)")
        }
        i += 1
      }
      try printResult(
        try RemoteMCPTailscale.run(
          mode: mode, action: action, port: port, dataDir: client.dataDir))
      return 0
    default:
      throw Problem("Unknown mcp-http subcommand '\(sub)'. Use init, token, revoke, serve, serve-ts, or funnel.")
    }
  case "status":
    guard let jobID = rest.first, rest.count == 1 else {
      throw Problem("Usage: GeminiWorker status <job_id>")
    }
    try printResult(try client.result(jobID: jobID, waitSeconds: 0, includeAnswer: false))
    return 0
  case "cancel":
    var jobID: String?
    var force = false
    for a in rest {
      if a == "--force" {
        force = true
      } else if a.hasPrefix("--") {
        throw Problem("Unknown option: \(a)")
      } else if jobID == nil {
        jobID = a
      } else {
        throw Problem("Unexpected argument: \(a)")
      }
    }
    guard let jobID else {
      throw Problem("Usage: GeminiWorker cancel <job_id> [--force]")
    }
    try printResult(try client.cancel(jobID: jobID, force: force))
    return 0
  case "result":
    var jobID: String?
    var wait = 0
    var schemaArg: String?
    var i = 0
    while i < rest.count {
      let a = rest[i]
      if a == "--wait" {
        guard let v = Int(try nextValue(&i, a)) else { throw CLIUsageError("Invalid --wait value") }
        wait = v
      } else if a == "--schema" {
        schemaArg = try nextValue(&i, a)
      } else if a.hasPrefix("--") {
        throw CLIUsageError("Unknown option: \(a)")
      } else if jobID == nil {
        jobID = a
      } else {
        throw CLIUsageError("Unexpected argument: \(a)")
      }
      i += 1
    }
    guard let jobID else {
      throw CLIUsageError("Usage: GeminiWorker result <job_id> [--wait N] [--schema PATH|JSON]")
    }
    let loadedSchema = try schemaArg.map { try JSONSchemaValidator.loadSchema(from: $0) }
    var res = try client.result(jobID: jobID, waitSeconds: wait, includeAnswer: true)
    if let schema = loadedSchema {
      let state = res["state"] as? String ?? ""
      if state == "done", let answer = res["answer"] as? String {
        let check = JSONSchemaValidator.validateReplyText(answer, against: schema)
        res["schema_valid"] = check.valid
        if let src = check.source { res["schema_source"] = src }
        if check.valid, let parsed = check.parsed {
          res["parsed_json"] = parsed
        } else {
          res["schema_errors"] = check.errors
        }
        try printResult(res)
        return check.valid ? 0 : 1
      } else {
        res["schema_valid"] = false
        res["schema_errors"] = ["$: job is not in 'done' state (state=\(state))"]
        try printResult(res)
        return 1
      }
    }
    try printResult(res)
    return 0
  case "validate-schema":
    var schemaArg: String?
    var inputPath: String?
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--schema": schemaArg = try nextValue(&i, a)
      case "--input": inputPath = try nextValue(&i, a)
      default: throw CLIUsageError("Unknown option: \(a)")
      }
      i += 1
    }
    guard let schemaArg else {
      throw CLIUsageError("Usage: GeminiWorker validate-schema --schema PATH|JSON [--input PATH]")
    }
    let schema = try JSONSchemaValidator.loadSchema(from: schemaArg)
    let rawText: String
    if let inputPath {
      let expanded = (inputPath as NSString).expandingTildeInPath
      let resolved = expanded.hasPrefix("/")
        ? expanded
        : URL(
          fileURLWithPath: expanded,
          relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        ).standardizedFileURL.path
      let data = try SafeAttachmentReader.readRegularFileBounded(
        path: resolved, maxBytes: 4 * 1024 * 1024, allowSecretPaths: false
      ).data
      rawText = String(decoding: data, as: UTF8.self)
    } else {
      rawText = readStdinIfNeeded(nil)
    }
    let check = JSONSchemaValidator.validateReplyText(rawText, against: schema)
    var out: [String: Any] = ["schema_valid": check.valid]
    if let src = check.source { out["schema_source"] = src }
    if check.valid, let parsed = check.parsed {
      out["parsed_json"] = parsed
    } else {
      out["schema_errors"] = check.errors
    }
    try printResult(out)
    return check.valid ? 0 : 1
  case "conversations":
    var staleHours = 24
    var limit = 100
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--stale-hours":
        guard let v = Int(try nextValue(&i, a)), v >= 0 else {
          throw CLIUsageError("Invalid --stale-hours value")
        }
        staleHours = v
      case "--limit":
        guard let v = Int(try nextValue(&i, a)), v >= 1 else {
          throw CLIUsageError("Invalid --limit value")
        }
        limit = v
      default:
        throw CLIUsageError("Unknown option: \(a)")
      }
      i += 1
    }
    try printResult(try client.managedConversations(staleHours: staleHours, limit: limit))
    return 0
  case "recover":
    var jobID: String?
    var currentOnly = false
    for a in rest {
      if a == "--current-only" {
        currentOnly = true
      } else if a.hasPrefix("--") {
        throw Problem("Unknown option: \(a)")
      } else if jobID == nil {
        jobID = a
      } else {
        throw Problem("Unexpected argument: \(a)")
      }
    }
    guard let jobID else { throw Problem("Usage: GeminiWorker recover <job_id> [--current-only]") }
    try printResult(try client.recover(jobID: jobID, allowSwitch: !currentOnly))
    return 0
  case "usage":
    var refresh = false
    for a in rest {
      if a == "--refresh" { refresh = true } else { throw Problem("Unknown option: \(a)") }
    }
    try printResult(try client.usageLimits(refresh: refresh))
    return 0
  case "check-update":
    var cachedOnly = false
    for a in rest {
      if a == "--cached" { cachedOnly = true } else { throw Problem("Unknown option: \(a)") }
    }
    try printResult(try client.checkUpdate(cachedOnly: cachedOnly))
    return 0
  case "history":
    var limit = 20
    var stateFilter: String? = nil
    var statsOnly = false
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--limit":
        guard let v = Int(try nextValue(&i, a)), v >= 1 else {
          throw Problem("Invalid --limit value")
        }
        limit = v
      case "--state":
        stateFilter = try nextValue(&i, a)
      case "--stats":
        statsOnly = true
      default:
        throw Problem("Unknown option: \(a)")
      }
      i += 1
    }
    try printResult(try client.history(limit: limit, state: stateFilter, statsOnly: statsOnly))
    return 0
  case "prune":
    var days: Int? = nil
    var keep: Int? = nil
    var dryRun = false
    var vacuum = false
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--days":
        guard let v = Int(try nextValue(&i, a)), v >= 0 else {
          throw Problem("Invalid --days value")
        }
        days = v
      case "--keep":
        guard let v = Int(try nextValue(&i, a)), v >= 0 else {
          throw Problem("Invalid --keep value")
        }
        keep = v
      case "--dry-run":
        dryRun = true
      case "--vacuum":
        vacuum = true
      default:
        throw Problem("Unknown option: \(a)")
      }
      i += 1
    }
    try printResult(try client.prune(days: days, keep: keep, dryRun: dryRun, vacuum: vacuum))
    return 0
  case "clear-blocker":
    var confirm = false
    var keepDraft = false
    var cancelQueued = false
    var expectedDraftSHA256: String?
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--confirm": confirm = true
      case "--keep-draft": keepDraft = true
      case "--cancel-queued": cancelQueued = true
      case "--expected-draft-sha256": expectedDraftSHA256 = try nextValue(&i, a)
      default: throw Problem("Unknown option: \(a)")
      }
      i += 1
    }
    try printResult(
      try client.clearBlocker(
        confirmClear: confirm, clearDraft: !keepDraft, cancelQueued: cancelQueued,
        expectedDraftSHA256: expectedDraftSHA256))
    return 0
  case "watch":
    var ids: [String] = []
    var allActive = false
    var poll = 3.0
    var maxWait = 0.0
    var idleAlert = 0
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--all-active":
        allActive = true
      case "--poll":
        guard let v = Double(try nextValue(&i, a)) else { throw Problem("Invalid --poll") }
        poll = v
      case "--max-wait":
        guard let v = Double(try nextValue(&i, a)) else { throw Problem("Invalid --max-wait") }
        maxWait = v
      case "--idle-alert":
        guard let v = Int(try nextValue(&i, a)) else { throw Problem("Invalid --idle-alert") }
        idleAlert = v
      default:
        if a.hasPrefix("--") { throw Problem("Unknown option: \(a)") }
        ids.append(a)
      }
      i += 1
    }
    try printResult(
      try client.watch(
        jobIDs: ids, allActive: allActive, pollSeconds: poll, maxWait: maxWait, idleAlert: idleAlert
      ))
    return 0
  case "submit":
    var promptArg: String?
    var mode = "chat"
    var model: String?
    var thinking: String?
    var folder: String?
    var project: String?
    var timeout: Int?
    var requestID: String?
    var attachments: [String] = []
    var dryRun = false
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--prompt": promptArg = try nextValue(&i, a)
      case "--mode": mode = try nextValue(&i, a)
      case "--model": model = try nextValue(&i, a)
      case "--thinking": thinking = try nextValue(&i, a)
      case "--folder": folder = try nextValue(&i, a)
      case "--project": project = try nextValue(&i, a)
      case "--request-id": requestID = try nextValue(&i, a)
      case "--attach", "--image": attachments.append(try nextValue(&i, a))
      case "--dry-run": dryRun = true
      case "--timeout":
        guard let v = Int(try nextValue(&i, a)) else { throw CLIUsageError("Invalid --timeout") }
        timeout = v
      default:
        throw CLIUsageError("Unknown option: \(a)")
      }
      i += 1
    }
    let text = readStdinIfNeeded(promptArg)
    let req = try client.plan(
      prompt: text, mode: mode, model: model, thinking: thinking, folder: folder, timeout: timeout,
      project: project, attachments: attachments.isEmpty ? nil : attachments)
    try printResult(
      dryRun
        ? try client.dryRunPlan(request: req, requestID: requestID)
        : try client.enqueue(request: req, requestID: requestID))
    return 0
  case "image":
    var promptArg: String?
    var model: String?
    var aspectRatio: String?
    var outputDir: String?
    var provider: String?
    var timeout = 600
    var requestID: String?
    var attachments: [String] = []
    var dryRun = false
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--prompt": promptArg = try nextValue(&i, a)
      case "--model": model = try nextValue(&i, a)
      case "--aspect-ratio", "--aspect": aspectRatio = try nextValue(&i, a)
      case "--output-dir": outputDir = try nextValue(&i, a)
      case "--provider": provider = try nextValue(&i, a)
      case "--request-id": requestID = try nextValue(&i, a)
      case "--attach", "--image", "--ref": attachments.append(try nextValue(&i, a))
      case "--dry-run": dryRun = true
      case "--timeout":
        guard let v = Int(try nextValue(&i, a)) else { throw CLIUsageError("Invalid --timeout") }
        timeout = v
      default:
        throw CLIUsageError("Unknown option: \(a)")
      }
      i += 1
    }
    let text = readStdinIfNeeded(promptArg)
    let req = try client.planImage(
      prompt: text, model: model, aspectRatio: aspectRatio, outputDir: outputDir,
      timeout: timeout, attachments: attachments.isEmpty ? nil : attachments,
      provider: provider)
    try printResult(
      dryRun
        ? try client.dryRunPlan(request: req, requestID: requestID)
        : try client.enqueue(request: req, requestID: requestID))
    return 0
  case "video":
    var promptArg: String?
    var model: String?
    var duration: Int? = 10
    var aspectRatio: String? = "16:9"
    var format: String? = "video"
    var outputDir: String?
    var provider: String?
    var timeout = 600
    var requestID: String?
    var attachments: [String] = []
    var dryRun = false
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--prompt": promptArg = try nextValue(&i, a)
      case "--model": model = try nextValue(&i, a)
      case "--duration":
        guard let v = Int(try nextValue(&i, a)) else { throw CLIUsageError("Invalid --duration (use 10 or 15)") }
        duration = v
      case "--aspect-ratio", "--aspect": aspectRatio = try nextValue(&i, a)
      case "--format": format = try nextValue(&i, a)
      case "--output-dir": outputDir = try nextValue(&i, a)
      case "--provider": provider = try nextValue(&i, a)
      case "--request-id": requestID = try nextValue(&i, a)
      case "--attach", "--image", "--ref": attachments.append(try nextValue(&i, a))
      case "--dry-run": dryRun = true
      case "--timeout":
        guard let v = Int(try nextValue(&i, a)) else { throw CLIUsageError("Invalid --timeout") }
        timeout = v
      default:
        throw CLIUsageError("Unknown option: \(a)")
      }
      i += 1
    }
    let text = readStdinIfNeeded(promptArg)
    let req = try client.planVideo(
      prompt: text, model: model, duration: duration, aspectRatio: aspectRatio,
      format: format, outputDir: outputDir, timeout: timeout,
      attachments: attachments.isEmpty ? nil : attachments, provider: provider)
    try printResult(
      dryRun
        ? try client.dryRunPlan(request: req, requestID: requestID)
        : try client.enqueue(request: req, requestID: requestID))
    return 0
  case "followup":
    var jobID: String?
    var promptArg: String?
    var timeout: Int?
    var requestID: String?
    var attachments: [String] = []
    var dryRun = false
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--prompt": promptArg = try nextValue(&i, a)
      case "--request-id": requestID = try nextValue(&i, a)
      case "--attach", "--image": attachments.append(try nextValue(&i, a))
      case "--dry-run": dryRun = true
      case "--timeout":
        guard let v = Int(try nextValue(&i, a)) else { throw CLIUsageError("Invalid --timeout") }
        timeout = v
      default:
        if a.hasPrefix("--") { throw CLIUsageError("Unknown option: \(a)") }
        if jobID == nil { jobID = a } else { throw CLIUsageError("Unexpected argument: \(a)") }
      }
      i += 1
    }
    guard let jobID else {
      throw CLIUsageError("Usage: GeminiWorker followup <job_id> [--dry-run] [--attach FILE]... [--prompt TEXT]")
    }
    let text = readStdinIfNeeded(promptArg)
    try printResult(
      try client.followup(
        jobID: jobID, prompt: text, timeout: timeout, requestID: requestID,
        attachments: attachments.isEmpty ? nil : attachments, dryRun: dryRun))
    return 0
  case "answer":
    var jobID: String?
    var choice: Int?
    var textArg: String?
    var dismiss = false
    var expectedQuestionSHA256: String?
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--choice":
        guard let v = Int(try nextValue(&i, a)) else { throw Problem("Invalid --choice") }
        choice = v
      case "--text":
        textArg = try nextValue(&i, a)
      case "--dismiss":
        dismiss = true
      case "--expected-question-sha256":
        expectedQuestionSHA256 = try nextValue(&i, a)
      default:
        if a.hasPrefix("--") { throw Problem("Unknown option: \(a)") }
        if jobID == nil { jobID = a } else { throw Problem("Unexpected argument: \(a)") }
      }
      i += 1
    }
    guard let jobID else {
      throw Problem(
        "Usage: GeminiWorker answer <job_id> (--choice <1..N> | --text TEXT | --dismiss) [--expected-question-sha256 HASH]")
    }
    try printResult(
      try client.answerQuestion(
        jobID: jobID, choice: choice, text: textArg, dismiss: dismiss,
        expectedQuestionSHA256: expectedQuestionSHA256))
    return 0
  case "api-key":
    guard let sub = rest.first else {
      throw CLIUsageError(
        "Usage: GeminiWorker api-key <create|list|revoke> [options]"
      )
    }
    let subArgs = Array(rest.dropFirst())
    func nextSub(_ i: inout Int, _ flag: String) throws -> String {
      guard i + 1 < subArgs.count else { throw CLIUsageError("Missing value for \(flag)") }
      i += 1
      return subArgs[i]
    }
    switch sub {
    case "create":
      var keyID: String? = nil
      var label: String? = nil
      var scopes: [String] = []
      var cidrs: [String] = []
      var rpm = APIKeyStore.defaultRPMLimit
      var maxConc = APIKeyStore.defaultMaxConcurrentJobs
      var dailyQuota = APIKeyStore.defaultDailyJobQuota
      var dailyMediaQuota = APIKeyStore.defaultDailyMediaQuota
      var requireCallback = false
      var expiresAt: Double? = nil
      var i = 0
      while i < subArgs.count {
        let a = subArgs[i]
        switch a {
        case "--key-id", "--id":
          keyID = try nextSub(&i, a)
        case "--label", "--name":
          label = try nextSub(&i, a)
        case "--scopes", "--scope":
          scopes.append(try nextSub(&i, a))
        case "--cidr", "--allowed-cidrs":
          cidrs.append(try nextSub(&i, a))
        case "--rpm", "--rpm-limit":
          guard let v = Int(try nextSub(&i, a)) else {
            throw CLIUsageError("Invalid \(a) value")
          }
          rpm = v
        case "--max-concurrent", "--max-concurrent-jobs":
          guard let v = Int(try nextSub(&i, a)) else {
            throw CLIUsageError("Invalid \(a) value")
          }
          maxConc = v
        case "--daily-quota", "--daily-job-quota":
          guard let v = Int(try nextSub(&i, a)) else {
            throw CLIUsageError("Invalid \(a) value")
          }
          dailyQuota = v
        case "--daily-media-quota":
          guard let v = Int(try nextSub(&i, a)) else {
            throw CLIUsageError("Invalid \(a) value")
          }
          dailyMediaQuota = v
        case "--require-callback":
          requireCallback = true
        case "--ttl", "--expires-in":
          let ttl = try APIKeyStore.parseKeyTTLSeconds(try nextSub(&i, a))
          expiresAt = Date().timeIntervalSince1970 + ttl
        default:
          throw CLIUsageError("Unknown option: \(a)")
        }
        i += 1
      }
      let minted = try APIKeyStore.createKey(
        in: client.dataDir,
        keyID: keyID,
        label: label,
        scopes: scopes.isEmpty ? nil : scopes,
        allowedCIDRs: cidrs.isEmpty ? nil : cidrs,
        rpmLimit: rpm,
        maxConcurrentJobs: maxConc,
        dailyJobQuota: dailyQuota,
        dailyMediaQuota: dailyMediaQuota,
        requireCallback: requireCallback ? true : nil,
        expiresAt: expiresAt
      )
      try printResult([
        "api_key": minted.apiKey,
        "key": minted.record.publicSummary,
        "notice": "Store this api_key securely now; only its salted HMAC-SHA256 digest is saved on disk.",
        "revoke_command": "gemini-worker api-key revoke \(minted.record.key_id)",
      ])
      return 0
    case "list":
      if !subArgs.isEmpty {
        throw CLIUsageError("Usage: GeminiWorker api-key list")
      }
      let keys = try APIKeyStore.listKeys(in: client.dataDir).map(\.publicSummary)
      try printResult(["keys": keys, "count": keys.count])
      return 0
    case "revoke":
      var targetID: String? = nil
      var i = 0
      while i < subArgs.count {
        let a = subArgs[i]
        if a == "--key-id" || a == "--id" {
          targetID = try nextSub(&i, a)
        } else if a.hasPrefix("--") {
          throw CLIUsageError("Unknown option: \(a)")
        } else if targetID == nil {
          targetID = a
        } else {
          throw CLIUsageError("Unexpected argument: \(a)")
        }
        i += 1
      }
      guard let targetID else {
        throw CLIUsageError("Usage: GeminiWorker api-key revoke <key_id>")
      }
      let updated = try APIKeyStore.revokeKey(keyID: targetID, in: client.dataDir)
      try printResult([
        "revoked": updated.key_id,
        "key": updated.publicSummary,
      ])
      return 0
    default:
      throw CLIUsageError(
        "Unknown api-key subcommand '\(sub)'. Use create, list, or revoke."
      )
    }
  case "api-gateway":
    var gwArgs = rest
    if gwArgs.first == "serve" {
      gwArgs.removeFirst()
    }
    func nextGW(_ i: inout Int, _ flag: String) throws -> String {
      guard i + 1 < gwArgs.count else { throw CLIUsageError("Missing value for \(flag)") }
      i += 1
      return gwArgs[i]
    }
    var opts = APIGatewayOptions()
    var i = 0
    while i < gwArgs.count {
      let a = gwArgs[i]
      switch a {
      case "--host":
        opts.host = try nextGW(&i, a)
      case "--port":
        guard let p = UInt16(try nextGW(&i, a)) else {
          throw CLIUsageError("Invalid --port (expected 0..65535)")
        }
        opts.port = p
      case "--allow-origin":
        opts.allowedOrigins.insert(try nextGW(&i, a))
      case "--trust-proxy":
        opts.trustProxy = true
      case "--wait-timeout":
        guard let v = Double(try nextGW(&i, a)), v > 0 else {
          throw CLIUsageError("Invalid --wait-timeout (seconds > 0)")
        }
        opts.waitTimeoutSeconds = v
      case "--keepalive-seconds", "--keepalive":
        guard let v = Double(try nextGW(&i, a)), v > 0 else {
          throw CLIUsageError("Invalid --keepalive-seconds (seconds > 0)")
        }
        opts.keepaliveIntervalSeconds = v
      case "--allow-remote-bind", "--tailscale", "--funnel", "--serve-ts":
        throw Problem(
          "Option '\(a)' is prohibited in Phase 1. Phase 1 HTTP API Gateway strictly binds loopback only (127.0.0.1 or ::1)."
        )
      default:
        throw CLIUsageError("Unknown api-gateway option: \(a)")
      }
      i += 1
    }
    let server = try APIGatewayHTTPServer(client: client, options: opts)
    try server.start()
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let sigQueue = DispatchQueue(label: "GeminiWorker.api-gateway.signals")
    let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
    termSrc.setEventHandler { server.stop() }
    termSrc.resume()
    let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
    intSrc.setEventHandler { server.stop() }
    intSrc.resume()
    let startupInfo: [String: Any] = [
      "listening": true,
      "host": server.boundHost,
      "port": Int(server.boundPort),
      "loopback_only": true,
      "trust_proxy": opts.trustProxy,
      "deprecated": true,
      "replacement": "gateway/ (gemini-worker-gateway)",
    ]
    fputs((try formatWorkerJSON(startupInfo, pretty: false)) + "\n", stderr)
    fflush(stderr)
    withExtendedLifetime((termSrc, intSrc)) {
      server.serveLoop()
    }
    return 0
  default:
    return 2
  }
}
