import Darwin
import Foundation
import SQLite3
import notify

// MARK: - Darwin Queue Change Notification IPC

enum QueueNotify {
  static let queueChangedName = "io.github.ginhoor.gemini-worker.queue-changed"

  static func postQueueChanged() {
    _ = notify_post(queueChangedName)
  }
}

final class QueueObserver {
  private var token: Int32 = NOTIFY_TOKEN_INVALID

  init(queue: DispatchQueue, handler: @escaping () -> Void) {
    var outToken: Int32 = NOTIFY_TOKEN_INVALID
    let status = notify_register_dispatch(QueueNotify.queueChangedName, &outToken, queue) { _ in
      handler()
    }
    if status == NOTIFY_STATUS_OK {
      token = outToken
    }
  }

  deinit {
    if token != NOTIFY_TOKEN_INVALID {
      notify_cancel(token)
      token = NOTIFY_TOKEN_INVALID
    }
  }
}

final class QueueWakeupWaiter {
  private let semaphore = DispatchSemaphore(value: 0)
  private var observer: QueueObserver?

  init() {
    let q = DispatchQueue(label: "GeminiWorker.notify-waiter", qos: .utility)
    observer = QueueObserver(queue: q) { [weak self] in
      self?.semaphore.signal()
    }
  }

  func wait(seconds: TimeInterval) {
    guard seconds > 0 else { return }
    _ = semaphore.wait(timeout: .now() + seconds)
  }

  func signal() {
    semaphore.signal()
  }
}

// MARK: - Shared Typed SQLite Store

enum SQLValue {
  case null
  case text(String)
  case double(Double)
  case int64(Int64)
  case bool(Bool)

  static func from(_ raw: Any?) -> SQLValue {
    guard let raw, !(raw is NSNull) else { return .null }
    if CFGetTypeID(raw as CFTypeRef) == CFBooleanGetTypeID(), let b = raw as? Bool {
      return .bool(b)
    }
    switch raw {
    case let s as String: return .text(s)
    case let d as Double: return .double(d)
    case let i as Int: return .int64(Int64(i))
    case let i as Int64: return .int64(i)
    default: return .text(String(describing: raw))
    }
  }
}

struct JobRow {
  let id: String
  let created: Double
  let changed: Double
  let state: String
  let request: String
  let conversation: String?
  let answer: String?
  let imageManifest: String?
  let videoManifest: String?
  let error: String?
  let parent: String?
  let restored: Bool
  let dedup: String?
  let actualModel: String?
  let incomplete: Bool
  var ownerKeyID: String = "local"
}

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

