import Foundation
import SQLite3

let workerAppVersion = "3.0.3"

struct WorkerClient {
  static let busyStates: Set<String> = ["queued", "starting", "sending", "running"]
  static let knownStates: Set<String> = [
    "queued", "starting", "sending", "running", "done", "error", "canceled", "unconfirmed",
  ]
  static let validModels: Set<String> = ["auto", "hydrogen", "neon", "carbon"]
  static let validThinking: Set<String> = ["low", "medium", "high"]
  static let normalStates: Set<String> = ["ready", "busy", "starting", "user_interacting"]

  static let blockingHints: [String: String] = [
    "paused": "Worker 已暂停派单，请在菜单栏点击「继续派单」。",
    "draft_present": "Gemini 输入框有未发送草稿。请清空草稿，或在用户明确确认后调用 clear_blocker(confirm_clear=true) 远程清空。",
    "existing_attachment": "Gemini 新对话输入框残留附件或文件夹选择。请先移除，或在用户明确确认后调用 clear_blocker(confirm_clear=true) 远程清理。",
    "busy_or_draft": "Gemini 输入框忙或存在未发送草稿。请检查窗口，或在用户明确确认后调用 clear_blocker(confirm_clear=true) 远程清理。",
    "dialog_or_minimized": "Gemini 窗口已最小化、隐藏或打开了弹窗/表单（最小化后无法使用）。请还原并保持完整窗口展开在桌面（可放在其他应用后面），或在用户确认后调用 clear_blocker(confirm_clear=true) 尝试还原。",
    "menu_or_dialog_open": "Gemini 窗口有未关闭的菜单或弹窗。请关闭，或在用户明确确认后调用 clear_blocker(confirm_clear=true) 远程关闭菜单。",
    "open_sidebar": "Gemini 左侧边栏已收起，请保持完整主窗口与左侧边栏展开，确保所有元素可读可点。",
    "open_full_window": "检测到非完整主窗口（如迷你悬浮框）。请切换回 Gemini 完整展开主窗口（可置于后台非焦点状态，但不可使用迷你框）。",
    "need_one_gemini_window": "请保持恰好一个 Gemini 完整主窗口展开在桌面（可置于其他窗口后面，不可最小化或隐藏）。",
    "open_gemini": "Gemini 客户端未运行，请先打开 Gemini.app。",
    "accessibility_required": "请在系统设置 → 隐私与安全性 → 辅助功能 中授权 Gemini Worker。",
    "config_error": "Worker 配置文件异常，请检查设置。",
    "composer_not_ready": "Gemini 输入框尚未就绪，请检查窗口是否完整展开、元素可见可点。",
    "ambiguous_selection": "Gemini 侧边栏会话选中状态异常，请点击单个会话或新对话。",
  ]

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
    (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? workerAppVersion
  }

  // MARK: - SQLite Helper

  private struct JobRow {
    let id: String
    let created: Double
    let changed: Double
    let state: String
    let request: String
    let conversation: String?
    let answer: String?
    let error: String?
    let parent: String?
    let restored: Bool
    let dedup: String?
  }

