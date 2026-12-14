import AppKit
import SQLite3

struct WorkerPaths {
  static let legacyData: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Gemini Desktop Worker", isDirectory: true)
  static let data: URL = {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_WORKER_DATA_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Gemini Worker", isDirectory: true)
  }()
  /// Data directory resolved for CLI/MCP clients (falls back to legacy directory if migration has not occurred yet).
  static func resolvedClientData() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_WORKER_DATA_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
    }
    let fm = FileManager.default
    if !fm.fileExists(atPath: data.path), fm.fileExists(atPath: legacyData.path) {
      return legacyData
    }
    return data
  }
  static let config: URL = {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_WORKER_CONFIG"], !custom.isEmpty {
      return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
    }
    return data.appendingPathComponent("settings.json")
  }()
  static func resolvedClientConfig() -> URL {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_WORKER_CONFIG"], !custom.isEmpty {
      return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
    }
    return resolvedClientData().appendingPathComponent("settings.json")
  }
  static var paused: URL { data.appendingPathComponent("paused") }
  static var probe: URL { data.appendingPathComponent("probe") }
  static var ready: URL { data.appendingPathComponent("ready.json") }
  static var usage: URL { data.appendingPathComponent("usage.json") }
  static func cancel(_ id: String) -> URL { data.appendingPathComponent(id + ".cancel") }

  static let defaultInstalledAppPath = "/Applications/Gemini Worker.app"
  static let defaultInstalledExecutablePath = "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker"

  static var currentAppBundleURL: URL {
    if Bundle.main.bundleURL.pathExtension == "app" {
      return Bundle.main.bundleURL
    }
    return URL(fileURLWithPath: defaultInstalledAppPath, isDirectory: true)
  }

  static var bundledSkillURL: URL? {
    let fm = FileManager.default
    if let res = Bundle.main.resourceURL {
      let bundled = res.appendingPathComponent("SKILL.md")
      if fm.fileExists(atPath: bundled.path) { return bundled }
    }
    let cwdSkill = URL(fileURLWithPath: fm.currentDirectoryPath)
      .appendingPathComponent("skills/gemini-worker/SKILL.md")
    if fm.fileExists(atPath: cwdSkill.path) { return cwdSkill }
    return nil
  }

  static var bundledDSHAdapterPath: String {
    if let res = Bundle.main.resourceURL {
      let bundled = res.appendingPathComponent("adapters/dsh/dsh-project.mjs")
      if FileManager.default.fileExists(atPath: bundled.path) { return bundled.path }
    }
    return "/Applications/Gemini Worker.app/Contents/Resources/adapters/dsh/dsh-project.mjs"
  }

  /// Ensure a default settings.json exists so first-run launch works out of the box with zero external setup.
  static func ensureDefaultSettingsIfNeeded(at file: URL = config) {
    let fm = FileManager.default
    if fm.fileExists(atPath: file.path) { return }
    let dir = file.deletingLastPathComponent()
    try? fm.createDirectory(
      at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let payload: [String: Any] = [
      "chat": ["model": "carbon", "thinking": "high"],
      "task": ["model": "carbon", "fixed_home": true, "folder": NSNull()],
      "max_running": Preferences.defaultMaxRunning,
      "auto_restart_gemini_mb": Preferences.defaultAutoRestartGeminiMB,
      "retention_days": Preferences.defaultRetentionDays,
      "retention_max_jobs": Preferences.defaultRetentionMaxJobs,
      "folders": [String: String](),
    ]
    guard let raw = try? JSONSerialization.data(
      withJSONObject: payload, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { return }
    var bytes = raw
    bytes.append(0x0A)
    try? bytes.write(to: file, options: .atomic)
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }

  /// One-time migration from legacy `Gemini Desktop Worker` directory into `Gemini Worker`.
  static func migrateLegacyStorageIfNeeded() {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_WORKER_DATA_DIR"], !custom.isEmpty {
      return
    }
    let fm = FileManager.default
    if !fm.fileExists(atPath: data.path), fm.fileExists(atPath: legacyData.path) {
      try? fm.createDirectory(
        at: data.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? fm.moveItem(at: legacyData, to: data)
    }
  }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
typealias Record = [String: String]

struct QueuePruneReport {
  let dryRun: Bool
  let retentionDays: Int
  let retentionMaxJobs: Int
  let deletedJobs: Int
  let deletedMaintenance: Int
  let deletedRecovery: Int
  let remainingJobs: Int
  let remainingTerminalJobs: Int
  let dbSizeBeforeBytes: Int64
  let dbSizeAfterBytes: Int64
  let journalMode: String
  let walMode: Bool
  let checkpointed: Bool
  let vacuumed: Bool

  var asDictionary: [String: Any] {
    [
      "dry_run": dryRun,
      "retention_days": retentionDays,
      "retention_max_jobs": retentionMaxJobs,
      "deleted_jobs": deletedJobs,
      "deleted_maintenance": deletedMaintenance,
      "deleted_recovery": deletedRecovery,
      "remaining_jobs": remainingJobs,
      "remaining_terminal_jobs": remainingTerminalJobs,
      "db_size_before_bytes": dbSizeBeforeBytes,
      "db_size_after_bytes": dbSizeAfterBytes,
      "journal_mode": journalMode,
      "wal_mode": walMode,
      "checkpointed": checkpointed,
      "vacuumed": vacuumed,
    ]
  }
}

final class Jobs {
  private var db: OpaquePointer?
  let url: URL
  init(_ url: URL) throws {
    self.url = url
    guard
      sqlite3_open_v2(
        url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        == SQLITE_OK
    else { throw Problem("db_open") }
    sqlite3_busy_timeout(db, 5000)
    _ = try? query("PRAGMA journal_mode=WAL")
    _ = try? query("PRAGMA synchronous=NORMAL")
    try query(
      """
      CREATE TABLE IF NOT EXISTS jobs (
      id TEXT PRIMARY KEY, created REAL, changed REAL, state TEXT, request TEXT,
      conversation TEXT, answer TEXT, error TEXT, parent TEXT UNIQUE, restored INTEGER,
      dedup TEXT UNIQUE)
      """)
    try query("CREATE INDEX IF NOT EXISTS worker_state ON jobs(state)")
    try query("CREATE INDEX IF NOT EXISTS worker_state_changed ON jobs(state, changed)")
    try query(
      "CREATE TABLE IF NOT EXISTS recovery (id TEXT PRIMARY KEY, requested REAL, error TEXT, allow_switch INTEGER)")
    _ = try? query("ALTER TABLE recovery ADD COLUMN allow_switch INTEGER")
    try query(
      "CREATE TABLE IF NOT EXISTS maintenance (id TEXT PRIMARY KEY, op TEXT, requested REAL, done REAL, result TEXT, error TEXT)")
  }
  deinit { sqlite3_close(db) }
  var changes: Int32 { sqlite3_changes(db) }

  static func databaseTotalBytes(at dbURL: URL) -> Int64 {
    let fm = FileManager.default
    let candidates = [dbURL.path, dbURL.path + "-wal", dbURL.path + "-shm"]
    var total: Int64 = 0
    for path in candidates {
      if let attrs = try? fm.attributesOfItem(atPath: path),
        let size = attrs[.size] as? NSNumber
      {
        total += size.int64Value
      }
    }
    return total
  }

  func currentJournalMode() -> String {
    (try? query("PRAGMA journal_mode").first?["journal_mode"])?.lowercased() ?? "unknown"
  }

  private func deleteIDs(_ ids: [String], table: String, extraPredicate: String) throws -> Int {
    guard !ids.isEmpty else { return 0 }
    var deleted = 0
    let chunkSize = 200
    var idx = 0
    while idx < ids.count {
      let end = min(idx + chunkSize, ids.count)
      let slice = Array(ids[idx..<end])
      let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
      try query(
        "DELETE FROM \(table) WHERE id IN (\(placeholders)) AND \(extraPredicate)",
        slice.map { Optional($0) }
      )
      deleted += Int(changes)
      idx = end
    }
    return deleted
  }

  func prune(
    maxAgeDays: Int = Preferences.defaultRetentionDays,
    maxTerminalJobs: Int = Preferences.defaultRetentionMaxJobs,
    dryRun: Bool = false,
    vacuum: Bool = false,
    nowTS: Double = Date().timeIntervalSince1970
  ) throws -> QueuePruneReport {
    try require(maxAgeDays >= 0 && maxTerminalJobs >= 0, "invalid_retention_params")
    let sizeBefore = Self.databaseTotalBytes(at: url)
    let mode = currentJournalMode()
    let isWAL = (mode == "wal")
    let retentionEnabled = maxAgeDays > 0 || maxTerminalJobs > 0
    let cutoff: Double? = maxAgeDays > 0 ? (nowTS - Double(maxAgeDays) * 86400.0) : nil
    let auxKeep = maxTerminalJobs > 0 ? min(maxTerminalJobs, 200) : 0

    var inTxn = false
    if !dryRun {
      try query("BEGIN IMMEDIATE")
      inTxn = true
    }
    defer {
      if inTxn { _ = try? query("ROLLBACK") }
    }

    let totalBefore = Int((try query("SELECT COUNT(*) AS c FROM jobs").first?["c"]) ?? "0") ?? 0
    let terminalRows = try query(
      """
      SELECT id, COALESCE(changed, created, 0) AS ts FROM jobs
      WHERE state IN ('done','error','canceled')
      ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC
      """)

    var jobIDsToDelete: [String] = []
    var maintIDsToDelete: [String] = []
    var recoveryIDsToDelete: [String] = []

    if retentionEnabled {
      let protectedRows = try query(
        """
        SELECT DISTINCT parent AS id FROM jobs
          WHERE parent IS NOT NULL AND state NOT IN ('done','error','canceled')
        UNION
        SELECT DISTINCT id FROM recovery WHERE error IS NULL
        """)
      let protectedIDs = Set(protectedRows.compactMap { $0["id"] })

      var keptJobs = 0
      for row in terminalRows {
        guard let id = row["id"] else { continue }
        let ts = Double(row["ts"] ?? "") ?? 0
        if protectedIDs.contains(id) {
          continue
        }
        let expiredByAge = cutoff.map { ts < $0 } ?? false
        let exceededByCount = maxTerminalJobs > 0 && keptJobs >= maxTerminalJobs
        if expiredByAge || exceededByCount {
          jobIDsToDelete.append(id)
        } else {
          keptJobs += 1
        }
      }

      let maintRows = try query(
        """
        SELECT id, COALESCE(done, requested, 0) AS ts FROM maintenance
        WHERE done IS NOT NULL
        ORDER BY COALESCE(done, requested, 0) DESC, rowid DESC
        """)
      var keptMaint = 0
      for row in maintRows {
        guard let id = row["id"] else { continue }
        let ts = Double(row["ts"] ?? "") ?? 0
        let expiredByAge = cutoff.map { ts < $0 } ?? false
        let exceededByCount = auxKeep > 0 && keptMaint >= auxKeep
        if expiredByAge || exceededByCount {
          maintIDsToDelete.append(id)
        } else {
          keptMaint += 1
        }
      }

      let deleteJobSet = Set(jobIDsToDelete)
      let recoveryRows = try query(
        """
        SELECT r.id AS id, COALESCE(r.requested, 0) AS ts,
          CASE WHEN j.id IS NULL THEN 1 ELSE 0 END AS orphan
        FROM recovery r LEFT JOIN jobs j ON j.id = r.id
        WHERE r.error IS NOT NULL
        ORDER BY COALESCE(r.requested, 0) DESC, r.rowid DESC
        """)
      var keptRecovery = 0
      for row in recoveryRows {
        guard let id = row["id"] else { continue }
        let ts = Double(row["ts"] ?? "") ?? 0
        let isOrphan = row["orphan"] == "1" || deleteJobSet.contains(id)
        let expiredByAge = cutoff.map { ts < $0 } ?? false
        let exceededByCount = auxKeep > 0 && keptRecovery >= auxKeep
        if isOrphan || expiredByAge || exceededByCount {
          recoveryIDsToDelete.append(id)
        } else {
          keptRecovery += 1
        }
      }
    }

    var deletedJobs = jobIDsToDelete.count
    var deletedMaint = maintIDsToDelete.count
    var deletedRecovery = recoveryIDsToDelete.count
    var remainingJobs = max(0, totalBefore - deletedJobs)
    var remainingTerminal = max(0, terminalRows.count - deletedJobs)
    var checkpointed = false
    var vacuumed = false

    if !dryRun {
      deletedJobs = try deleteIDs(
        jobIDsToDelete, table: "jobs", extraPredicate: "state IN ('done','error','canceled')")
      deletedMaint = try deleteIDs(
        maintIDsToDelete, table: "maintenance", extraPredicate: "done IS NOT NULL")
      deletedRecovery = try deleteIDs(
        recoveryIDsToDelete, table: "recovery", extraPredicate: "error IS NOT NULL")
      try query("COMMIT")
      inTxn = false

      let dataDir = url.deletingLastPathComponent()
      let fm = FileManager.default
      for id in jobIDsToDelete {
        let cancelPath = dataDir.appendingPathComponent(id + ".cancel").path
        if fm.fileExists(atPath: cancelPath) {
          try? fm.removeItem(atPath: cancelPath)
        }
      }

      if vacuum {
        if isWAL {
          _ = try? query("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        if (try? query("VACUUM")) != nil {
          vacuumed = true
        }
        if isWAL, (try? query("PRAGMA wal_checkpoint(TRUNCATE)")) != nil {
          checkpointed = true
        }
      } else if isWAL {
        if (try? query("PRAGMA wal_checkpoint(PASSIVE)")) != nil {
          checkpointed = true
        }
      }

      remainingJobs = Int((try query("SELECT COUNT(*) AS c FROM jobs").first?["c"]) ?? "0") ?? 0
      remainingTerminal =
        Int(
          (try query("SELECT COUNT(*) AS c FROM jobs WHERE state IN ('done','error','canceled')")
            .first?["c"]) ?? "0") ?? 0
    }

    let sizeAfter = Self.databaseTotalBytes(at: url)
    return QueuePruneReport(
      dryRun: dryRun,
      retentionDays: maxAgeDays,
      retentionMaxJobs: maxTerminalJobs,
      deletedJobs: deletedJobs,
      deletedMaintenance: deletedMaint,
      deletedRecovery: deletedRecovery,
      remainingJobs: remainingJobs,
      remainingTerminalJobs: remainingTerminal,
      dbSizeBeforeBytes: sizeBefore,
      dbSizeAfterBytes: sizeAfter,
      journalMode: mode,
      walMode: isWAL,
      checkpointed: checkpointed,
      vacuumed: vacuumed
    )
  }
  @discardableResult
  func query(_ sql: String, _ params: [String?] = []) throws -> [Record] {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
      throw Problem("db_prepare")
    }
    defer { sqlite3_finalize(stmt) }
    for (i, p) in params.enumerated() {
      let code =
        p.map { sqlite3_bind_text(stmt, Int32(i + 1), $0, -1, transient) }
        ?? sqlite3_bind_null(stmt, Int32(i + 1))
      try require(code == SQLITE_OK, "db_binding")
    }
    var result = [Record]()
    while true {
      let rc = sqlite3_step(stmt)
      if rc == SQLITE_DONE { return result }
      try require(rc == SQLITE_ROW, "db_step")
      var dict = Record()
      for col in 0..<sqlite3_column_count(stmt) {
        if let ptr = sqlite3_column_text(stmt, col) {
          dict[String(cString: sqlite3_column_name(stmt, col))] = String(cString: ptr)
        }
      }
      result.append(dict)
    }
  }

  func bootstrap(capacity: Int? = nil) throws {
    // A crash between AXPress and acknowledgement must never replay a send.
    try query(
      "UPDATE jobs SET state='unconfirmed', error='runner_interrupted_check_gemini',changed=? WHERE state IN ('starting','sending')",
      [stamp])
    try expireStaleQueued(capacity: capacity)
  }
  private static func decodeRequest(_ raw: String?) -> Request? {
    guard let raw, !raw.isEmpty else { return nil }
    return try? JSONDecoder().decode(Request.self, from: Data(raw.utf8))
  }
  func expireStaleQueued(
    maxAge: TimeInterval = 3600,
    capacity: Int? = nil,
    nowTS: Double = Date().timeIntervalSince1970
  ) throws {
    let queuedRows = try query(
      "SELECT id, created, changed, request FROM jobs WHERE state='queued' ORDER BY rowid")
    guard !queuedRows.isEmpty else { return }

    let activeRows = try query(
      "SELECT conversation, request FROM jobs WHERE state IN ('starting','sending','running')")
    let atCapacity = (capacity ?? 0) > 0 && activeRows.count >= (capacity ?? 0)
    let activeScopes = activeRows.compactMap { Self.decodeRequest($0["request"])?.workScope }
    var activeConversations = Set<String>()
    for row in activeRows {
      if let cid = row["conversation"], !cid.isEmpty {
        activeConversations.insert(cid)
      }
      if let reqCid = Self.decodeRequest(row["request"])?.conversation, !reqCid.isEmpty {
        activeConversations.insert(reqCid)
      }
    }

    let cutoff = nowTS - maxAge
    let refreshInterval = min(60.0, max(1.0, maxAge / 4.0))
    let nowStr = String(nowTS)

    for row in queuedRows {
      guard let id = row["id"] else { continue }
      let req = Self.decodeRequest(row["request"])
      let blockedByScope =
        req?.workScope != nil && activeScopes.contains { overlap($0, req?.workScope) }
      let blockedByConversation =
        req?.conversation.map { !$0.isEmpty && activeConversations.contains($0) } ?? false
      let blockedByActive = atCapacity || blockedByScope || blockedByConversation

      let created = Double(row["created"] ?? "") ?? 0
      let changed = Double(row["changed"] ?? "") ?? created
      let waitSince = max(created, changed)

      if blockedByActive {
        // Keep the unblocked-wait baseline fresh while legitimately serialized behind active work
        // so the job does not expire the instant its predecessor finishes after > maxAge.
        if nowTS - waitSince >= refreshInterval {
          try query(
            "UPDATE jobs SET changed=? WHERE id=? AND state='queued'",
            [nowStr, id])
        }
        continue
      }

      if waitSince < cutoff {
        try query(
          "UPDATE jobs SET state='error', error='queue_expired',changed=?,parent=NULL WHERE id=? AND state='queued'",
          [nowStr, id])
      }
    }
  }
  func claim(_ id: String) throws -> Bool {
    try query(
      "UPDATE jobs SET state='starting', changed=? WHERE id=? AND state='queued'", [stamp, id])
    return changes == 1
  }
  @discardableResult
  func requeue(_ id: String, restoreChanged: String? = nil) throws -> Bool {
    if let restoreChanged, !restoreChanged.isEmpty {
      try query(
        "UPDATE jobs SET state='queued', changed=? WHERE id=? AND state='starting'",
        [restoreChanged, id])
    } else {
      try query(
        "UPDATE jobs SET state='queued' WHERE id=? AND state='starting'", [id])
    }
    return changes == 1
  }
  func finish(_ id: String, _ state: String, error: String? = nil, answer: String? = nil) throws {
    try query(
      """
      UPDATE jobs SET state=?,changed=?,answer=?,error=?,parent=CASE
      WHEN state='starting' AND ? IN ('error','canceled') THEN NULL ELSE parent END WHERE id=?
      """, [state, stamp, answer, error, state, id])
    try? FileManager.default.removeItem(at: WorkerPaths.cancel(id))
  }
}
private var stamp: String { String(Date().timeIntervalSince1970) }

struct WorkerStatus {
  var state = "starting"
  var running = 0, waiting = 0, limit = Preferences.defaultMaxRunning
  var description: String {
    switch state {
    case "ready": return "已就绪"
    case "busy": return "运行中"
    case "paused": return "已暂停派单"
    case "off": return "未启动"
    case "open_gemini": return "等待 Gemini 启动"
    case "accessibility_required": return "需要辅助功能权限"
    case "draft_present", "existing_attachment", "busy_or_draft": return "等待输入框空闲"
    case "user_interacting": return "等待用户操作结束"
    case "open_sidebar", "open_full_window": return "请展开 Gemini 边栏"
    case "dialog_or_minimized", "menu_or_dialog_open": return "请检查 Gemini 窗口"
    case "need_one_gemini_window": return "请保留一个 Gemini 主窗口"
    case "config_error": return "请检查 Worker 设置"
    case "starting": return "正在启动"
    default: return "需要检查 · " + state
    }
  }
}

func pollIntervalSeconds(activeCount: Int) -> Double {
  switch activeCount {
  case ...1: return 4.0
  case 2...3: return 6.0
  case 4...6: return 9.0
  default: return 12.0
  }
}

func overlap(_ a: String?, _ b: String?) -> Bool {
  guard let a, let b else { return false }
  let left = a.lowercased() + "/"
  let right = b.lowercased() + "/"
  return left.hasPrefix(right) || right.hasPrefix(left)
}

let recoverableLaunchBlockers: Set<String> = [
  "draft_present",
  "busy_or_draft",
  "existing_attachment",
  "user_interacting",
  "menu_or_dialog_open",
  "dialog_or_minimized",
  "open_sidebar",
  "open_full_window",
  "need_one_gemini_window",
  "open_gemini",
  "accessibility_required",
  "composer_not_ready",
  "ambiguous_selection",
]

func isRecoverableLaunchBlocker(_ code: String) -> Bool {
  recoverableLaunchBlockers.contains(code)
}

enum LaunchFailureAction: Equatable {
  case unconfirmed
  case canceled
  case requeue
  case fail
}

func launchFailureAction(code: String, pressed: Bool, isCanceled: Bool) -> LaunchFailureAction {
  if pressed { return .unconfirmed }
  if code == "canceled_before_send" || isCanceled { return .canceled }
  if isRecoverableLaunchBlocker(code) { return .requeue }
  return .fail
}

func validateTaskPaths(_ r: Request) throws {
  for path in [r.folder, r.project].compactMap({ $0 }) {
    let url = URL(fileURLWithPath: path)
    try require(
      path != "/" && url.resolvingSymlinksInPath().path == path
        && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
      "folder_or_project_moved_or_missing")
  }
  if let project = r.project {
    guard let folder = r.folder else { throw Problem("project_requires_folder") }
    try require(project == folder || project.hasPrefix(folder + "/"), "project_outside_folder")
  }
}

final class DesktopQueue {
  static let shared = DispatchQueue(
    label: "GeminiWorker.queue", qos: .userInitiated, autoreleaseFrequency: .workItem)
  static var ownership: Int32 = -1
  static func takeOwnership() -> Bool {
    do {
      try FileManager.default.createDirectory(
        at: WorkerPaths.data, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    } catch { return false }
    let fd = Darwin.open(
      WorkerPaths.data.appendingPathComponent("runner.lock").path, O_CREAT | O_RDWR | O_CLOEXEC,
      0o600)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
    ownership = fd
    return true
  }
  private var db: Jobs?
  private var timer: DispatchSourceTimer?
  private var nextPoll = [String: Double]()
  private var lastActivity = [String: Double]()
  private var lastActivityWall = [String: Double]()
  private var lastFingerprint = [String: UInt64]()
  private var lastProbe = -100.0
  private var lastUsageRefresh = -1e9
  private var lastUsageAttempt = -1e9
  private var lastGeminiAutoRestart = -1e9
  private var lastAutoPrune = -1e9
  private var lastAutoPrunePolicy: (Int, Int)?
  private var latestUsage: UsageSnapshot?
  private var snapshot = WorkerStatus()
  private var lastStatus = [String: Any]()
  var onStatus: ((WorkerStatus) -> Void)?
  var onUsage: ((UsageSnapshot) -> Void)?

  static let activeUsageInterval: Double = 60
  static let idleUsageInterval: Double = 1800
  static let geminiAutoRestartCooldown: Double = 1800
  static let autoPruneInterval: Double = 6 * 3600

  func start() {
    if let data = try? Data(contentsOf: WorkerPaths.usage),
      let cached = try? JSONDecoder().decode(UsageSnapshot.self, from: data)
    {
      latestUsage = cached
      let age = max(0, Date().timeIntervalSince1970 - cached.fetched_at)
      lastUsageRefresh = now - age
      DispatchQueue.main.async { [weak self] in self?.onUsage?(cached) }
    }
    let t = DispatchSource.makeTimerSource(queue: Self.shared)
    timer = t
    t.schedule(deadline: .now(), repeating: 0.65, leeway: .milliseconds(150))
    t.setEventHandler { [weak self] in self?.tick() }
    t.resume()
  }

  private func tick() {
    let fm = FileManager.default
    let probe = fm.fileExists(atPath: WorkerPaths.probe.path)
    if probe { try? fm.removeItem(at: WorkerPaths.probe) }
    let paused = fm.fileExists(atPath: WorkerPaths.paused.path)
    var snap = snapshot
    var info = lastStatus
    do {
      let loadedPrefs = try? Preferences.load()
      let limit = loadedPrefs?.maxRunning
      let restartThresholdMB = loadedPrefs?.autoRestartGeminiMB ?? Preferences.defaultAutoRestartGeminiMB
      let retentionDays = loadedPrefs?.retentionDays ?? Preferences.defaultRetentionDays
      let retentionMaxJobs = loadedPrefs?.retentionMaxJobs ?? Preferences.defaultRetentionMaxJobs
      if db == nil {
        let jobs = try Jobs(WorkerPaths.data.appendingPathComponent("queue.sqlite"))
        try jobs.bootstrap(capacity: limit)
        db = jobs
      }
      guard let jobs = db else { return }
      try jobs.expireStaleQueued(capacity: limit)
      let active = try jobs.query(
        "SELECT id,changed,conversation,request FROM jobs WHERE state='running' ORDER BY changed")
      let waiting = try jobs.query(
        "SELECT id,created,changed,request FROM jobs WHERE state='queued' ORDER BY rowid")
      let retry = try jobs.query(
        "SELECT j.id,j.state,j.request,j.conversation,r.allow_switch FROM recovery r JOIN jobs j ON j.id=r.id WHERE r.error IS NULL AND j.state IN ('unconfirmed','done') LIMIT 1"
      ).first
      let maint = try jobs.query(
        "SELECT id,op FROM maintenance WHERE done IS NULL ORDER BY requested LIMIT 1"
      ).first
      snap.running = active.count
      snap.waiting = waiting.count
      snap.limit = limit ?? 1
      if active.isEmpty && waiting.isEmpty && retry == nil && maint == nil {
        let policy = (retentionDays, retentionMaxJobs)
        let policyChanged = lastAutoPrunePolicy.map { $0 != policy } ?? false
        if (retentionDays > 0 || retentionMaxJobs > 0)
          && (policyChanged || now - lastAutoPrune >= Self.autoPruneInterval)
        {
          lastAutoPrune = now
          lastAutoPrunePolicy = policy
          if let report = try? jobs.prune(
            maxAgeDays: retentionDays,
            maxTerminalJobs: retentionMaxJobs,
            dryRun: false,
            vacuum: false
          ), report.deletedJobs > 0 || report.deletedMaintenance > 0 || report.deletedRecovery > 0 {
            log(
              "已自动清理历史记录：jobs -\(report.deletedJobs)，maintenance -\(report.deletedMaintenance)，recovery -\(report.deletedRecovery)，剩余 \(report.remainingJobs) 条。"
            )
          }
        } else if retentionDays == 0 && retentionMaxJobs == 0 {
          lastAutoPrunePolicy = policy
        }
      }
      let isBusyForUsage = !active.isEmpty || !waiting.isEmpty
      let usageInterval = isBusyForUsage ? Self.activeUsageInterval : Self.idleUsageInterval
      let usageDue =
        !paused && retry == nil && maint == nil
        && (now - lastUsageRefresh >= usageInterval)
        && (now - lastUsageAttempt >= 60)
      if !probe && active.isEmpty && waiting.isEmpty && retry == nil && maint == nil && !usageDue
        && now - lastProbe < 5
        && snap.running == snapshot.running && snap.waiting == snapshot.waiting
        && snap.limit == snapshot.limit && paused == (snapshot.state == "paused")
      {
        return
      }
      lastProbe = now
      info = [:]
      let app = try checkAX()
      if let maint {
        try handleMaintenance(
          jobs, app, maint, active: active, waiting: waiting, paused: paused, limit: limit)
      }
      let screen = try Screen(app)
      info["model"] = modelName(screen.selector?.label ?? "") ?? "unknown"
      info["mode"] = screen.mode ?? "conversation"
      snap.state = paused ? "paused" : (active.isEmpty ? "ready" : "busy")
      if let retry {
        try recover(jobs, app, retry, active: active)
      } else {
        do {
          if active.isEmpty { try screen.idle() }
          if limit == nil { snap.state = "config_error" }
          if !probe && maint == nil {
            if active.isEmpty && waiting.isEmpty && !paused,
              let rssMB = geminiResidentMemoryMB(),
              shouldAutoRestartGemini(
                rssMB: rssMB,
                thresholdMB: restartThresholdMB,
                activeCount: active.count,
                queuedCount: waiting.count,
                hasPendingRecoveryOrMaintenance: false,
                isFrontmost: (ax(app, "AXFrontmost") as? Bool) == true,
                hasDraft: false,
                cooldownElapsed: now - lastGeminiAutoRestart >= Self.geminiAutoRestartCooldown
              )
            {
              lastGeminiAutoRestart = now
              log("Gemini.app 内存已达 \(rssMB) MB（阈值 \(restartThresholdMB) MB），队列空闲且在后台，正在温和重启释放内存…")
              if restartGeminiAppGracefully() {
                snap.state = "starting"
              }
            } else {
              try schedule(jobs, app, screen, active, waiting, paused ? 0 : (limit ?? 0))
              if usageDue {
                attemptAutoUsageRefresh(
                  app,
                  mode: isBusyForUsage ? "active" : "idle",
                  intervalSeconds: Int(usageInterval)
                )
              }
            }
          }
        } catch let e as Problem
          where e.message == "draft_present" || e.message == "busy_or_draft"
        {
          if tryAutoClearReturnedWorkerDraft(app, recentWorkerPrompts: recentWorkerPrompts(jobs)) {
            let fresh = try Screen(app)
            if active.isEmpty { try fresh.idle() }
            if limit == nil { snap.state = "config_error" }
            if !probe && maint == nil {
              try schedule(jobs, app, fresh, active, waiting, paused ? 0 : (limit ?? 0))
              if usageDue {
                attemptAutoUsageRefresh(
                  app,
                  mode: isBusyForUsage ? "active" : "idle",
                  intervalSeconds: Int(usageInterval)
                )
              }
            }
          } else {
            throw e
          }
        }
      }
    } catch let e as Problem { snap.state = e.message } catch { snap.state = "worker_error" }
    if paused { snap.state = "paused" }
    let latestActive = (try? db?.query("SELECT id,changed FROM jobs WHERE state='running'")) ?? []
    writeReadySnapshot(snap: snap, baseInfo: info, active: latestActive)
  }

  private func writeReadySnapshot(
    snap: WorkerStatus,
    baseInfo: [String: Any],
    active: [Record]
  ) {
    var info = baseInfo
    snapshot = snap
    lastStatus = info
    info["state"] = snap.state
    info["running"] = snap.running
    info["queued"] = snap.waiting
    info["max_running"] = snap.limit
    info["pid"] = ProcessInfo.processInfo.processIdentifier
    info["version"] = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    var activeTelemetry = [String: [String: Any]]()
    for job in active {
      guard let id = job["id"] else { continue }
      let activityUptime = lastActivity[id] ?? now
      let idleSec = max(0, Int(now - activityUptime))
      let wallTs = lastActivityWall[id] ?? (Double(job["changed"] ?? "") ?? Date().timeIntervalSince1970)
      activeTelemetry[id] = [
        "idle_s": idleSec,
        "last_activity_at": wallTs,
      ]
    }
    if !activeTelemetry.isEmpty {
      info["active_jobs"] = activeTelemetry
    }
    if let rssMB = geminiResidentMemoryMB() {
      info["gemini_rss_mb"] = rssMB
    }
    if let usage = latestUsage {
      info["usage_summary"] = usage.summary
      info["usage_fetched_at"] = usage.fetched_at
    }
    if let data = try? JSONSerialization.data(withJSONObject: info) {
      try? data.write(to: WorkerPaths.ready, options: .atomic)
    }
    let status = snap
    DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
  }

  private func request(_ job: Record) throws -> Request {
    var r = try JSONDecoder().decode(Request.self, from: Data((job["request"] ?? "").utf8))
    r.cancelFile = WorkerPaths.cancel(try need(job["id"], "invalid_job")).path
    return r
  }

  private func recentWorkerPrompts(_ jobs: Jobs) -> [String] {
    guard let rows = try? jobs.query("SELECT request FROM jobs ORDER BY rowid DESC LIMIT 50") else {
      return []
    }
    var prompts: [String] = []
    var seen: Set<String> = []
    for row in rows {
      guard let raw = row["request"],
        let req = try? JSONDecoder().decode(Request.self, from: Data(raw.utf8)),
        let prompt = req.prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
        !prompt.isEmpty,
        seen.insert(prompt).inserted
      else { continue }
      prompts.append(prompt)
    }
    return prompts
  }

  private func schedule(
    _ jobs: Jobs, _ app: AX, _ screen: Screen, _ active: [Record], _ waiting: [Record],
    _ capacity: Int
  ) throws {
    let activeIDs = Set(active.compactMap { $0["id"] })
    nextPoll = nextPoll.filter { activeIDs.contains($0.key) }
    lastActivity = lastActivity.filter { activeIDs.contains($0.key) }
    lastActivityWall = lastActivityWall.filter { activeIDs.contains($0.key) }
    lastFingerprint = lastFingerprint.filter { activeIDs.contains($0.key) }
    let running = try active.map { try request($0) }
    let managedRunning = Set(active.compactMap { $0["conversation"] })
    let hasStop = screen.button("stop_button") != nil
    let leavingManagedRunning = hasStop && managedRunning.contains(screen.current)
    let canLeaveCurrent = canLeaveActiveScreen(
      current: screen.current,
      hasStopButton: hasStop,
      managedRunningConversations: managedRunning
    )
    if active.count < capacity && !waiting.isEmpty && canLeaveCurrent {
      for job in waiting {
        let r = try request(job)
        if running.contains(where: { overlap($0.workScope, r.workScope) }) { continue }
        if let cid = r.conversation, active.contains(where: { $0["conversation"] == cid }) {
          continue
        }
        try screen.idle(leavingRunning: leavingManagedRunning)
        try require(canDrive(app), "user_interacting")
        try launch(jobs, app, screen, job, r, leavingRunning: leavingManagedRunning)
        return
      }
    }
    let due = active.filter { (nextPoll[$0["id"] ?? ""] ?? 0) <= now }.min {
      (nextPoll[$0["id"] ?? ""] ?? 0) < (nextPoll[$1["id"] ?? ""] ?? 0)
    }
    guard let job = due, let id = job["id"], let cid = job["conversation"] else { return }
    let r = try request(job)
    nextPoll[id] = now + pollIntervalSeconds(activeCount: active.count)
    let stallTimeout = Double(r.timeout ?? 600)
    let activityStart = lastActivity[id] ?? now
    if lastActivity[id] == nil {
      lastActivity[id] = activityStart
      lastActivityWall[id] = Date().timeIntervalSince1970
    }
    let idleSeconds = now - activityStart
    let stallCandidate = shouldStopForStall(
      idleSeconds: idleSeconds, timeoutSeconds: stallTimeout, progressed: false)
    do {
      switch try inspectTurn(
        app,
        r,
        cid,
        managedRunningConversations: managedRunning,
        previousFingerprint: lastFingerprint[id],
        stopIfStalled: stallCandidate
      ) {
      case .complete(let text):
        lastActivity.removeValue(forKey: id)
        lastActivityWall.removeValue(forKey: id)
        lastFingerprint.removeValue(forKey: id)
        try jobs.finish(id, "done", answer: text)
      case .canceled:
        lastActivity.removeValue(forKey: id)
        lastActivityWall.removeValue(forKey: id)
        lastFingerprint.removeValue(forKey: id)
        try jobs.finish(id, "canceled")
      case .stalledStopped:
        lastActivity.removeValue(forKey: id)
        lastActivityWall.removeValue(forKey: id)
        lastFingerprint.removeValue(forKey: id)
        try jobs.finish(id, "error", error: "stalled_timeout")
      case .waiting(let fp, _):
        if let fp, lastFingerprint[id] != fp {
          lastFingerprint[id] = fp
          lastActivity[id] = now
          lastActivityWall[id] = Date().timeIntervalSince1970
        }
      }
    } catch let e as Problem {
      if e.message == "gemini_server_error" {
        lastActivity.removeValue(forKey: id)
        lastActivityWall.removeValue(forKey: id)
        lastFingerprint.removeValue(forKey: id)
        try jobs.finish(id, "error", error: e.message)
      } else if [
        "conversation_modified",
        "gemini_failed_turn",
        "stop_unconfirmed",
        "stalled_timeout_stop_unconfirmed",
        "stalled_timeout_check_gemini",
        "response_not_text",
      ].contains(e.message)
      {
        lastActivity.removeValue(forKey: id)
        lastActivityWall.removeValue(forKey: id)
        lastFingerprint.removeValue(forKey: id)
        try jobs.finish(id, "unconfirmed", error: e.message)
      } else {
        throw e
      }
    }
  }

  private func launch(
    _ jobs: Jobs, _ app: AX, _ screen: Screen, _ job: Record, _ r: Request,
    leavingRunning: Bool = false
  ) throws
  {
    let previousChanged = job["changed"] ?? job["created"]
    guard let id = job["id"], try jobs.claim(id) else { return }
    var pressed = false
    do {
      try validateTaskPaths(r)
      if r.conversation == nil, r.folder != nil, try Preferences.load().fixedHome {
        try require(
          r.folder == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path,
          "reload_mcp_client_for_fixed_home")
      }
      var knownPrompts = recentWorkerPrompts(jobs)
      if let prev = r.previous?.trimmingCharacters(in: .whitespacesAndNewlines),
        !prev.isEmpty, !knownPrompts.contains(prev)
      {
        knownPrompts.append(prev)
      }
      let cid = try dispatchTurn(
        r, app, screen, leavingRunning: leavingRunning, recentWorkerPrompts: knownPrompts
      ) {
        try require(!canceled(r), "canceled_before_send")
        try jobs.query(
          "UPDATE jobs SET state='sending',changed=? WHERE id=? AND state='starting'", [stamp, id])
        try require(jobs.changes == 1, "job_changed")
        pressed = true
      }
      try jobs.query(
        "UPDATE jobs SET state='running',changed=?,conversation=? WHERE id=?", [stamp, cid, id])
      nextPoll[id] = now + 3
      lastActivity[id] = now
      lastActivityWall[id] = Date().timeIntervalSince1970
      lastFingerprint.removeValue(forKey: id)
      let restored = restore(app, cid, screen.current)
      try jobs.query("UPDATE jobs SET restored=? WHERE id=?", [restored ? "1" : "0", id])
    } catch {
      let code = (error as? Problem)?.message ?? "worker_error"
      switch launchFailureAction(code: code, pressed: pressed, isCanceled: canceled(r)) {
      case .unconfirmed:
        try jobs.finish(id, "unconfirmed", error: code)
      case .canceled:
        try jobs.finish(id, "canceled", error: code)
      case .requeue:
        try jobs.requeue(id, restoreChanged: previousChanged)
        throw error
      case .fail:
        try jobs.finish(id, "error", error: code)
      }
    }
  }

  private func persistUsage(_ usage: UsageSnapshot) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(usage)
    data.append(0x0A)
    try data.write(to: WorkerPaths.usage, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: WorkerPaths.usage.path)
    latestUsage = usage
    lastUsageRefresh = now
    lastUsageAttempt = now
    DispatchQueue.main.async { [weak self] in self?.onUsage?(usage) }
  }

  private func attemptAutoUsageRefresh(_ app: AX, mode: String, intervalSeconds: Int) {
    lastUsageAttempt = now
    do {
      let usage = try readUsageLimits(app, mode: mode, intervalSeconds: intervalSeconds)
      try persistUsage(usage)
    } catch {
      // Preserve last successful usage.json; retry after next backoff/interval.
    }
  }

  private func handleMaintenance(
    _ jobs: Jobs, _ app: AX, _ item: Record, active: [Record], waiting: [Record],
    paused: Bool, limit: Int?
  ) throws {
    guard let id = item["id"], let op = item["op"] else { return }
    do {
      if op == "clear_composer" {
        let report = try clearComposer(app)
        // Refresh ready.json BEFORE marking maintenance done so callers immediately see post-clear state.
        var postSnap = WorkerStatus(
          state: paused ? "paused" : (active.isEmpty ? "ready" : "busy"),
          running: active.count,
          waiting: waiting.count,
          limit: limit ?? 1
        )
        var postInfo: [String: Any] = [:]
        do {
          let postScreen = try Screen(app)
          postInfo["model"] = modelName(postScreen.selector?.label ?? "") ?? "unknown"
          postInfo["mode"] = postScreen.mode ?? "conversation"
          if active.isEmpty { try postScreen.idle() }
          if limit == nil { postSnap.state = "config_error" }
        } catch let e as Problem {
          postSnap.state = e.message
        } catch {
          postSnap.state = "worker_error"
        }
        if paused { postSnap.state = "paused" }
        writeReadySnapshot(snap: postSnap, baseInfo: postInfo, active: active)
        let payload = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        try jobs.query(
          "UPDATE maintenance SET done=?,result=?,error=NULL WHERE id=?",
          [stamp, payload, id])
      } else if op == "refresh_usage" {
        let isBusy = !active.isEmpty || !waiting.isEmpty
        let interval = Int(isBusy ? Self.activeUsageInterval : Self.idleUsageInterval)
        lastUsageAttempt = now
        let usage = try readUsageLimits(app, mode: "manual", intervalSeconds: interval)
        try persistUsage(usage)
        let payload = String(decoding: try JSONEncoder().encode(usage), as: UTF8.self)
        try jobs.query(
          "UPDATE maintenance SET done=?,result=?,error=NULL WHERE id=?",
          [stamp, payload, id])
      } else {
        throw Problem("unsupported_maintenance_op")
      }
    } catch {
      try jobs.query(
        "UPDATE maintenance SET done=?,error=? WHERE id=?",
        [stamp, (error as? Problem)?.message ?? "\(op)_failed", id])
    }
  }

  private func recover(_ jobs: Jobs, _ app: AX, _ job: Record, active: [Record]) throws {
    guard let id = job["id"], let cid = job["conversation"] else { return }
    do {
      let allowFollowing = job["state"] == "done"
      let allowSwitch = (job["allow_switch"] ?? "1") != "0"
      let managedRunning = Set(active.compactMap { $0["conversation"] })
      guard case .complete(let text) = try inspectTurn(
        app,
        request(job),
        cid,
        currentOnly: !allowSwitch,
        allowFollowingTurns: allowFollowing,
        managedRunningConversations: managedRunning
      ) else { throw Problem("no_complete_answer") }
      try jobs.finish(id, "done", answer: text)
      try jobs.query("DELETE FROM recovery WHERE id=?", [id])
    } catch {
      try jobs.query(
        "UPDATE recovery SET error=? WHERE id=?",
        [(error as? Problem)?.message ?? "recovery_failed", id])
    }
  }
}

func checkQueue() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
    "worker-check-" + UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: dir) }
  let db = try Jobs(dir.appendingPathComponent("queue"))
  precondition(db.currentJournalMode() == "wal")
  for state in ["queued", "sending", "running"] {
    try db.query(
      "INSERT INTO jobs(id,state,changed,created) VALUES(?,?,?,?)", [state, state, stamp, stamp])
  }
  try db.bootstrap()
  let rows = try db.query("SELECT id,state FROM jobs ORDER BY rowid")
  precondition(rows.map { $0["state"]! } == ["queued", "unconfirmed", "running"])
  let one = try db.claim("queued")
  let two = try db.claim("queued")
  precondition(one && !two && overlap("/dir", "/dir/nested") && !overlap("/dir", "/dir-other"))
  let staleTime = String(Date().timeIntervalSince1970 - 3700)
  try db.query(
    "INSERT INTO jobs(id,state,changed,created) VALUES(?,?,?,?)",
    ["stale-queued", "queued", staleTime, staleTime])
  try db.query(
    "INSERT INTO jobs(id,state,changed,created) VALUES(?,?,?,?)",
    ["fresh-queued", "queued", stamp, stamp])
  try db.expireStaleQueued()
  let expiredRow = try db.query("SELECT state,error FROM jobs WHERE id='stale-queued'").first
  let freshRow = try db.query("SELECT state FROM jobs WHERE id='fresh-queued'").first
  precondition(expiredRow?["state"] == "error" && expiredRow?["error"] == "queue_expired")
  precondition(freshRow?["state"] == "queued")

  // Queued jobs legitimately waiting behind active overlapping / same-conversation / full-capacity
  // jobs must NOT expire with queue_expired, and must keep a fresh wait baseline once unblocked.
  let expiryDB = try Jobs(dir.appendingPathComponent("expiry.sqlite"))
  let t0: Double = 1_800_000_000
  let t0Str = String(t0)
  let reqRoot = #"{"op":"submit","mode":"task","folder":"/home/example","project":"/home/example/repo"}"#
  let reqChild = #"{"op":"submit","mode":"task","folder":"/home/example","project":"/home/example/repo/sub"}"#
  let reqOther = #"{"op":"submit","mode":"task","folder":"/home/example","project":"/home/example/other"}"#
  let reqConvRun = #"{"op":"submit","mode":"chat","prompt":"first"}"#
  let reqConvFollow = #"{"op":"submit","mode":"chat","conversation":"conv-a","prompt":"second"}"#
  try expiryDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["active-root", t0Str, t0Str, "running", reqRoot])
  try expiryDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["queued-same", t0Str, t0Str, "queued", reqRoot])
  try expiryDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["queued-child", t0Str, t0Str, "queued", reqChild])
  try expiryDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["queued-unrelated", t0Str, t0Str, "queued", reqOther])
  try expiryDB.query(
    "INSERT INTO jobs(id,created,changed,state,request,conversation) VALUES(?,?,?,?,?,?)",
    ["active-chat", t0Str, t0Str, "running", reqConvRun, "conv-a"])
  try expiryDB.query(
    "INSERT INTO jobs(id,created,changed,state,request,parent) VALUES(?,?,?,?,?,?)",
    ["queued-followup", t0Str, t0Str, "queued", reqConvFollow, "parent-chat"])

  // After 4000s (> 3600s maxAge): overlapping & same-conversation jobs stay queued with refreshed
  // changed timestamps, while unblocked unrelated job expires cleanly.
  let t1 = t0 + 4000
  try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 5, nowTS: t1)
  let sameAfterT1 = try expiryDB.query("SELECT state,changed FROM jobs WHERE id='queued-same'").first
  let childAfterT1 = try expiryDB.query("SELECT state,changed FROM jobs WHERE id='queued-child'").first
  let otherAfterT1 = try expiryDB.query("SELECT state,error FROM jobs WHERE id='queued-unrelated'").first
  let followAfterT1 = try expiryDB.query("SELECT state,parent,changed FROM jobs WHERE id='queued-followup'").first
  precondition(sameAfterT1?["state"] == "queued" && Double(sameAfterT1?["changed"] ?? "") == t1)
  precondition(childAfterT1?["state"] == "queued" && Double(childAfterT1?["changed"] ?? "") == t1)
  precondition(otherAfterT1?["state"] == "error" && otherAfterT1?["error"] == "queue_expired")
  precondition(
    followAfterT1?["state"] == "queued" && followAfterT1?["parent"] == "parent-chat"
      && Double(followAfterT1?["changed"] ?? "") == t1)

  // The instant active-root finishes after > 1h, queued-same/queued-child must NOT immediately
  // expire on the very next tick.
  try expiryDB.finish("active-root", "done", answer: "done")
  try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 5, nowTS: t1 + 5)
  let sameAfterFinish = try expiryDB.query("SELECT state FROM jobs WHERE id='queued-same'").first
  let childAfterFinish = try expiryDB.query("SELECT state FROM jobs WHERE id='queued-child'").first
  precondition(sameAfterFinish?["state"] == "queued")
  precondition(childAfterFinish?["state"] == "queued")

  // If left genuinely unblocked for > maxAge after predecessor completes, they then expire.
  try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 5, nowTS: t1 + 3605)
  let sameExpired = try expiryDB.query("SELECT state,error FROM jobs WHERE id='queued-same'").first
  let childExpired = try expiryDB.query("SELECT state,error FROM jobs WHERE id='queued-child'").first
  precondition(sameExpired?["state"] == "error" && sameExpired?["error"] == "queue_expired")
  precondition(childExpired?["state"] == "error" && childExpired?["error"] == "queue_expired")

  // Capacity limit protects all queued jobs while active count >= capacity.
  let t2 = t1 + 4000
  try expiryDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["queued-cap", String(t2), String(t2), "queued", reqOther])
  // active-chat is still running (1 active job); with capacity=1, queued-cap must stay queued.
  try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 1, nowTS: t2 + 4000)
  let capStillQueued = try expiryDB.query("SELECT state FROM jobs WHERE id='queued-cap'").first
  precondition(capStillQueued?["state"] == "queued")
  // Once capacity opens up and it stalls unblocked for > maxAge, it expires.
  try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 2, nowTS: t2 + 4000 + 3605)
  let capExpired = try expiryDB.query("SELECT state,error FROM jobs WHERE id='queued-cap'").first
  precondition(capExpired?["state"] == "error" && capExpired?["error"] == "queue_expired")

  // Launch failure disposition & Jobs.requeue safety checks.
  precondition(launchFailureAction(code: "draft_present", pressed: true, isCanceled: false) == .unconfirmed)
  precondition(launchFailureAction(code: "canceled_before_send", pressed: true, isCanceled: true) == .unconfirmed)
  precondition(launchFailureAction(code: "canceled_before_send", pressed: false, isCanceled: false) == .canceled)
  precondition(launchFailureAction(code: "draft_present", pressed: false, isCanceled: true) == .canceled)
  for recoverable in [
    "draft_present", "busy_or_draft", "existing_attachment", "user_interacting",
    "menu_or_dialog_open", "dialog_or_minimized", "open_sidebar", "composer_not_ready",
  ] {
    precondition(launchFailureAction(code: recoverable, pressed: false, isCanceled: false) == .requeue)
  }
  for fatal in [
    "folder_or_project_moved_or_missing", "conversation_not_in_sidebar",
    "conversation_modified", "model_unavailable", "worker_error",
  ] {
    precondition(launchFailureAction(code: fatal, pressed: false, isCanceled: false) == .fail)
  }

  let rqDB = try Jobs(dir.appendingPathComponent("requeue.sqlite"))
  try rqDB.query(
    "INSERT INTO jobs(id,created,changed,state,request,parent) VALUES(?,?,?,?,?,?)",
    ["rq-job", t0Str, t0Str, "queued", reqConvFollow, "parent-rq"])
  let rqClaimed = try rqDB.claim("rq-job")
  let rqRequeued = try rqDB.requeue("rq-job", restoreChanged: t0Str)
  precondition(rqClaimed && rqRequeued)
  let rqRow = try rqDB.query("SELECT state,changed,parent FROM jobs WHERE id='rq-job'").first
  precondition(rqRow?["state"] == "queued" && rqRow?["changed"] == t0Str && rqRow?["parent"] == "parent-rq")
  // requeue must never revert a sending/running job.
  try rqDB.query("UPDATE jobs SET state='sending' WHERE id='rq-job'")
  let rqSendingAttempt = try rqDB.requeue("rq-job", restoreChanged: t0Str)
  let rqSendingRow = try rqDB.query("SELECT state FROM jobs WHERE id='rq-job'").first
  precondition(!rqSendingAttempt && rqSendingRow?["state"] == "sending")
  // Restored changed timestamp ensures a permanently blocked requeued job still expires after maxAge.
  try rqDB.query("UPDATE jobs SET state='queued', changed=? WHERE id='rq-job'", [t0Str])
  try rqDB.expireStaleQueued(maxAge: 3600, capacity: 5, nowTS: t0 + 3700)
  let rqExpired = try rqDB.query("SELECT state,error,parent FROM jobs WHERE id='rq-job'").first
  precondition(rqExpired?["state"] == "error" && rqExpired?["error"] == "queue_expired" && rqExpired?["parent"] == nil)
  try db.query(
    "INSERT INTO maintenance(id,op,requested) VALUES(?,?,?)",
    ["maint-1", "clear_composer", stamp])
  let pendingMaint = try db.query("SELECT id,op FROM maintenance WHERE done IS NULL")
  precondition(pendingMaint.count == 1 && pendingMaint[0]["op"] == "clear_composer")
  let parsedUsage = try parseUsageSnapshot(
    texts: [
      "更新时间：刚刚",
      "当前用量",
      "已使用 4%",
      "重置时间：11:23",
      "每周限额",
      "已使用 9%",
      "重置时间：12月 1708:23",
      "剩余点数：0",
    ],
    mode: "active",
    intervalSeconds: 60
  )
  precondition(parsedUsage.items.count == 2)
  precondition(parsedUsage.items[0].window == "5h" && parsedUsage.items[0].percent_used == 4 && parsedUsage.items[0].percent_remaining == 96)
  precondition(parsedUsage.items[1].window == "weekly" && parsedUsage.items[1].percent_used == 9 && parsedUsage.items[1].percent_remaining == 91)
  precondition(parsedUsage.credits_remaining == 0 && parsedUsage.summary == "当前(5h) 4% · 每周 9%")
  let samePercentTexts = deduplicateAdjacentUsageTexts([
    "更新时间：刚刚",
    "更新时间：刚刚",
    "当前用量",
    "已使用 10%",
    "重置时间：16:23",
    "每周限额",
    "已使用 10%",
    "重置时间：12月 1708:23",
    "剩余点数：0",
  ])
  let parsedSamePercent = try parseUsageSnapshot(
    texts: samePercentTexts, mode: "active", intervalSeconds: 60)
  precondition(parsedSamePercent.items.count == 2)
  precondition(parsedSamePercent.items[0].window == "5h" && parsedSamePercent.items[0].percent_used == 10)
  precondition(parsedSamePercent.items[1].window == "weekly" && parsedSamePercent.items[1].percent_used == 10)
  precondition(parsedSamePercent.summary == "当前(5h) 10% · 每周 10%")
  let streamingTableOnly = [
    AnswerNode(role: "AXStaticText", id: "", label: "", text: "Chapter 1"),
    AnswerNode(role: "AXButton", id: "copy-button", label: "复制表格", text: ""),
    AnswerNode(role: "AXStaticText", id: "", label: "", text: "Chapter 2 still streaming"),
  ]
  precondition(extractAnswerText(from: streamingTableOnly) == nil)
  let completedWithTables = streamingTableOnly + [
    AnswerNode(role: "AXButton", id: "copy-button", label: "Copy table", text: ""),
    AnswerNode(role: "AXStaticText", id: "", label: "", text: "Chapter 3–6 final"),
    AnswerNode(role: "AXButton", id: "thumb-up-unselected", label: "Good response", text: ""),
    AnswerNode(role: "AXButton", id: "copy-button", label: "Copy response", text: ""),
    AnswerNode(role: "AXStaticText", id: "", label: "", text: "Trailing footer ignored"),
  ]
  let extracted = extractAnswerText(from: completedWithTables)
  precondition(extracted == "Chapter 1\nChapter 2 still streaming\nChapter 3–6 final")
  precondition(
    isPromptBoundaryRow([
      AnswerNode(role: "AXHeading", id: "userMessage.expandButton-userMessage.expandButton", label: "Next prompt", text: "")
    ])
  )
  precondition(!isPromptBoundaryRow(completedWithTables))
  let testPB = NSPasteboard(name: NSPasteboard.Name("GeminiWorkerCheck.\(UUID().uuidString)"))
  testPB.clearContents()
  testPB.setString("user-original-clip", forType: .string)
  let snap = PasteboardSnapshot.capture(testPB)
  testPB.clearContents()
  testPB.setString("copied-markdown", forType: .string)
  let afterCopyCount = testPB.changeCount
  precondition(snap.restore(ifChangeCountEquals: afterCopyCount, to: testPB))
  precondition(testPB.string(forType: .string) == "user-original-clip")
  // If user copied something else meanwhile, restore must NOT overwrite it.
  testPB.clearContents()
  testPB.setString("user-new-clip", forType: .string)
  precondition(!snap.restore(ifChangeCountEquals: afterCopyCount, to: testPB))
  precondition(testPB.string(forType: .string) == "user-new-clip")
  testPB.releaseGlobally()
  let file = dir.appendingPathComponent("config.json")
  try Data(
    #"{"chat":{"model":"neon","thinking":"low"},"task":{"model":"carbon","folder":null},"folders":{},"future":1}"#
      .utf8
  ).write(to: file)
  let prefs = try Preferences.load(file)
  precondition(prefs.maxRunning == Preferences.defaultMaxRunning && prefs.maxRunning == 5)
  precondition(prefs.retentionDays == 30 && prefs.retentionMaxJobs == 1000)
  let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
  precondition(prefs.folderIssue("~", alias: "example", editing: "") == nil)
  precondition(prefs.folderIssue("/", alias: "example", editing: "") != nil)
  precondition(prefs.folderIssue("~", alias: "bad/name", editing: "") != nil)
  precondition(connectedFolderPath("~") == home && connectedFolderPath(home) == home)
  precondition(connectedFolderPath("~/") == home && connectedFolderPath("/") == nil)
  precondition(connectedFolderPath("example") == nil && overlap(home, home + "/Workspace"))
  var next = prefs
  next.level = "high"
  next.maxRunning = 50
  next.retentionDays = 14
  next.retentionMaxJobs = 500
  next.folders = ["test": "~"]
  next.folder = "test"
  next.fixedHome = true
  try next.save(prefs, file: file)
  let saved = try Preferences.load(file)
  precondition(saved == next && saved.maxRunning == 50 && saved.retentionDays == 14 && saved.retentionMaxJobs == 500)
  let retained = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
  precondition(retained["future"] as? Int == 1)
  // Out-of-range max_running / retention values must fail validation.
  for badLimit in [0, 51] {
    let badFile = dir.appendingPathComponent("bad-\(badLimit).json")
    try Data(
      #"{"chat":{"model":"neon","thinking":"low"},"task":{"model":"carbon","folder":null},"folders":{},"max_running":\#(badLimit)}"#
        .utf8
    ).write(to: badFile)
    var threw = false
    do { _ = try Preferences.load(badFile) } catch { threw = true }
    precondition(threw)
  }
  for (key, badVal) in [("retention_days", -1), ("retention_days", 3651), ("retention_max_jobs", 5)] {
    let badFile = dir.appendingPathComponent("bad-\(key)-\(badVal).json")
    try Data(
      #"{"chat":{"model":"neon","thinking":"low"},"task":{"model":"carbon","folder":null},"folders":{},"\#(key)":\#(badVal)}"#
        .utf8
    ).write(to: badFile)
    var threw = false
    do { _ = try Preferences.load(badFile) } catch { threw = true }
    precondition(threw)
  }
  // Queue retention & pruning checks.
  let pruneDB = try Jobs(dir.appendingPathComponent("prune.sqlite"))
  precondition(pruneDB.currentJournalMode() == "wal")
  let baseTS = Date().timeIntervalSince1970
  let oldTS = String(baseTS - 40 * 86400)
  let midTS = String(baseTS - 5 * 86400)
  let newTS = String(baseTS - 60)
  // Old terminal rows (eligible by age), recent terminal rows (eligible by count cap),
  // plus active, unconfirmed, and an old done parent referenced by an active child (must be kept).
  try pruneDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["old-done", oldTS, oldTS, "done", "{}"])
  try pruneDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["old-err", oldTS, oldTS, "error", "{}"])
  try pruneDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["old-parent", oldTS, oldTS, "done", "{}"])
  try pruneDB.query(
    "INSERT INTO jobs(id,created,changed,state,request,parent) VALUES(?,?,?,?,?,?)",
    ["active-child", oldTS, oldTS, "running", "{}", "old-parent"])
  try pruneDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["old-unconfirmed", oldTS, oldTS, "unconfirmed", "{}"])
  try pruneDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["mid-done-1", midTS, midTS, "done", "{}"])
  try pruneDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["mid-done-2", String(baseTS - 4 * 86400), String(baseTS - 4 * 86400), "canceled", "{}"])
  try pruneDB.query(
    "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
    ["new-done", newTS, newTS, "done", "{}"])
  try pruneDB.query(
    "INSERT INTO maintenance(id,op,requested,done) VALUES(?,?,?,?)",
    ["m-old", "refresh_usage", oldTS, oldTS])
  try pruneDB.query(
    "INSERT INTO maintenance(id,op,requested,done) VALUES(?,?,?,NULL)",
    ["m-pending", "clear_composer", oldTS])
  try pruneDB.query(
    "INSERT INTO recovery(id,requested,error) VALUES(?,?,?)",
    ["old-done", oldTS, "failed"])
  try pruneDB.query(
    "INSERT INTO recovery(id,requested,error) VALUES(?,?,NULL)",
    ["old-unconfirmed", oldTS])
  // Dry-run with days=30, keep=2 (keeps newest 2 recent terminal rows + protected old-parent -> deletes old-done, old-err, mid-done-1).
  let dryReport = try pruneDB.prune(
    maxAgeDays: 30, maxTerminalJobs: 2, dryRun: true, vacuum: false, nowTS: baseTS)
  precondition(dryReport.deletedJobs == 3 && dryReport.deletedMaintenance == 1 && dryReport.deletedRecovery == 1)
  precondition(dryReport.remainingJobs == 5)
  // Real prune + vacuum.
  let realReport = try pruneDB.prune(
    maxAgeDays: 30, maxTerminalJobs: 2, dryRun: false, vacuum: true, nowTS: baseTS)
  precondition(realReport.deletedJobs == 3 && realReport.deletedMaintenance == 1 && realReport.deletedRecovery == 1)
  precondition(realReport.remainingJobs == 5 && realReport.walMode && realReport.vacuumed)
  let keptIDs = Set(try pruneDB.query("SELECT id FROM jobs").compactMap { $0["id"] })
  precondition(keptIDs == Set(["old-parent", "active-child", "old-unconfirmed", "mid-done-2", "new-done"]))
  let keptMaint = try pruneDB.query("SELECT id FROM maintenance").compactMap { $0["id"] }
  precondition(keptMaint == ["m-pending"])
  let keptRec = try pruneDB.query("SELECT id FROM recovery").compactMap { $0["id"] }
  precondition(keptRec == ["old-unconfirmed"])
  let root = dir.resolvingSymlinksInPath()
  let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
  try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
  try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
  let a = Request(op: "submit", folder: root.path, project: first.path)
  let b = Request(op: "submit", folder: root.path, project: second.path)
  try validateTaskPaths(a)
  try validateTaskPaths(b)
  precondition(!overlap(a.workScope, b.workScope))
  precondition(overlap(a.workScope, first.path + "/nested"))
  precondition(overlap(a.workScope, Request(op: "submit", folder: root.path).workScope))
  let managedSet: Set<String> = ["sidebar.conversation.c_worker1"]
  precondition(
    canLeaveActiveScreen(
      current: "new", hasStopButton: false, managedRunningConversations: managedSet))
  precondition(
    canLeaveActiveScreen(
      current: "sidebar.conversation.c_worker1", hasStopButton: true,
      managedRunningConversations: managedSet))
  precondition(
    !canLeaveActiveScreen(
      current: "sidebar.conversation.c_manual", hasStopButton: true,
      managedRunningConversations: managedSet))
  precondition(
    !canLeaveActiveScreen(
      current: "new", hasStopButton: true, managedRunningConversations: managedSet))
  precondition(isGeminiSettingsWindowDescriptor(title: "用量限额", id: "", hasSettingsMarker: false))
  precondition(isGeminiSettingsWindowDescriptor(title: "常规", id: "", hasSettingsMarker: false))
  precondition(isGeminiSettingsWindowDescriptor(title: "Speak to Window", id: "", hasSettingsMarker: false))
  precondition(isGeminiSettingsWindowDescriptor(title: "Gemini 的声音", id: "", hasSettingsMarker: false))
  precondition(isGeminiSettingsWindowDescriptor(title: "Future Tab", id: "", hasSettingsMarker: true))
  precondition(!isGeminiSettingsWindowDescriptor(title: "Gemini - Sample Project", id: "", hasSettingsMarker: false))
  precondition(!isGeminiSettingsWindowDescriptor(title: "Gemini", id: "", hasSettingsMarker: true))
  precondition(!isGeminiSettingsWindowDescriptor(title: "Open", id: "open-panel", hasSettingsMarker: true))
  precondition(isUsageReloadButton(help: "重新加载", description: "", title: ""))
  precondition(isUsageReloadButton(help: "", description: "Reload", title: ""))
  precondition(!isUsageReloadButton(help: "", description: "", title: ""))
  precondition(!isUsageReloadButton(help: "隐藏边栏", description: "隐藏边栏", title: ""))
  precondition(normalizeProgressFragment("已思考 12 秒") == "")
  precondition(normalizeProgressFragment("Thinking for 45s") == "")
  precondition(normalizeProgressFragment("更新时间：3 分钟前") == "")
  precondition(normalizeProgressFragment("正在深入思考") == "正在深入思考")
  precondition(normalizeProgressFragment("已执行 pytest，32 passed") == "已执行 pytest，32 passed")
  let fpBase = computeProgressFingerprint(
    totalRows: 4,
    tailNodes: [
      AnswerNode(role: "AXButton", id: "", label: "正在深入思考", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "", text: "已思考 12 秒"),
      AnswerNode(role: "AXStaticText", id: "", label: "", text: "Step 1"),
    ]
  )
  let fpTimerTick = computeProgressFingerprint(
    totalRows: 4,
    tailNodes: [
      AnswerNode(role: "AXButton", id: "", label: "正在深入思考", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "", text: "已思考 99 秒"),
      AnswerNode(role: "AXStaticText", id: "", label: "", text: "Step 1"),
    ]
  )
  let fpProgress = computeProgressFingerprint(
    totalRows: 4,
    tailNodes: [
      AnswerNode(role: "AXButton", id: "", label: "正在深入思考", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "", text: "Step 1\nStep 2"),
    ]
  )
  let fpNewRow = computeProgressFingerprint(
    totalRows: 5,
    tailNodes: [
      AnswerNode(role: "AXButton", id: "", label: "正在深入思考", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "", text: "Step 1"),
    ]
  )
  precondition(fpBase == fpTimerTick && fpBase != fpProgress && fpBase != fpNewRow)
  precondition(!shouldStopForStall(idleSeconds: 599, timeoutSeconds: 600, progressed: false))
  precondition(!shouldStopForStall(idleSeconds: 900, timeoutSeconds: 600, progressed: true))
  precondition(shouldStopForStall(idleSeconds: 600, timeoutSeconds: 600, progressed: false))
  precondition(isGeminiServerErrorReply("出了点问题。请稍后重试。"))
  precondition(isGeminiServerErrorReply("  Something went wrong. Please try again later. \n"))
  precondition(!isGeminiServerErrorReply("已完成迁移并验证通过。"))
  precondition(!isGeminiServerErrorReply("OK"))
  precondition(shouldAutoClearReturnedDraft(composerText: "  hello task\n", jobPrompt: "hello task"))
  precondition(!shouldAutoClearReturnedDraft(composerText: "user new draft", jobPrompt: "hello task"))
  precondition(!shouldAutoClearReturnedDraft(composerText: "", jobPrompt: "hello task"))
  precondition(
    findMatchingWorkerDraftPrompt(
      composerText: "  worker prompt B \n", recentWorkerPrompts: ["worker prompt A", "worker prompt B"])
      == "worker prompt B")
  precondition(
    findMatchingWorkerDraftPrompt(
      composerText: "manual user draft", recentWorkerPrompts: ["worker prompt A", "worker prompt B"])
      == nil)
  precondition(pollIntervalSeconds(activeCount: 1) == 4.0)
  precondition(pollIntervalSeconds(activeCount: 3) == 6.0)
  precondition(pollIntervalSeconds(activeCount: 5) == 9.0)
  precondition(pollIntervalSeconds(activeCount: 8) == 12.0)
  precondition(
    shouldAutoRestartGemini(
      rssMB: 3500, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
      hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
      cooldownElapsed: true))
  precondition(
    !shouldAutoRestartGemini(
      rssMB: 3500, thresholdMB: 0, activeCount: 0, queuedCount: 0,
      hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
      cooldownElapsed: true))
  precondition(
    !shouldAutoRestartGemini(
      rssMB: 3500, thresholdMB: 3072, activeCount: 1, queuedCount: 0,
      hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
      cooldownElapsed: true))
  precondition(
    !shouldAutoRestartGemini(
      rssMB: 3500, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
      hasPendingRecoveryOrMaintenance: false, isFrontmost: true, hasDraft: false,
      cooldownElapsed: true))
  precondition(
    !shouldAutoRestartGemini(
      rssMB: 3500, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
      hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: true,
      cooldownElapsed: true))
  precondition(
    !shouldAutoRestartGemini(
      rssMB: 3500, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
      hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
      cooldownElapsed: false))
  do {
    try validateTaskPaths(Request(op: "submit", folder: first.path, project: second.path))
    fatalError("project escaped folder")
  } catch is Problem {}
  let link = root.appendingPathComponent("link")
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
  do {
    try validateTaskPaths(Request(op: "submit", folder: root.path, project: link.path))
    fatalError("changed project path accepted")
  } catch is Problem {}
  do {
    try prefs.save(prefs, file: file)
    fatalError("stale config was overwritten")
  } catch is Problem {}
  precondition(WorkerPaths.config.lastPathComponent == "settings.json")
  if ProcessInfo.processInfo.environment["GEMINI_WORKER_CONFIG"] == nil {
    precondition(WorkerPaths.config.deletingLastPathComponent().standardizedFileURL == WorkerPaths.data.standardizedFileURL)
  }
  var sampleRules = ApprovalRules()
  sampleRules.allowedCommands = ["/bin/ls -la"]
  sampleRules.trustedADBHosts = ["192.0.2.1"]
  sampleRules.reviewCommands = ["git status"]
  sampleRules.approvalHistory = ["/bin/ls -la"]
  sampleRules.jevThreshold = 0.85
  sampleRules.jevInstructions = "custom"
  var approvalDraft = ApprovalPreferences(rules: sampleRules, backgroundVisits: true)
  precondition(!approvalDraft.allowAll && approvalDraft.autoAllowDiagnostics && !approvalDraft.jevEnabled && approvalDraft.markedScripts)
  approvalDraft.allowAll = true
  approvalDraft.autoAllowDiagnostics = false
  approvalDraft.jevEnabled = true
  approvalDraft.markedScripts = false
  approvalDraft.jevConfigPath = "  /tmp/example.env  "
  approvalDraft.apply(to: &sampleRules)
  precondition(sampleRules.allowsEverything && !sampleRules.autoAllowBuiltInDiagnostics && sampleRules.jevEnabled && !sampleRules.markedScriptsEnabled)
  precondition(sampleRules.jevConfigurationPath == "/tmp/example.env")
  precondition(sampleRules.allowedCommands == ["/bin/ls -la"] && sampleRules.trustedADBHosts == ["192.0.2.1"] && sampleRules.reviewCommands == ["git status"] && sampleRules.approvalHistory == ["/bin/ls -la"] && sampleRules.jevThreshold == 0.85 && sampleRules.jevInstructions == "custom")
  approvalDraft.jevConfigPath = "   "
  approvalDraft.apply(to: &sampleRules)
  precondition(sampleRules.jevConfigurationPath == nil)
  print("Queue, restart, duplicate claim, folder exclusion and preferences checks passed.")
}