final class QueueStore {
  private var db: OpaquePointer?
  let url: URL
  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  init(at url: URL) throws {
    self.url = url
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard
      sqlite3_open_v2(
        url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        == SQLITE_OK
    else {
      throw Problem("Failed to open queue.sqlite")
    }
    sqlite3_busy_timeout(db, 8000)
    _ = try? exec("PRAGMA synchronous=NORMAL")

    // Fast steady-state path: zero DDL, zero UPDATE, zero PRAGMA user_version writes once schema v2 is present.
    let currentVersion = Self.intValue(try query("PRAGMA user_version").first?["user_version"])
    let existingJobColumns = Set(
      try query("PRAGMA table_info(jobs)").compactMap { $0["name"] as? String })
    let needsMigration = currentVersion < 2 || !existingJobColumns.contains("owner_key_id")

    if !needsMigration {
      if currentJournalMode() != "wal" {
        _ = try? exec("PRAGMA journal_mode=WAL")
      }
      return
    }

    if currentJournalMode() != "wal" {
      _ = try? exec("PRAGMA journal_mode=WAL")
    }
    try exec(
      """
      CREATE TABLE IF NOT EXISTS jobs (
        id TEXT PRIMARY KEY, created REAL, changed REAL, state TEXT, request TEXT,
        conversation TEXT, answer TEXT, error TEXT, parent TEXT UNIQUE, restored INTEGER,
        dedup TEXT UNIQUE, image_manifest TEXT, video_manifest TEXT, actual_model TEXT, incomplete INTEGER,
        owner_key_id TEXT NOT NULL DEFAULT 'local')
      """)
    // Older CLI/daemon processes may still share this queue during a rolling upgrade.
    let jobColumns = Set(
      try query("PRAGMA table_info(jobs)").compactMap { $0["name"] as? String })
    for (col, typeName) in [
      ("image_manifest", "TEXT"),
      ("video_manifest", "TEXT"),
      ("actual_model", "TEXT"),
      ("incomplete", "INTEGER"),
      ("owner_key_id", "TEXT NOT NULL DEFAULT 'local'"),
    ] where !jobColumns.contains(col) {
      do { try exec("ALTER TABLE jobs ADD COLUMN \(col) \(typeName)") }
      catch {
        if !(try query("PRAGMA table_info(jobs)").contains { $0["name"] as? String == col }) {
          throw error
        }
      }
    }
    _ = try? exec("UPDATE jobs SET owner_key_id='local' WHERE owner_key_id IS NULL OR owner_key_id=''")
    try exec("CREATE INDEX IF NOT EXISTS worker_state ON jobs(state)")
    try exec("CREATE INDEX IF NOT EXISTS worker_state_changed ON jobs(state, changed)")
    try exec("CREATE INDEX IF NOT EXISTS idx_jobs_owner_created ON jobs(owner_key_id, created DESC)")
    try exec(
      "CREATE INDEX IF NOT EXISTS idx_jobs_conversation_owner ON jobs(conversation, owner_key_id)")
    try exec(
      """
      CREATE TABLE IF NOT EXISTS recovery (
        id TEXT PRIMARY KEY, requested REAL, error TEXT, allow_switch INTEGER)
      """)
    _ = try? exec("ALTER TABLE recovery ADD COLUMN allow_switch INTEGER")
    try exec(
      """
      CREATE TABLE IF NOT EXISTS maintenance (
        id TEXT PRIMARY KEY, op TEXT, requested REAL, done REAL, result TEXT, error TEXT, payload TEXT)
      """)
    _ = try? exec("ALTER TABLE maintenance ADD COLUMN payload TEXT")
    try exec("PRAGMA user_version = 2")
  }

  convenience init(inDataDir dataDir: URL) throws {
    try self.init(at: dataDir.appendingPathComponent("queue.sqlite"))
  }

  deinit {
    sqlite3_close(db)
  }

  var changes: Int32 {
    sqlite3_changes(db)
  }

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
    (try? query("PRAGMA journal_mode").first?["journal_mode"] as? String)?.lowercased() ?? "unknown"
  }

  func exec(_ sql: String, _ params: [SQLValue] = []) throws {
    _ = try query(sql, params)
  }