  private final class ClientDB {
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(at dataDir: URL) throws {
      try FileManager.default.createDirectory(
        at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let url = dataDir.appendingPathComponent("queue.sqlite")
      guard
        sqlite3_open_v2(
          url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
          == SQLITE_OK
      else {
        throw Problem("Failed to open queue.sqlite")
      }
      sqlite3_busy_timeout(db, 8000)
      _ = try? exec("PRAGMA journal_mode=WAL")
      _ = try? exec("PRAGMA synchronous=NORMAL")
      try exec(
        """
        CREATE TABLE IF NOT EXISTS jobs (
          id TEXT PRIMARY KEY, created REAL, changed REAL, state TEXT, request TEXT,
          conversation TEXT, answer TEXT, error TEXT, parent TEXT UNIQUE, restored INTEGER,
          dedup TEXT UNIQUE)
        """)
      try exec("CREATE INDEX IF NOT EXISTS worker_state ON jobs(state)")
      try exec("CREATE INDEX IF NOT EXISTS worker_state_changed ON jobs(state, changed)")
    }

    deinit {
      sqlite3_close(db)
    }

    func exec(_ sql: String, _ params: [Any?] = []) throws {
      _ = try query(sql, params)
    }

    func query(_ sql: String, _ params: [Any?] = []) throws -> [[String: Any]] {
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite_prepare"
        throw Problem(msg)
      }
      defer { sqlite3_finalize(stmt) }
      for (idx, value) in params.enumerated() {
        let i = Int32(idx + 1)
        switch value {
        case nil:
          sqlite3_bind_null(stmt, i)
        case let s as String:
          sqlite3_bind_text(stmt, i, s, -1, Self.transient)
        case let d as Double:
          sqlite3_bind_double(stmt, i, d)
        case let n as Int:
          sqlite3_bind_int64(stmt, i, Int64(n))
        case let n as Int64:
          sqlite3_bind_int64(stmt, i, n)
        case let b as Bool:
          sqlite3_bind_int64(stmt, i, b ? 1 : 0)
        default:
          sqlite3_bind_text(stmt, i, String(describing: value!), -1, Self.transient)
        }
      }
      var rows: [[String: Any]] = []
      while true {
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
          var row: [String: Any] = [:]
          let count = sqlite3_column_count(stmt)
          for c in 0..<count {
            let name = String(cString: sqlite3_column_name(stmt, c))
            switch sqlite3_column_type(stmt, c) {
            case SQLITE_NULL:
              break
            case SQLITE_INTEGER:
              row[name] = Int64(sqlite3_column_int64(stmt, c))
            case SQLITE_FLOAT:
              row[name] = sqlite3_column_double(stmt, c)
            case SQLITE_TEXT:
              if let ptr = sqlite3_column_text(stmt, c) {
                row[name] = String(cString: ptr)
              }
            default:
              if let ptr = sqlite3_column_text(stmt, c) {
                row[name] = String(cString: ptr)
              }
            }
          }
          rows.append(row)
        } else if rc == SQLITE_DONE {
          return rows
        } else {
          let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite_step"
          throw Problem(msg)
        }
      }
    }

    func getJob(_ id: String) throws -> JobRow {
      guard let raw = try query("SELECT * FROM jobs WHERE id=?", [id]).first else {
        throw Problem("Unknown job_id")
      }
      return parseJob(raw)
    }

    func parseJob(_ raw: [String: Any]) -> JobRow {
      JobRow(
        id: raw["id"] as? String ?? "",
        created: (raw["created"] as? Double) ?? Double(raw["created"] as? Int64 ?? 0),
        changed: (raw["changed"] as? Double) ?? Double(raw["changed"] as? Int64 ?? 0),
        state: raw["state"] as? String ?? "",
        request: raw["request"] as? String ?? "{}",
        conversation: raw["conversation"] as? String,
        answer: raw["answer"] as? String,
        error: raw["error"] as? String,
        parent: raw["parent"] as? String,
        restored: (raw["restored"] as? Int64 ?? 0) != 0,
        dedup: raw["dedup"] as? String
      )
    }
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

  private func runnerSnapshot() -> [String: Any]? {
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

  private func blockerInfo(_ snap: [String: Any]?) -> [String: Any] {
    guard let snap, let state = snap["state"] as? String, !state.isEmpty else { return [:] }
    if let hint = Self.blockingHints[state] {
      return ["worker_state": state, "blocked_reason": hint]
    }
    let running = (snap["running"] as? Int) ?? 0
    if !Self.normalStates.contains(state) && running == 0 {
      return [
        "worker_state": state,
        "blocked_reason": "Worker 当前阻塞（\(state)），请检查 Gemini 窗口状态。",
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

  func projectPrompt(_ prompt: String, project: String?) throws -> String {
    guard let project, !project.isEmpty else { return prompt }
    let encodedProjectData = try JSONSerialization.data(
      withJSONObject: [project], options: [.withoutEscapingSlashes])
    let encodedArray = String(decoding: encodedProjectData, as: UTF8.self)
    // Strip surrounding "[" and "]" to obtain the JSON-quoted string literal.
    let quotedProject = String(encodedArray.dropFirst().dropLast())
    let context =
      "当前项目目录：\(quotedProject)。"
      + "以此为工作起点，按项目目录解析相对路径，先遵循适用的 AGENTS.md。"
      + "关联目录是服务用户主目录或指定父目录，项目目录不缩小关联范围。"
      + "按本次派单范围访问相关项目，访问其他项目时遵循其适用规则。"
      + "如需额外系统权限，请说明待办并交回派单方。\n\n"
    guard context.count + prompt.count <= 24000 else {
      throw Problem("Shorten the prompt to fit the 24000 character limit with project context.")
    }
    return context + prompt
  }

  func plan(
    prompt: String,
    mode: String = "chat",
    model: String? = nil,
    thinking: String? = nil,
    folder: String? = nil,
    timeout: Int = 600,
    project: String? = nil
  ) throws -> [String: Any] {
    let message = try validatePrompt(prompt, timeout: timeout)
    guard mode == "chat" || mode == "task" else {
      throw Problem("Choose chat or task.")
    }
    let config = try loadSettings()
    guard let defaults = config[mode] as? [String: Any],
      let defaultModel = defaults["model"] as? String
    else {
      throw Problem("Invalid settings.json")
    }
    var resolvedModel = (model ?? defaultModel).lowercased()
    if resolvedModel.hasPrefix("4 ") {
      resolvedModel = String(resolvedModel.dropFirst(2))
    }
    guard Self.validModels.contains(resolvedModel), !(mode == "task" && resolvedModel == "auto")
    else {
      throw Problem("Choose hydrogen/neon/carbon. Auto is chat-only.")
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
      resolvedThinking = thinking ?? (resolvedModel == defaultModel ? defaultThinking : nil)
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
        finalPrompt = try projectPrompt(finalPrompt, project: proj)
      }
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
    return req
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
    var out: [String: Any] = ["stall_timeout_s": (req["timeout"] as? Int) ?? 600]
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
    let blocker = blockerInfo(snap)
    if let reason = blocker["blocked_reason"] as? String {
      return ["wait_reason": "worker_blocked", "wait_hint": reason]
    }
    let req = decodeJSONDict(row.request)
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
            "wait_hint": "同一 Gemini 对话尚有在途或更早排队任务，待其完成后自动接续。",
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
            "wait_hint":
              "与在途或更早排队任务目录相同或存在父子重叠，触发防写冲突串行排队；"
              + "Gemini Worker 支持多对话并发（上限 max_running），"
              + "并行任务需在 project 中传入互不相交的已存在子目录且不同时跑根目录任务。",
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
    if let limit, limit > 0, inflight.count >= limit {
      return [
        "wait_reason": "capacity_limit",
        "wait_hint": "当前并发数已达上限（max_running=\(limit)），等待空闲槽位。",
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
      preview.append(item)
    }
    return preview
  }

  private func summarize(_ row: JobRow, includeAnswer: Bool, db: ClientDB?) throws -> [String: Any] {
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

    if row.state == "running" {
      for (k, v) in activeJobTelemetry(runnerSnapshot(), jobID: row.id, req: req) { out[k] = v }
    } else if row.state == "queued" {
      let snap = runnerSnapshot()
      for (k, v) in blockerInfo(snap) { out[k] = v }
      let maxRunning = (try? loadSettings()["max_running"] as? Int)
      if let db {
        let inflight = try db.query(
          "SELECT * FROM jobs WHERE state IN ('starting','sending','running') ORDER BY rowid ASC"
        ).map(db.parseJob)
        let priorQueued = try db.query(
          "SELECT * FROM jobs WHERE state='queued' AND rowid < (SELECT rowid FROM jobs WHERE id=?) ORDER BY rowid ASC",
          [row.id]
        ).map(db.parseJob)
        for (k, v) in queueWaitInfo(
          row: row, inflight: inflight, priorQueued: priorQueued, snap: snap, maxRunning: maxRunning)
        {
          out[k] = v
        }
      }
    }
    if row.state == "done" {
      out["restored"] = row.restored
      if includeAnswer {
        out["answer"] = row.answer ?? NSNull()
      }
    }
    return out
  }

  // MARK: - Core Operations

  func health() throws -> [String: Any] {
    try ensureLaunched()
    let config = try loadSettings()
    let taskCfg = (config["task"] as? [String: Any]) ?? [:]
    let chatCfg = (config["chat"] as? [String: Any]) ?? [:]
    let aliases = Array(((config["folders"] as? [String: String]) ?? [:]).keys).sorted()
    let fixedRoot: Any =
      (taskCfg["fixed_home"] as? Bool) == true
      ? FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
      : NSNull()
    let extra: [String: Any] = [
      "client_version": clientVersion,
      "config_path": configURL.path,
      "defaults": ["chat": chatCfg, "task": taskCfg],
      "fixed_root": fixedRoot,
      "aliases": aliases,
      "usage": usageSnapshot() ?? NSNull(),
    ]

    let db = try ClientDB(at: dataDir)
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
        out["concurrency_hint"] =
          "存在因 project 目录相同或父子重叠而串行排队的任务；"
          + "Gemini Worker 支持多对话并发（上限 max_running），互不相交的已存在子目录可并行执行。"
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
    touchFile(dataDir.appendingPathComponent("probe"))
    let readyURL = dataDir.appendingPathComponent("ready.json")
    for _ in 0..<45 {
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
      Thread.sleep(forTimeInterval: 0.12)
    }
    var fallback: [String: Any] = ["state": "busy_or_unresponsive"]
    for (k, v) in extra { fallback[k] = v }
    return attachPreview(fallback)
  }

  func enqueue(request: [String: Any], parent: String? = nil, requestID: String? = nil) throws
    -> [String: Any]
  {
    if let requestID {
      guard requestID.range(of: #"^[a-zA-Z0-9._:-]{1,120}$"#, options: .regularExpression) != nil
      else {
        throw Problem("Invalid request_id")
      }
    }
    try ensureLaunched()
    let db = try ClientDB(at: dataDir)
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
      let old = decodeJSONDict(prior.request)
      guard let newPromptRaw = req["prompt"] as? String else {
        throw Problem("Use 1–24000 characters of plain text.")
      }
      let newTimeout = (req["timeout"] as? Int) ?? 600
      let oldProject = old["project"] as? String
      let combinedPrompt = try projectPrompt(newPromptRaw, project: oldProject)
      if let oldPrompt = old["prompt"] as? String, combinedPrompt == oldPrompt {
        throw Problem("Rephrase repeated prompts for unambiguous answer matching.")
      }
      var merged = old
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
      let dupRaw = try db.query("SELECT * FROM jobs WHERE dedup=?", [requestID]).first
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
      let childRaw = try db.query("SELECT id, state FROM jobs WHERE parent=?", [parent]).first,
      let childID = childRaw["id"] as? String
    {
      throw Problem("Continue from the latest job: \(childID)")
    }

    let key = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let ts = Date().timeIntervalSince1970
    try db.exec(
      "INSERT INTO jobs(id,created,changed,state,request,parent,dedup) VALUES(?,?,?,'queued',?,?,?)",
      [key, ts, ts, dataStr, parent, requestID]
    )
    try db.exec("COMMIT")
    committed = true
    return try summarize(try db.getJob(key), includeAnswer: false, db: db)
  }

  func followup(jobID: String, prompt: String, timeout: Int = 600, requestID: String? = nil) throws
    -> [String: Any]
  {
    let msg = try validatePrompt(prompt, timeout: timeout)
    return try enqueue(
      request: ["prompt": msg.prompt, "timeout": msg.timeout], parent: jobID, requestID: requestID)
  }

  func result(jobID: String, waitSeconds: Int = 0, includeAnswer: Bool = true) throws
    -> [String: Any]
  {
    let db = try ClientDB(at: dataDir)
    let clampedWait = Double(max(0, min(waitSeconds, 45)))
    let end = ProcessInfo.processInfo.systemUptime + clampedWait
    var blockedSince: Double? = nil
    while true {
      let row = try db.getJob(jobID)
      let mono = ProcessInfo.processInfo.systemUptime
      if row.state == "queued" {
        if !blockerInfo(runnerSnapshot()).isEmpty {
          if blockedSince == nil {
            blockedSince = mono
          } else if mono - (blockedSince ?? mono) >= 2.0 {
            var out = try summarize(row, includeAnswer: includeAnswer, db: db)
            if !isOnline() { out["error"] = "runner_offline" }
            return out
          }
        } else {
          blockedSince = nil
        }
      }
      if !Self.busyStates.contains(row.state) || mono >= end {
        var out = try summarize(row, includeAnswer: includeAnswer, db: db)
        if Self.busyStates.contains(row.state) && !isOnline() {
          out["error"] = "runner_offline"
        }
        return out
      }
      Thread.sleep(forTimeInterval: 0.35)
    }
  }

  func recover(jobID: String, allowSwitch: Bool = true) throws -> [String: Any] {
    let db = try ClientDB(at: dataDir)
    let job = try db.getJob(jobID)
    guard (job.state == "unconfirmed" || job.state == "done"),
      let conv = job.conversation, !conv.isEmpty
    else {
      throw Problem("Only a known unconfirmed or completed conversation can be read again.")
    }
    try ensureLaunched()
    try db.exec(
      "CREATE TABLE IF NOT EXISTS recovery (id TEXT PRIMARY KEY, requested REAL, error TEXT, allow_switch INTEGER)"
    )
    try? db.exec("ALTER TABLE recovery ADD COLUMN allow_switch INTEGER")
    try db.exec(
      "INSERT OR REPLACE INTO recovery(id,requested,error,allow_switch) VALUES(?,?,NULL,?)",
      [jobID, Date().timeIntervalSince1970, allowSwitch ? 1 : 0]
    )
    for _ in 0..<60 {
      let row = try db.query("SELECT error FROM recovery WHERE id=?", [jobID]).first
      if row == nil {
        return try result(jobID: jobID, waitSeconds: 0, includeAnswer: true)
      }
      if let err = row?["error"] as? String, !err.isEmpty {
        throw Problem(err)
      }
      Thread.sleep(forTimeInterval: 0.2)
    }
    throw Problem("recovery_pending_check_status")
  }

  func watch(
    jobIDs: [String],
    allActive: Bool = false,
    pollSeconds: Double = 3.0,
    maxWait: Double = 0.0,
    idleAlert: Int = 0,
    blockerGrace: Double = 5.0
  ) throws -> [String: Any] {
    let db = try ClientDB(at: dataDir)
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
    var blockedSince: Double? = nil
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
        return [
          "event": "job_finished",
          "triggered_ids": finished,
          "jobs": jobsView,
          "usage_summary": usageSummary,
        ]
      }

      let hasQueued = rows.contains { $0.state == "queued" }
      let blocker = hasQueued ? blockerInfo(snap) : [:]
      if !blocker.isEmpty {
        if blockedSince == nil {
          blockedSince = nowMono
        } else if nowMono - (blockedSince ?? nowMono) >= blockerGrace {
          var out: [String: Any] = [
            "event": "worker_blocked",
            "jobs": jobsView,
            "usage_summary": usageSummary,
          ]
          for (k, v) in blocker { out[k] = v }
          return out
        }
      } else {
        blockedSince = nil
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
      Thread.sleep(forTimeInterval: interval)
    }
  }

  func cancel(jobID: String) throws -> [String: Any] {
    let db = try ClientDB(at: dataDir)
    try db.exec("BEGIN IMMEDIATE")
    var committed = false
    defer {
      if !committed { try? db.exec("ROLLBACK") }
    }
    let row = try db.getJob(jobID)
    if row.state == "queued" {
      try db.exec(
        "UPDATE jobs SET state='canceled',changed=?,parent=NULL WHERE id=?",
        [Date().timeIntervalSince1970, jobID]
      )
    } else if Self.busyStates.contains(row.state) {
      touchFile(dataDir.appendingPathComponent(jobID + ".cancel"))
    }
    try db.exec("COMMIT")
    committed = true
    var job = try result(jobID: jobID, waitSeconds: 1, includeAnswer: true)
    if let state = job["state"] as? String, Self.busyStates.contains(state) {
      job["cancel_requested"] = true
    }
    return job
  }

  private func runMaintenance(_ op: String, timeoutSteps: Int = 75) throws -> [String: Any] {
    try ensureLaunched()
    let reqID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let db = try ClientDB(at: dataDir)
    try db.exec(
      "CREATE TABLE IF NOT EXISTS maintenance (id TEXT PRIMARY KEY, op TEXT, requested REAL, done REAL, result TEXT, error TEXT)"
    )
    try db.exec(
      "INSERT INTO maintenance(id,op,requested) VALUES(?,?,?)",
      [reqID, op, Date().timeIntervalSince1970]
    )
    touchFile(dataDir.appendingPathComponent("probe"))
    for _ in 0..<timeoutSteps {
      if let row = try db.query(
        "SELECT done, result, error FROM maintenance WHERE id=?", [reqID]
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
      Thread.sleep(forTimeInterval: 0.2)
    }
    throw Problem("\(op)_timeout")
  }

  func usageLimits(refresh: Bool = false) throws -> [String: Any] {
    if !refresh, var cached = usageSnapshot(), cached["fetched_at"] != nil {
      cached["source"] = "cache"
      return cached
    }
    var fresh = try runMaintenance("refresh_usage", timeoutSteps: 90)
    if var latest = usageSnapshot() {
      latest["source"] = "live"
      return latest
    }
    fresh["source"] = "live"
    return fresh
  }

  func clearBlocker(confirmClear: Bool, clearDraft: Bool = true, cancelQueued: Bool = false) throws
    -> [String: Any]
  {
    guard confirmClear else {
      throw Problem(
        "Explicit user confirmation required: ask the user first, then pass confirm_clear=True.")
    }
    guard clearDraft || cancelQueued else {
      throw Problem("Choose at least one action: clear_draft=True or cancel_queued=True.")
    }
    var canceledIDs: [String] = []
    if cancelQueued {
      let db = try ClientDB(at: dataDir)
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
          [Date().timeIntervalSince1970]
        )
      }
      try db.exec("COMMIT")
      committed = true
    }
    var composerReport: Any = NSNull()
    if clearDraft {
      composerReport = try runMaintenance("clear_composer", timeoutSteps: 75)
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
    let db = try ClientDB(at: dataDir)
    let dbURL = dataDir.appendingPathComponent("queue.sqlite")
    let journalMode =
      (try? db.query("PRAGMA journal_mode").first?["journal_mode"] as? String)?.lowercased()
      ?? "unknown"

    func intVal(_ raw: Any?) -> Int {
      if let n = raw as? Int64 { return Int(n) }
      if let n = raw as? Int { return n }
      if let s = raw as? String, let n = Int(s) { return n }
      return 0
    }

    var byState: [String: Int] = [:]
    var totalJobs = 0
    for row in try db.query("SELECT state, COUNT(*) AS c FROM jobs GROUP BY state") {
      let st = (row["state"] as? String) ?? "unknown"
      let count = intVal(row["c"])
      byState[st] = count
      totalJobs += count
    }

    var byError: [String: Int] = [:]
    for row in try db.query(
      "SELECT error, COUNT(*) AS c FROM jobs WHERE error IS NOT NULL AND error != '' GROUP BY error ORDER BY c DESC"
    ) {
      if let err = row["error"] as? String, !err.isEmpty {
        byError[err] = intVal(row["c"])
      }
    }

    let maintCount =
      (try? db.query("SELECT COUNT(*) AS c FROM maintenance").first).map { intVal($0["c"]) } ?? 0
    let recoveryCount =
      (try? db.query("SELECT COUNT(*) AS c FROM recovery").first).map { intVal($0["c"]) } ?? 0

    let cfg = try? loadSettings()
    let retentionDays = (cfg?["retention_days"] as? Int) ?? Preferences.defaultRetentionDays
    let retentionMaxJobs = (cfg?["retention_max_jobs"] as? Int) ?? Preferences.defaultRetentionMaxJobs

    var out: [String: Any] = [
      "db_path": dbURL.path,
      "db_size_bytes": Jobs.databaseTotalBytes(at: dbURL),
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
          [st, clampedLimit]
        ).map(db.parseJob)
      } else {
        rows = try db.query(
          "SELECT * FROM jobs ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC LIMIT ?",
          [clampedLimit]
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
        return item
      }
    }
    return out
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
    try FileManager.default.createDirectory(
      at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let jobs = try Jobs(dataDir.appendingPathComponent("queue.sqlite"))
    let report = try jobs.prune(
      maxAgeDays: effectiveDays,
      maxTerminalJobs: effectiveKeep,
      dryRun: dryRun,
      vacuum: vacuum
    )
    return report.asDictionary
  }

  // MARK: - Skill Sync & CLI Symlink Helpers

  static func syncSharedSkill() throws -> [String] {
    guard let src = WorkerPaths.bundledSkillURL else {
      throw Problem("Bundled SKILL.md not found inside Gemini Worker.app.")
    }
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser
    let targets = [
      home.appendingPathComponent(".gemini/config/skills"),
      home.appendingPathComponent(".codex/skills"),
      home.appendingPathComponent(".claude/skills"),
      home.appendingPathComponent(".dsh/skills"),
    ]
    let content = try Data(contentsOf: src)
    var synced: [String] = []
    for root in targets {
      let parent = root.deletingLastPathComponent()
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
        continue
      }
      let destDir = root.appendingPathComponent("gemini-worker", isDirectory: true)
      try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
      let destFile = destDir.appendingPathComponent("SKILL.md")
      try content.write(to: destFile, options: .atomic)
      synced.append(destFile.path)
    }
    return synced
  }

  static func installCLISymlink(targetDir: URL? = nil) throws -> String {
    let fm = FileManager.default
    let dir = targetDir ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let link = dir.appendingPathComponent("gemini-worker")
    let exePath: String
    if Bundle.main.bundleURL.pathExtension == "app",
      let bundleExe = Bundle.main.executableURL?.path
    {
      exePath = bundleExe
    } else if fm.isExecutableFile(atPath: WorkerPaths.defaultInstalledExecutablePath) {
      exePath = WorkerPaths.defaultInstalledExecutablePath
    } else {
      exePath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    }
    if fm.fileExists(atPath: link.path) || (try? fm.attributesOfItem(atPath: link.path)) != nil {
      try fm.removeItem(at: link)
    }
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: exePath)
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
  guard let cmd = args.first else { return 64 }
  let rest = Array(args.dropFirst())
  let client = WorkerClient()

  func printResult(_ value: Any) throws {
    print(try formatWorkerJSON(value, pretty: true))
  }

  func nextValue(_ i: inout Int, _ flag: String) throws -> String {
    guard i + 1 < rest.count else { throw Problem("Missing value for \(flag)") }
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
  case "serve":
    try client.ensureLaunched()
    return 0
  case "health":
    try printResult(try client.health())
    return 0
  case "sync-skills":
    let synced = try WorkerClient.syncSharedSkill()
    try printResult(["synced": synced, "count": synced.count])
    return 0
  case "install-cli":
    let path = try WorkerClient.installCLISymlink()
    try printResult(["installed": path])
    return 0
  case "status":
    guard let jobID = rest.first, rest.count == 1 else {
      throw Problem("Usage: GeminiWorker status <job_id>")
    }
    try printResult(try client.result(jobID: jobID, waitSeconds: 0, includeAnswer: false))
    return 0
  case "cancel":
    guard let jobID = rest.first, rest.count == 1 else {
      throw Problem("Usage: GeminiWorker cancel <job_id>")
    }
    try printResult(try client.cancel(jobID: jobID))
    return 0
  case "result":
    var jobID: String?
    var wait = 0
    var i = 0
    while i < rest.count {
      let a = rest[i]
      if a == "--wait" {
        guard let v = Int(try nextValue(&i, a)) else { throw Problem("Invalid --wait value") }
        wait = v
      } else if a.hasPrefix("--") {
        throw Problem("Unknown option: \(a)")
      } else if jobID == nil {
        jobID = a
      } else {
        throw Problem("Unexpected argument: \(a)")
      }
      i += 1
    }
    guard let jobID else { throw Problem("Usage: GeminiWorker result <job_id> [--wait N]") }
    try printResult(try client.result(jobID: jobID, waitSeconds: wait, includeAnswer: true))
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
    for a in rest {
      switch a {
      case "--confirm": confirm = true
      case "--keep-draft": keepDraft = true
      case "--cancel-queued": cancelQueued = true
      default: throw Problem("Unknown option: \(a)")
      }
    }
    try printResult(
      try client.clearBlocker(
        confirmClear: confirm, clearDraft: !keepDraft, cancelQueued: cancelQueued))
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
    var timeout = 600
    var requestID: String?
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
      case "--timeout":
        guard let v = Int(try nextValue(&i, a)) else { throw Problem("Invalid --timeout") }
        timeout = v
      default:
        throw Problem("Unknown option: \(a)")
      }
      i += 1
    }
    let text = readStdinIfNeeded(promptArg)
    let req = try client.plan(
      prompt: text, mode: mode, model: model, thinking: thinking, folder: folder, timeout: timeout,
      project: project)
    try printResult(try client.enqueue(request: req, requestID: requestID))
    return 0
  case "followup":
    var jobID: String?
    var promptArg: String?
    var timeout = 600
    var requestID: String?
    var i = 0
    while i < rest.count {
      let a = rest[i]
      switch a {
      case "--prompt": promptArg = try nextValue(&i, a)
      case "--request-id": requestID = try nextValue(&i, a)
      case "--timeout":
        guard let v = Int(try nextValue(&i, a)) else { throw Problem("Invalid --timeout") }
        timeout = v
      default:
        if a.hasPrefix("--") { throw Problem("Unknown option: \(a)") }
        if jobID == nil { jobID = a } else { throw Problem("Unexpected argument: \(a)") }
      }
      i += 1
    }
    guard let jobID else { throw Problem("Usage: GeminiWorker followup <job_id> [--prompt TEXT]") }
    let text = readStdinIfNeeded(promptArg)
    try printResult(
      try client.followup(jobID: jobID, prompt: text, timeout: timeout, requestID: requestID))
    return 0
  default:
    return 64
  }
}

// MARK: - Built-in Offline Self-Tests

func checkWorkerClient() throws {
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent("gemini-worker-client-\(UUID().uuidString)")
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }

  let cfg = dir.appendingPathComponent("settings.json")
  WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
  let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
  let loaded = try client.loadSettings()
  precondition((loaded["max_running"] as? Int) == 5)

  // Task planning with fixed_home=true attaches resolved home.
  let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
  let plannedHome = try client.plan(prompt: "read", mode: "task")
  precondition((plannedHome["folder"] as? String) == home)

  // Dedup + mismatch rejection.
  let job1 = try client.enqueue(request: try client.plan(prompt: "hello"), requestID: "req-1")
  let job2 = try client.enqueue(request: try client.plan(prompt: "hello"), requestID: "req-1")
  precondition((job1["job_id"] as? String) == (job2["job_id"] as? String))
  var dupFailed = false
  do {
    _ = try client.enqueue(request: try client.plan(prompt: "other"), requestID: "req-1")
  } catch { dupFailed = true }
  precondition(dupFailed)

  // Clear blocker requires explicit confirmation.
  var clearRejected = false
  do {
    _ = try client.clearBlocker(confirmClear: false)
  } catch { clearRejected = true }
  precondition(clearRejected)

  // Cancel queued job immediately transitions to canceled.
  let jid = job1["job_id"] as! String
  let canceled = try client.cancel(jobID: jid)
  precondition((canceled["state"] as? String) == "canceled")

  // Watch exits immediately on already-finished job.
  let watched = try client.watch(jobIDs: [jid], pollSeconds: 0.1, maxWait: 1.0)
  precondition((watched["event"] as? String) == "job_finished")

  // History & prune work cleanly offline and confirm WAL mode.
  let hist = try client.history(limit: 10, state: nil, statsOnly: false)
  precondition((hist["wal_mode"] as? Bool) == true)
  precondition((hist["total_jobs"] as? Int) == 1)
  let dryPrune = try client.prune(days: 0, keep: 0, dryRun: true, vacuum: false)
  precondition((dryPrune["deleted_jobs"] as? Int) == 0)
}