  func query(_ sql: String, _ params: [SQLValue] = []) throws -> [[String: Any]] {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
      let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite_prepare"
      throw Problem(msg)
    }
    defer { sqlite3_finalize(stmt) }
    for (idx, value) in params.enumerated() {
      let i = Int32(idx + 1)
      let rc: Int32
      switch value {
      case .null:
        rc = sqlite3_bind_null(stmt, i)
      case .text(let s):
        rc = sqlite3_bind_text(stmt, i, s, -1, Self.transient)
      case .double(let d):
        rc = sqlite3_bind_double(stmt, i, d)
      case .int64(let n):
        rc = sqlite3_bind_int64(stmt, i, n)
      case .bool(let b):
        rc = sqlite3_bind_int64(stmt, i, b ? 1 : 0)
      }
      try require(rc == SQLITE_OK, "db_binding")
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

  func queryRecords(_ sql: String, _ params: [SQLValue] = []) throws -> [[String: String]] {
    try query(sql, params).map { raw in
      var rec: [String: String] = [:]
      for (k, v) in raw {
        if let s = v as? String {
          rec[k] = s
        } else if let n = v as? Int64 {
          rec[k] = String(n)
        } else if let d = v as? Double {
          rec[k] = String(d)
        }
      }
      return rec
    }
  }

  static func intValue(_ raw: Any?) -> Int {
    if let n = raw as? Int64 { return Int(n) }
    if let n = raw as? Int { return n }
    if let d = raw as? Double { return Int(d) }
    if let s = raw as? String, let n = Int(s) { return n }
    return 0
  }

  static func doubleValue(_ raw: Any?) -> Double {
    if let d = raw as? Double { return d }
    if let n = raw as? Int64 { return Double(n) }
    if let n = raw as? Int { return Double(n) }
    if let s = raw as? String, let d = Double(s) { return d }
    return 0
  }

  func parseJob(_ raw: [String: Any]) -> JobRow {
    let rawOwner = (raw["owner_key_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let owner = (rawOwner?.isEmpty == false) ? rawOwner! : "local"
    return JobRow(
      id: raw["id"] as? String ?? "",
      created: Self.doubleValue(raw["created"]),
      changed: Self.doubleValue(raw["changed"]),
      state: raw["state"] as? String ?? "",
      request: raw["request"] as? String ?? "{}",
      conversation: raw["conversation"] as? String,
      answer: raw["answer"] as? String,
      imageManifest: raw["image_manifest"] as? String,
      videoManifest: raw["video_manifest"] as? String,
      error: raw["error"] as? String,
      parent: raw["parent"] as? String,
      restored: Self.intValue(raw["restored"]) != 0,
      dedup: raw["dedup"] as? String,
      actualModel: raw["actual_model"] as? String,
      incomplete: Self.intValue(raw["incomplete"]) != 0,
      ownerKeyID: owner
    )
  }

  func getJob(_ id: String) throws -> JobRow {
    guard let raw = try query("SELECT * FROM jobs WHERE id=?", [.text(id)]).first else {
      throw Problem("Unknown job_id")
    }
    return parseJob(raw)
  }

  func getOwnedJob(_ id: String, ownerKeyID: String) throws -> JobRow? {
    guard
      let raw = try query(
        "SELECT * FROM jobs WHERE id=? AND owner_key_id=?",
        [.text(id), .text(ownerKeyID)]
      ).first
    else {
      return nil
    }
    return parseJob(raw)
  }

  func listOwnedJobs(ownerKeyID: String, state: String? = nil, limit: Int = 20) throws -> [JobRow] {
    let clamped = max(1, min(limit, 100))
    if let state, !state.isEmpty {
      return try query(
        "SELECT * FROM jobs WHERE owner_key_id=? AND state=? ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC LIMIT ?",
        [.text(ownerKeyID), .text(state), .int64(Int64(clamped))]
      ).map(parseJob)
    }
    return try query(
      "SELECT * FROM jobs WHERE owner_key_id=? ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC LIMIT ?",
      [.text(ownerKeyID), .int64(Int64(clamped))]
    ).map(parseJob)
  }

  /// Defense against indirect prompt injection via the HTTP API Gateway:
  /// returns `true` whenever `# gemini-worker:run` / `# gemini-ax:run` host script interception must be blocked.
  /// Any conversation associated with a non-`local` job (`owner_key_id != 'local'`) is permanently blocked,
  /// and if the selected conversation is unknown/unsaved while a non-local job is in-flight, fails closed (`true`).
  func isMarkedScriptBlockedForSession(conversationID: String?) throws -> Bool {
    let trimmed = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmed.isEmpty && trimmed != "new" {
      if try query(
        "SELECT 1 AS hit FROM jobs WHERE conversation=? AND owner_key_id != 'local' LIMIT 1",
        [.text(trimmed)]
      ).first != nil {
        return true
      }
      let hasNonLocalDispatching =
        (try query(
          "SELECT 1 AS hit FROM jobs WHERE owner_key_id != 'local' AND state IN ('starting','sending') LIMIT 1"
        ).first) != nil
      if hasNonLocalDispatching {
        let isKnownLocal =
          (try query(
            "SELECT 1 AS hit FROM jobs WHERE conversation=? AND owner_key_id = 'local' LIMIT 1",
            [.text(trimmed)]
          ).first) != nil
        if !isKnownLocal {
          return true
        }
      }
      return false
    }
    return (try query(
      "SELECT 1 AS hit FROM jobs WHERE owner_key_id != 'local' AND state IN ('starting','sending','running') LIMIT 1"
    ).first) != nil
  }

  /// Fail-closed wrapper for AX Monitor / Menu approval checks.
  static func isMarkedScriptBlockedForSession(conversationID: String?, inDataDir dataDir: URL) -> Bool {
    let dbURL = dataDir.appendingPathComponent("queue.sqlite")
    guard FileManager.default.fileExists(atPath: dbURL.path) else {
      return false
    }
    do {
      let store = try QueueStore(at: dbURL)
      return try store.isMarkedScriptBlockedForSession(conversationID: conversationID)
    } catch {
      // Fail-closed if queue.sqlite exists but cannot be verified.
      return true
    }
  }

  func countActiveOwnedJobs(ownerKeyID: String) throws -> Int {
    Self.intValue(
      try query(
        "SELECT COUNT(*) AS c FROM jobs WHERE owner_key_id=? AND state IN ('queued','starting','sending','running')",
        [.text(ownerKeyID)]
      ).first?["c"]
    )
  }

  func countDailyOwnedJobs(ownerKeyID: String, sinceUTCStart: Double, mediaOnly: Bool = false) throws -> Int {
    if mediaOnly {
      let rows = try query(
        "SELECT request FROM jobs WHERE owner_key_id=? AND created>=?",
        [.text(ownerKeyID), .double(sinceUTCStart)]
      )
      var count = 0
      for r in rows {
        if let req = Self.decodeRequest(r["request"] as? String),
          req.expectImage == true || req.expectVideo == true
        {
          count += 1
        }
      }
      return count
    }
    return Self.intValue(
      try query(
        "SELECT COUNT(*) AS c FROM jobs WHERE owner_key_id=? AND created>=?",
        [.text(ownerKeyID), .double(sinceUTCStart)]
      ).first?["c"]
    )
  }

  func queuePositionForOwnedJob(_ id: String, ownerKeyID: String) throws -> (forKey: Int, globalDepth: Int) {
    let globalDepth = Self.intValue(
      try query("SELECT COUNT(*) AS c FROM jobs WHERE state='queued'").first?["c"]
    )
    let forKey = Self.intValue(
      try query(
        "SELECT COUNT(*) AS c FROM jobs WHERE owner_key_id=? AND state='queued' AND rowid <= COALESCE((SELECT rowid FROM jobs WHERE id=? AND owner_key_id=?), 0)",
        [.text(ownerKeyID), .text(id), .text(ownerKeyID)]
      ).first?["c"]
    )
    return (max(1, forKey), max(1, globalDepth))
  }

  private static func decodeRequest(_ raw: String?) -> Request? {
    guard let raw, !raw.isEmpty else { return nil }
    return try? JSONDecoder().decode(Request.self, from: Data(raw.utf8))
  }

  func bootstrap(
    queueExpireSeconds: Int = Preferences.defaultQueueExpireSeconds,
    serializedQueueExpireSeconds: Int = Preferences.defaultSerializedQueueExpireSeconds,
    capacity: Int? = nil
  ) throws {
    let nowTS = Date().timeIntervalSince1970
    // A crash between AXPress and acknowledgement must never replay a send.
    try exec(
      "UPDATE jobs SET state='unconfirmed', error='runner_interrupted_check_gemini', changed=? WHERE state IN ('starting','sending')",
      [.double(nowTS)])
    // A daemon restart mid-Google-Flow call must never double-spend Flow credits or leave an unpolled zombie row.
    // Gateway-managed Flow UDS jobs (`google-flow:gw:%`) are owned and resumed by gemini-worker-gateway independently.
    try exec(
      "UPDATE jobs SET state='unconfirmed', error='google_flow_interrupted_check_flow', changed=? WHERE state='running' AND conversation LIKE 'google-flow:%' AND conversation NOT LIKE 'google-flow:gw:%'",
      [.double(nowTS)])
    _ = try expireStaleQueued(
      maxAge: TimeInterval(queueExpireSeconds),
      serializedMaxAge: TimeInterval(serializedQueueExpireSeconds),
      capacity: capacity,
      nowTS: nowTS)
  }

  @discardableResult
  func expireStaleQueued(
    maxAge: TimeInterval = TimeInterval(Preferences.defaultQueueExpireSeconds),
    serializedMaxAge: TimeInterval = TimeInterval(Preferences.defaultSerializedQueueExpireSeconds),
    capacity: Int? = nil,
    externalRunningCount: Int = 0,
    nowTS: Double = Date().timeIntervalSince1970
  ) throws -> (unblocked: Int, serialized: Int) {
    guard maxAge > 0 || serializedMaxAge > 0 else { return (0, 0) }
    let queuedRows = try query(
      "SELECT id, created, changed, request FROM jobs WHERE state='queued' ORDER BY rowid")
    guard !queuedRows.isEmpty else { return (0, 0) }

    let activeRows = try query(
      "SELECT conversation, request FROM jobs WHERE state IN ('starting','sending','running')")
    let flowRunningCount = activeRows.filter {
      (($0["conversation"] as? String) ?? "").hasPrefix("google-flow:")
    }.count
    let geminiActiveCount = activeRows.count - flowRunningCount
    let effectiveCapacity = capacity.map { min($0, Preferences.maxRunningRange.upperBound) } ?? 0
    let atCapacity =
      effectiveCapacity > 0 && (geminiActiveCount + max(0, externalRunningCount)) >= effectiveCapacity
    let activeScopes = activeRows.compactMap {
      Self.decodeRequest($0["request"] as? String)?.workScope
    }
    var activeConversations = Set<String>()
    for row in activeRows {
      if let cid = row["conversation"] as? String, !cid.isEmpty {
        activeConversations.insert(cid)
      }
      if let reqCid = Self.decodeRequest(row["request"] as? String)?.conversation, !reqCid.isEmpty {
        activeConversations.insert(reqCid)
      }
    }

    let unblockedCutoff = maxAge > 0 ? (nowTS - maxAge) : nil
    let effectiveSerializedCap: TimeInterval =
      serializedMaxAge > 0 ? (maxAge > 0 ? max(serializedMaxAge, maxAge) : serializedMaxAge) : 0
    let serializedCutoff = effectiveSerializedCap > 0 ? (nowTS - effectiveSerializedCap) : nil
    let refreshInterval = maxAge > 0 ? min(60.0, max(1.0, maxAge / 4.0)) : 60.0
    var expiredUnblocked = 0
    var expiredSerialized = 0

    for row in queuedRows {
      guard let id = row["id"] as? String else { continue }
      let req = Self.decodeRequest(row["request"] as? String)
      let blockedByScope =
        req?.workScope != nil && activeScopes.contains { overlap($0, req?.workScope) }
      let blockedByConversation =
        req?.conversation.map { !$0.isEmpty && activeConversations.contains($0) } ?? false
      let isFlowQueuedMedia =
        (req?.expectImage == true || req?.expectVideo == true)
        && req?.flowAttempted != true
        && (req?.mediaProvider ?? "auto").lowercased() != "gemini"
      let blockedByFlowCapacity = isFlowQueuedMedia && flowRunningCount > 0
      let blockedByActive =
        atCapacity || blockedByScope || blockedByConversation || blockedByFlowCapacity

      let created = Self.doubleValue(row["created"])
      let changed = row["changed"] != nil ? Self.doubleValue(row["changed"]) : created
      let waitSince = max(created, changed)

      if blockedByActive {
        // Legitimately serialized jobs are protected past `maxAge` (default 10m),
        // but still obey the total `effectiveSerializedCap` (default 30m from `created`)
        // so queued work never hangs indefinitely behind stalled/long chains.
        if let serializedCutoff, created < serializedCutoff {
          try exec(
            "UPDATE jobs SET state='error', error='queue_expired', changed=?, parent=NULL WHERE id=? AND state='queued'",
            [.double(nowTS), .text(id)])
          if changes > 0 { expiredSerialized += 1 }
          continue
        }
        // Keep the unblocked-wait baseline fresh while within the serialized cap
        // so the job does not expire the instant its predecessor finishes.
        if maxAge > 0, nowTS - waitSince >= refreshInterval {
          try exec(
            "UPDATE jobs SET changed=? WHERE id=? AND state='queued'",
            [.double(nowTS), .text(id)])
        }
        continue
      }

      if let unblockedCutoff {
        let exceededUnblocked = waitSince < unblockedCutoff
        let exceededTotalCap = serializedCutoff.map { created < $0 } ?? false
        if exceededUnblocked || exceededTotalCap {
          try exec(
            "UPDATE jobs SET state='error', error='queue_expired', changed=?, parent=NULL WHERE id=? AND state='queued'",
            [.double(nowTS), .text(id)])
          if changes > 0 { expiredUnblocked += 1 }
        }
      }
    }
    if expiredUnblocked > 0 || expiredSerialized > 0 {
      QueueNotify.postQueueChanged()
    }
    return (expiredUnblocked, expiredSerialized)
  }

  /// Returns the subset of `conversationIDs` whose latest recorded Worker job is in a terminal state
  /// (`error`, `canceled`, `done`, `unconfirmed`). Used as a defensive filter so stale sidebar labels
  /// left behind by terminated Worker conversations never permanently occupy `external_running` slots.
  func terminalConversationIDs(matching conversationIDs: Set<String>) throws -> Set<String> {
    guard !conversationIDs.isEmpty else { return [] }
    let ids = Array(conversationIDs)
    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
    let sql = """
      SELECT j.conversation
      FROM jobs j
      INNER JOIN (
        SELECT conversation, MAX(rowid) AS max_rowid
        FROM jobs
        WHERE conversation IN (\(placeholders))
        GROUP BY conversation
      ) latest ON j.rowid = latest.max_rowid
      WHERE j.state IN ('error', 'canceled', 'done', 'unconfirmed')
      """
    let rows = try query(sql, ids.map(SQLValue.text))
    return Set(rows.compactMap { $0["conversation"] as? String })
  }

  func claim(_ id: String) throws -> Bool {
    try exec(
      "UPDATE jobs SET state='starting', changed=? WHERE id=? AND state='queued'",
      [.double(Date().timeIntervalSince1970), .text(id)])
    let ok = changes == 1
    if ok { QueueNotify.postQueueChanged() }
    return ok
  }

  /// Atomically claim a queued media job for Google Flow MCP upstream execution.
  func claimForFlow(_ id: String) throws -> Bool {
    try exec(
      """
      UPDATE jobs
      SET state='running', changed=?, conversation=?, actual_model='google-flow:pending'
      WHERE id=? AND state='queued'
      """,
      [.double(Date().timeIntervalSince1970), .text("google-flow:\(id)"), .text(id)])
    let ok = changes == 1
    if ok { QueueNotify.postQueueChanged() }
    return ok
  }

  /// Mark a queued job as bypassed from Google Flow due to an active Flow circuit breaker
  /// so Gemini App can pick it up immediately and `result_by_id` records the fallback reason.
  @discardableResult
  func markQueuedFlowCircuitFallback(_ id: String, fallbackReason: String) throws -> Bool {
    try exec("BEGIN IMMEDIATE")
    var committed = false
    defer { if !committed { try? exec("ROLLBACK") } }
    let job = try getJob(id)
    guard job.state == "queued" else { return false }
    var dict =
      (try? JSONSerialization.jsonObject(with: Data(job.request.utf8)) as? [String: Any]) ?? [:]
    dict["flowAttempted"] = true
    dict["flowFallbackReason"] = String(fallbackReason.prefix(300))
    let updatedData = try JSONSerialization.data(
      withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes])
    let updatedJSON = String(decoding: updatedData, as: UTF8.self)
    try exec(
      "UPDATE jobs SET request=? WHERE id=? AND state='queued'",
      [.text(updatedJSON), .text(id)])
    let ok = changes == 1
    try exec("COMMIT")
    committed = true
    return ok
  }

  /// Atomically return a failed Google Flow media job back to `queued` so Gemini App executes it
  /// as an automatic fallback (recording `flowAttempted=true` so Flow is never retried in a loop).
  @discardableResult
  func requeueFromFlowFallback(
    _ id: String,
    fallbackReason: String,
    restoreChanged: Double? = nil
  ) throws -> Bool {
    try exec("BEGIN IMMEDIATE")
    var committed = false
    defer { if !committed { try? exec("ROLLBACK") } }
    let job = try getJob(id)
    guard job.state == "running", (job.conversation ?? "").hasPrefix("google-flow:") else {
      return false
    }
    var dict =
      (try? JSONSerialization.jsonObject(with: Data(job.request.utf8)) as? [String: Any]) ?? [:]
    dict["flowAttempted"] = true
    dict["flowFallbackReason"] = String(fallbackReason.prefix(300))
    let updatedData = try JSONSerialization.data(
      withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes])
    let updatedJSON = String(decoding: updatedData, as: UTF8.self)
    let ts = restoreChanged ?? Date().timeIntervalSince1970
    try exec(
      """
      UPDATE jobs
      SET state='queued', changed=?, conversation=NULL, actual_model=NULL, restored=0,
          error=NULL, answer=NULL, incomplete=0, request=?
      WHERE id=? AND state='running'
      """,
      [.double(ts), .text(updatedJSON), .text(id)])
    let ok = changes == 1
    try exec("COMMIT")
    committed = true
    if ok { QueueNotify.postQueueChanged() }
    return ok
  }

  @discardableResult
  func requeue(_ id: String, restoreChanged: Double? = nil) throws -> Bool {
    if let restoreChanged {
      try exec(
        "UPDATE jobs SET state='queued', changed=? WHERE id=? AND state='starting'",
        [.double(restoreChanged), .text(id)])
    } else {
      try exec(
        "UPDATE jobs SET state='queued' WHERE id=? AND state='starting'",
        [.text(id)])
    }
    let ok = changes == 1
    if ok { QueueNotify.postQueueChanged() }
    return ok
  }

  /// Safely requeues a running new-conversation job after Gemini explicitly refused to start it
  /// due to its concurrent task limit (e.g. 15 running tasks) without executing any turn work.
  @discardableResult
  func requeueAfterTaskLimit(
    _ id: String, nowTS: Double = Date().timeIntervalSince1970
  ) throws -> Bool {
    try exec(
      """
      UPDATE jobs
      SET state='queued', changed=?, conversation=NULL, actual_model=NULL, restored=0,
          error=NULL, answer=NULL, incomplete=0
      WHERE id=? AND state='running'
      """,
      [.double(nowTS), .text(id)])
    let ok = changes == 1
    if ok { QueueNotify.postQueueChanged() }
    return ok
  }

  func finishReply(
    _ id: String,
    _ reply: CollectedReply,
    exportTo: String? = nil,
    videoExportTo: String? = nil,
    from states: [String]
  ) throws {
    let hasImagePayload = !reply.images.isEmpty || reply.imageError != nil
    let hasVideoPayload = !reply.videos.isEmpty || reply.videoError != nil
    if !hasImagePayload && !hasVideoPayload {
      try finish(
        id, "done", answer: reply.text, actualModel: reply.actualModel, incomplete: false,
        onlyFromStates: states)
      return
    }
    // Serialize the terminal transition with cancellation and prune. No AX work in this transaction.
    try exec("BEGIN IMMEDIATE")
    var committed = false
    defer { if !committed { try? exec("ROLLBACK") } }
    let job = try getJob(id)
    guard states.contains(job.state) else { return }
    let dataDir = url.deletingLastPathComponent()
    if hasImagePayload {
      let store = ReplyImageStore(dataDir: dataDir, jobID: id)
      let previous = try ImageManifest.decode(job.imageManifest)
      let manifest = store.save(reply, previous: previous, exportTo: exportTo)
      let json = String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self)
      try exec("UPDATE jobs SET image_manifest=? WHERE id=?", [.text(json), .text(id)])
    }
    if hasVideoPayload {
      let store = ReplyVideoStore(dataDir: dataDir, jobID: id)
      let previous = try VideoManifest.decode(job.videoManifest)
      let manifest = store.save(reply, previous: previous, exportTo: videoExportTo)
      let json = String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self)
      try exec("UPDATE jobs SET video_manifest=? WHERE id=?", [.text(json), .text(id)])
    }
    try finish(
      id, "done", answer: reply.text, actualModel: reply.actualModel, incomplete: false,
      onlyFromStates: states)
    try exec("COMMIT")
    committed = true
    QueueNotify.postQueueChanged()
  }

  func finish(
    _ id: String,
    _ state: String,
    error: String? = nil,
    answer: String? = nil,
    actualModel: String? = nil,
    incomplete: Bool = false,
    onlyFromStates: [String]? = nil
  ) throws {
    let trimmedActual = actualModel?.trimmingCharacters(in: .whitespacesAndNewlines)
    let actualVal: SQLValue =
      (trimmedActual != nil && !(trimmedActual!.isEmpty)) ? .text(trimmedActual!) : .null
    var sql = """
      UPDATE jobs SET state=?, changed=?, answer=?, error=?,
      actual_model=COALESCE(?, actual_model), incomplete=?, parent=CASE
      WHEN (state IN ('queued','starting') AND ? IN ('error','canceled')) OR ?='canceled' THEN NULL ELSE parent END
      WHERE id=?
      """
    var values: [SQLValue] = [
      .text(state),
      .double(Date().timeIntervalSince1970),
      answer.map(SQLValue.text) ?? .null,
      error.map(SQLValue.text) ?? .null,
      actualVal,
      .bool(incomplete),
      .text(state),
      .text(state),
      .text(id),
    ]
    if let onlyFromStates, !onlyFromStates.isEmpty {
      let placeholders = Array(repeating: "?", count: onlyFromStates.count).joined(separator: ",")
      sql += " AND state IN (\(placeholders))"
      values.append(contentsOf: onlyFromStates.map(SQLValue.text))
    }
    try exec(sql, values)
    try? FileManager.default.removeItem(
      at: url.deletingLastPathComponent().appendingPathComponent(id + ".cancel"))
    QueueNotify.postQueueChanged()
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
      try exec(
        "DELETE FROM \(table) WHERE id IN (\(placeholders)) AND \(extraPredicate)",
        slice.map(SQLValue.text)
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
      try exec("BEGIN IMMEDIATE")
      inTxn = true
    }
    defer {
      if inTxn { _ = try? exec("ROLLBACK") }
    }

    let totalBefore = Self.intValue(try query("SELECT COUNT(*) AS c FROM jobs").first?["c"])
    let terminalRows = try query(
      """
      SELECT id,
        image_manifest IS NOT NULL AS has_images,
        video_manifest IS NOT NULL AS has_videos,
        COALESCE(changed, created, 0) AS ts
      FROM jobs
      WHERE state IN ('done','error','canceled')
      ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC
      """)

    var jobIDsToDelete: [String] = []
    var imageJobs = Set<String>()
    var videoJobs = Set<String>()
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
      let protectedIDs = Set(protectedRows.compactMap { $0["id"] as? String })

      var keptJobs = 0
      for row in terminalRows {
        guard let id = row["id"] as? String else { continue }
        let ts = Self.doubleValue(row["ts"])
        if protectedIDs.contains(id) {
          continue
        }
        let expiredByAge = cutoff.map { ts < $0 } ?? false
        let exceededByCount = maxTerminalJobs > 0 && keptJobs >= maxTerminalJobs
        if expiredByAge || exceededByCount {
          jobIDsToDelete.append(id)
          if Self.intValue(row["has_images"]) != 0 { imageJobs.insert(id) }
          if Self.intValue(row["has_videos"]) != 0 { videoJobs.insert(id) }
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
        guard let id = row["id"] as? String else { continue }
        let ts = Self.doubleValue(row["ts"])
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
        guard let id = row["id"] as? String else { continue }
        let ts = Self.doubleValue(row["ts"])
        let isOrphan = Self.intValue(row["orphan"]) == 1 || deleteJobSet.contains(id)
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
      try exec("COMMIT")
      inTxn = false

      let dataDir = url.deletingLastPathComponent()
      let fm = FileManager.default
      for id in jobIDsToDelete {
        if imageJobs.contains(id) { ReplyImageStore(dataDir: dataDir, jobID: id).removeCache() }
        if videoJobs.contains(id) { ReplyVideoStore(dataDir: dataDir, jobID: id).removeCache() }
        let cancelPath = dataDir.appendingPathComponent(id + ".cancel").path
        if fm.fileExists(atPath: cancelPath) {
          try? fm.removeItem(atPath: cancelPath)
        }
      }

      if vacuum {
        if isWAL {
          _ = try? exec("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        if (try? exec("VACUUM")) != nil {
          vacuumed = true
        }
        if isWAL, (try? exec("PRAGMA wal_checkpoint(TRUNCATE)")) != nil {
          checkpointed = true
        }
      } else if isWAL {
        if (try? exec("PRAGMA wal_checkpoint(PASSIVE)")) != nil {
          checkpointed = true
        }
      }

      remainingJobs = Self.intValue(try query("SELECT COUNT(*) AS c FROM jobs").first?["c"])
      remainingTerminal = Self.intValue(
        try query("SELECT COUNT(*) AS c FROM jobs WHERE state IN ('done','error','canceled')")
          .first?["c"])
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
}
