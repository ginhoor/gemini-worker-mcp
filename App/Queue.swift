import AppKit
import Foundation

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
  static var update: URL { data.appendingPathComponent("update.json") }
  static var selfHealIncident: URL { data.appendingPathComponent("self-heal-incident.json") }
  static func cancel(_ id: String) -> URL { data.appendingPathComponent(id + ".cancel") }

  static let defaultInstalledAppPath = "/Applications/Gemini Worker.app"
  static let defaultInstalledExecutablePath =
    "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker"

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
      "language": "auto",
      "chat": ["model": "carbon", "thinking": "high"],
      "task": ["model": "carbon", "fixed_home": true, "folder": NSNull()],
      "max_running": Preferences.defaultMaxRunning,
      "auto_restart_gemini_mb": Preferences.defaultAutoRestartGeminiMB,
      "self_heal_auto_restart": Preferences.defaultSelfHealAutoRestart,
      "google_flow_enabled": Preferences.defaultGoogleFlowEnabled,
      "google_flow_video_resolution": Preferences.defaultGoogleFlowVideoResolution,
      "google_flow_max_credits": Preferences.defaultGoogleFlowMaxCredits,
      "double_esc_kill_switch": Preferences.defaultDoubleEscKillSwitch,
      "physical_confirm_gate": Preferences.defaultPhysicalConfirmGate,
      "retention_days": Preferences.defaultRetentionDays,
      "retention_max_jobs": Preferences.defaultRetentionMaxJobs,
      "queue_expire_seconds": Preferences.defaultQueueExpireSeconds,
      "serialized_queue_expire_seconds": Preferences.defaultSerializedQueueExpireSeconds,
      "check_for_updates": Preferences.defaultCheckForUpdates,
      "mcp_tools": ["generate_image": true, "generate_video": true],
      "custom_models": [String](),
      "folders": [String: String](),
    ]
    guard
      let raw = try? JSONSerialization.data(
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

typealias Jobs = QueueStore
typealias Record = [String: String]

struct WorkerStatus {
  var state = "starting"
  var running = 0, waiting = 0, limit = Preferences.defaultMaxRunning
  var description: String {
    switch state {
    case "ready": return L("已就绪", "Ready")
    case "busy": return L("运行中", "Running")
    case "paused": return L("已暂停派单", "Dispatch Paused")
    case "off": return L("未启动", "Not Running")
    case "open_gemini": return L("等待 Gemini 启动", "Waiting for Gemini")
    case "accessibility_required": return L("需要辅助功能权限", "Accessibility Required")
    case "draft_present", "existing_attachment", "busy_or_draft":
      return L("等待输入框空闲", "Waiting for Idle Composer")
    case "user_interacting": return L("等待用户操作结束", "Waiting for User Activity")
    case "open_sidebar", "open_full_window":
      return L("请展开 Gemini 边栏", "Expand Gemini Window & Sidebar")
    case "dialog_or_minimized", "menu_or_dialog_open":
      return L("请检查 Gemini 窗口", "Check Gemini Window")
    case "need_one_gemini_window":
      return L("请保留一个 Gemini 主窗口", "Keep One Gemini Main Window")
    case "config_error": return L("请检查 Worker 设置", "Check Worker Settings")
    case "starting": return L("正在启动", "Starting")
    default: return L("需要检查 · ", "Check Needed · ") + state
    }
  }
}

func idleProbeIntervalSeconds(state: String, hasWaiting: Bool = false) -> Double {
  if hasWaiting && (WorkerClient.composerWaitStates.contains(state) || state == "user_interacting") {
    return 2.0
  }
  return (state == "ready" || state == "paused") ? 15.0 : 5.0
}

func pollIntervalSeconds(activeCount: Int) -> Double {
  switch activeCount {
  case ...1: return 4.0
  case 2...3: return 6.0
  case 4...6: return 9.0
  default: return 12.0
  }
}

struct ActivePollCandidate: Equatable {
  let jobID: String
  let conversationID: String
  let nextPollAt: Double
  let lastPolledAt: Double
  let attentionCooldownUntil: Double
  let awaitingQuestion: Bool
}

struct PollSelection: Equatable {
  let jobID: String
  let isAttentionPreemption: Bool
  let nextCursorIndex: Int?
}

/// Select the next running job to poll:
/// 1. Urgent red-flag preemption: any visible conversation flagged "Needs attention" / "需要注意"
///    (excluding unanswered interactive question cards and recently checked cooldowns) jumps to the front
///    in top-to-bottom sidebar order so permission cards are handled immediately even under high concurrency.
/// 2. Sequential top-to-bottom cyclic sweep: regular due jobs are visited strictly in top-to-bottom visible
///    sidebar order followed by off-screen jobs, advancing monotonically from `lastCursorIndex` before wrapping
///    around to 0 — eliminating visual jumping and guaranteeing zero starvation.
func selectNextPollJob(
  candidates: [ActivePollCandidate],
  now: Double,
  sidebarOrder: [String],
  attentionConversations: Set<String>,
  lastCursorIndex: Int
) -> PollSelection? {
  guard !candidates.isEmpty else { return nil }
  var sidebarRank: [String: Int] = [:]
  for (idx, cid) in sidebarOrder.enumerated() where sidebarRank[cid] == nil {
    sidebarRank[cid] = idx
  }

  // Build deterministic combined order: visible conversations top-to-bottom, then off-screen jobs.
  let indexed: [(candidate: ActivePollCandidate, rank: Int)] = candidates.enumerated().map {
    offset, c in
    let rank = sidebarRank[c.conversationID] ?? (sidebarOrder.count + offset)
    return (c, rank)
  }.sorted { lhs, rhs in
    if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
    if lhs.candidate.lastPolledAt != rhs.candidate.lastPolledAt {
      return lhs.candidate.lastPolledAt < rhs.candidate.lastPolledAt
    }
    return lhs.candidate.jobID < rhs.candidate.jobID
  }

  // 1. Immediate red-flag preemption (top-to-bottom sidebar order, never hijacks regular sweep cursor).
  let urgent = indexed.filter { item in
    attentionConversations.contains(item.candidate.conversationID)
      && !item.candidate.awaitingQuestion
      && item.candidate.attentionCooldownUntil <= now
  }
  if let firstUrgent = urgent.first {
    return PollSelection(
      jobID: firstUrgent.candidate.jobID,
      isAttentionPreemption: true,
      nextCursorIndex: nil
    )
  }

  // 2. Regular due jobs: pick the first due candidate strictly after `lastCursorIndex`, else wrap around.
  let dueItems = indexed.enumerated().filter { $0.element.candidate.nextPollAt <= now }
  guard !dueItems.isEmpty else { return nil }

  let chosen =
    dueItems.first(where: { $0.offset > lastCursorIndex })
    ?? dueItems.first!
  return PollSelection(
    jobID: chosen.element.candidate.jobID,
    isAttentionPreemption: false,
    nextCursorIndex: chosen.offset
  )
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

struct ConcurrencyGateDecision: Equatable {
  let allowed: Bool
  let effectiveRunning: Int
  let effectiveLimit: Int
  let externalRunning: Int
  let blockedByCooldown: Bool
}

/// Evaluates whether a new queued job may be dispatched into Gemini.app without breaching
/// either the user's configured `max_running` or Gemini's official 15-task hard ceiling
/// (accounting for both Worker-managed running jobs and manually started in-progress Gemini sidebar tasks,
/// while excluding terminated Worker conversations whose sidebar badges may lag behind).
func evaluateConcurrencyGate(
  managedRunningCount: Int,
  managedConversationIDs: Set<String>,
  observedActiveSidebarIDs: Set<String>,
  terminalWorkerConversationIDs: Set<String> = [],
  configuredCapacity: Int,
  hardCeiling: Int = Preferences.maxRunningRange.upperBound,
  observedTaskLimit: Int? = nil,
  now: Double,
  cooldownUntil: Double,
  cooldownObservedRunning: Int?
) -> ConcurrencyGateDecision {
  let externalRunning =
    observedActiveSidebarIDs
    .subtracting(managedConversationIDs)
    .subtracting(terminalWorkerConversationIDs)
    .count
  let effectiveRunning = max(0, managedRunningCount) + externalRunning
  var effectiveLimit = min(max(0, configuredCapacity), max(1, hardCeiling))
  if let observedTaskLimit, observedTaskLimit >= 1 {
    effectiveLimit = min(effectiveLimit, observedTaskLimit)
  }
  guard effectiveLimit > 0 else {
    return ConcurrencyGateDecision(
      allowed: false,
      effectiveRunning: effectiveRunning,
      effectiveLimit: 0,
      externalRunning: externalRunning,
      blockedByCooldown: false
    )
  }
  if effectiveRunning >= effectiveLimit {
    return ConcurrencyGateDecision(
      allowed: false,
      effectiveRunning: effectiveRunning,
      effectiveLimit: effectiveLimit,
      externalRunning: externalRunning,
      blockedByCooldown: false
    )
  }
  let stillCooling: Bool = {
    guard cooldownUntil > now else { return false }
    if let prevRunning = cooldownObservedRunning, effectiveRunning < prevRunning {
      return false
    }
    return true
  }()
  return ConcurrencyGateDecision(
    allowed: !stillCooling,
    effectiveRunning: effectiveRunning,
    effectiveLimit: effectiveLimit,
    externalRunning: externalRunning,
    blockedByCooldown: stillCooling
  )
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
  private var db: QueueStore?
  private var timer: DispatchSourceTimer?
  private var notifyObserver: QueueObserver?
  private var nextPoll = [String: Double]()
  private var lastPolledAt = [String: Double]()
  private var attentionCooldown = [String: Double]()
  private var lastPollCursorIndex = -1
  private var lastActivity = [String: Double]()
  private var lastActivityWall = [String: Double]()
  private var lastWorkspaceActivity = [String: Double]()
  private var lastWorkspaceMtime = [String: Double]()
  private var lastWorkspaceProbeAt = [String: Double]()
  private var inFlightWorkspaceProbes = Set<String>()
  private let workspaceProbeQueue = DispatchQueue(
    label: "GeminiWorker.workspaceProbe", qos: .utility)
  private var lastFingerprint = [String: UInt64]()
  private var awaitingInput = [String: PendingUserInput]()
  private var lastAwaitingInput = [String: PendingUserInput]()
  private var taskLimitRequeueCounts = [String: Int]()
  private var taskLimitCooldownUntil: Double = -1e9
  private var taskLimitCooldownRunning: Int?
  private var observedGeminiTaskLimit: Int?
  private var lastExternalRunningCount = 0
  private var lastProbe = -100.0
  private var lastUsageRefresh = -1e9
  private var lastUsageAttempt = -1e9
  private var lastWindowAutoRecover = -1e9
  private var lastGeminiAutoRestart = -1e9
  private var pendingGeminiRelaunch = PendingGeminiRelaunchTracker()
  private var lastComposerWaitLogAt = -1e9
  private var lastComposerWaitLogState: String?
  private var lastAutoPrune = -1e9
  private var lastAutoPrunePolicy: (Int, Int)?
  private var latestUsage: UsageSnapshot?
  private var snapshot = WorkerStatus()
  private var lastStatus = [String: Any]()
  private let selfHeal = SelfHealSupervisor()
  private let livenessWatchdog = SerialQueueWatchdog()
  private var daemonStartedAt = now
  private var lastQueueProgressAt = now
  private var unexpectedUIStateSince: Double?
  private var lastSelfHealCooldownLogAt = -1e9
  private let flowQueue = DispatchQueue(
    label: "GeminiWorker.flowUpstream", qos: .userInitiated, attributes: .concurrent)
  private var activeFlowJobIDs = Set<String>()
  private var flowGlobalCircuitUntil: Double = -1e9
  private var flowGlobalCircuitReason: String?
  private var flowKindCircuitUntil = [String: Double]()
  private var flowKindCircuitReason = [String: String]()
  var onStatus: ((WorkerStatus) -> Void)?
  var onUsage: ((UsageSnapshot) -> Void)?
  var onRequestAXReconnect: (() -> Void)?

  static let activeUsageInterval: Double = 60
  static let idleUsageInterval: Double = 1800
  static let geminiAutoRestartCooldown: Double = 1800
  static let autoPruneInterval: Double = 6 * 3600
  static let maxTaskLimitRequeues: Int = 5
  static let taskLimitCooldownSeconds: Double = 25.0
  static let maxParallelFlowJobs: Int = 2
  static let flowCircuitCooldownSeconds: Double = 90.0

  deinit {
    timer?.cancel()
    livenessWatchdog.stop()
  }

  func start() {
    daemonStartedAt = now
    lastQueueProgressAt = now
    livenessWatchdog.start { [weak self] snap in
      guard let self else { return }
      log(
        "Watchdog 告警：串行调度队列在阶段 \(snap.phase) 已连续阻塞 \(snap.stalledSeconds)s（累计 \(snap.stallCount) 次），已写入脱敏诊断快照。"
      )
      _ = SelfHealIncidentRecorder.writeIncident(
        reason: "serial_queue_frozen(\(snap.phase), \(snap.stalledSeconds)s)",
        workerState: "serial_queue_frozen",
        runningCount: self.snapshot.running,
        queuedCount: self.snapshot.waiting,
        anomalies: [QueueInvariantAnomaly.serialQueueFrozen.rawValue],
        selfHeal: self.selfHeal.snapshot(now: now).toDictionary(),
        liveness: snap,
        appAX: nil
      )
    }
    if let data = try? Data(contentsOf: WorkerPaths.usage),
      let cached = try? JSONDecoder().decode(UsageSnapshot.self, from: data)
    {
      latestUsage = cached
      let age = max(0, Date().timeIntervalSince1970 - cached.fetched_at)
      lastUsageRefresh = now - age
      DispatchQueue.main.async { [weak self] in self?.onUsage?(cached) }
    }
    notifyObserver = QueueObserver(queue: Self.shared) { [weak self] in
      self?.tick()
    }
    let t = DispatchSource.makeTimerSource(queue: Self.shared)
    timer = t
    t.schedule(deadline: .now(), repeating: 1.0, leeway: .milliseconds(200))
    t.setEventHandler { [weak self] in self?.tick() }
    t.resume()
  }

  private func tick() {
    livenessWatchdog.markTickStarted(phase: "bootstrap")
    defer { livenessWatchdog.markTickFinished() }
    let fm = FileManager.default
    let probe = fm.fileExists(atPath: WorkerPaths.probe.path)
    if probe { try? fm.removeItem(at: WorkerPaths.probe) }
    let paused = fm.fileExists(atPath: WorkerPaths.paused.path)
    var snap = snapshot
    var info = lastStatus
    var active: [Record] = []
    var flowActive: [Record] = []
    var waiting: [Record] = []
    var loadedPrefs: Preferences?
    var extraModels: [String] = []
    var limit: Int?
    var queueExpireSeconds = Preferences.defaultQueueExpireSeconds
    var serializedQueueExpireSeconds = Preferences.defaultSerializedQueueExpireSeconds
    var resolvedAppAX: AX?
    var resolvedScreen: Screen?
    var knownPrompts: [String] = []
    var attemptedWindowAutoRecoverThisTick = false
    do {
      loadedPrefs = try? Preferences.load()
      limit = loadedPrefs?.maxRunning
      queueExpireSeconds =
        loadedPrefs?.queueExpireSeconds ?? Preferences.defaultQueueExpireSeconds
      serializedQueueExpireSeconds =
        loadedPrefs?.serializedQueueExpireSeconds
        ?? Preferences.defaultSerializedQueueExpireSeconds
      extraModels = loadedPrefs?.customModels ?? []
      if db == nil {
        let jobs = try QueueStore(at: WorkerPaths.data.appendingPathComponent("queue.sqlite"))
        try jobs.bootstrap(
          queueExpireSeconds: queueExpireSeconds,
          serializedQueueExpireSeconds: serializedQueueExpireSeconds,
          capacity: limit)
        db = jobs
      }
      guard let jobs = db else { return }
      let expired = try jobs.expireStaleQueued(
        maxAge: TimeInterval(queueExpireSeconds),
        serializedMaxAge: TimeInterval(serializedQueueExpireSeconds),
        capacity: limit,
        externalRunningCount: lastExternalRunningCount)
      if expired.unblocked > 0 || expired.serialized > 0 {
        log(
          "已自动抛弃超时排队任务（queue_expired）：发车受阻超时 \(expired.unblocked) 条（阈值 \(queueExpireSeconds)s），串行总上限超时 \(expired.serialized) 条（阈值 \(serializedQueueExpireSeconds)s）。"
        )
      }
      let allActive = try jobs.queryRecords(
        "SELECT id,changed,conversation,request FROM jobs WHERE state='running' ORDER BY changed")
      flowActive = allActive.filter { ($0["conversation"] ?? "").hasPrefix("google-flow:") }
      active = allActive.filter { !($0["conversation"] ?? "").hasPrefix("google-flow:") }
      waiting = try jobs.queryRecords(
        "SELECT id,created,changed,request FROM jobs WHERE state='queued' ORDER BY rowid")
      let retry = try jobs.queryRecords(
        "SELECT j.id,j.state,j.request,j.conversation,r.allow_switch FROM recovery r JOIN jobs j ON j.id=r.id WHERE r.error IS NULL AND j.state IN ('unconfirmed','done') LIMIT 1"
      ).first
      let maint = try jobs.queryRecords(
        "SELECT id,op,payload FROM maintenance WHERE done IS NULL ORDER BY requested LIMIT 1"
      ).first
      var flowWaitingCount = 0
      if !paused && !probe && !waiting.isEmpty {
        let flowCfg = loadedPrefs?.googleFlowConfig ?? GoogleFlowConfig()
        let flowDispatch = launchGoogleFlowJobsIfNeeded(
          jobs: jobs, waiting: waiting, config: flowCfg)
        flowWaitingCount = flowDispatch.heldForFlow.count
        if !flowDispatch.excludeFromGemini.isEmpty {
          waiting.removeAll { row in
            guard let id = row["id"] else { return false }
            return flowDispatch.excludeFromGemini.contains(id)
          }
          let refreshedActive = try jobs.queryRecords(
            "SELECT id,changed,conversation,request FROM jobs WHERE state='running' ORDER BY changed")
          flowActive = refreshedActive.filter { ($0["conversation"] ?? "").hasPrefix("google-flow:") }
          active = refreshedActive.filter { !($0["conversation"] ?? "").hasPrefix("google-flow:") }
        }
      }
      snap.running = active.count + flowActive.count
      snap.waiting = waiting.count + flowWaitingCount
      let restartThresholdMB =
        loadedPrefs?.autoRestartGeminiMB ?? Preferences.defaultAutoRestartGeminiMB
      let retentionDays = loadedPrefs?.retentionDays ?? Preferences.defaultRetentionDays
      let retentionMaxJobs = loadedPrefs?.retentionMaxJobs ?? Preferences.defaultRetentionMaxJobs
      snap.limit = limit ?? 1
      if active.isEmpty && flowActive.isEmpty && waiting.isEmpty && flowWaitingCount == 0 && retry == nil && maint == nil {
        observedGeminiTaskLimit = nil
        taskLimitCooldownRunning = nil
        taskLimitCooldownUntil = -1e9
        lastExternalRunningCount = 0
        taskLimitRequeueCounts.removeAll()
        lastQueueProgressAt = now
        unexpectedUIStateSince = nil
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
              "Auto-pruned history: jobs -\(report.deletedJobs), maintenance -\(report.deletedMaintenance), recovery -\(report.deletedRecovery), remaining \(report.remainingJobs)."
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
      if !probe && active.isEmpty && flowActive.isEmpty && waiting.isEmpty && flowWaitingCount == 0 && retry == nil && maint == nil && !usageDue
        && now - lastProbe < idleProbeIntervalSeconds(state: snapshot.state)
        && snap.running == snapshot.running && snap.waiting == snapshot.waiting
        && snap.limit == snapshot.limit && paused == (snapshot.state == "paused")
      {
        return
      }
      lastProbe = now
      info = [:]
      if !flowActive.isEmpty {
        info["flow_running"] = flowActive.count
      }
      if flowWaitingCount > 0 {
        info["flow_queued"] = flowWaitingCount
      }
      if !probe && active.isEmpty && waiting.isEmpty && retry == nil && maint == nil
        && (!flowActive.isEmpty || flowWaitingCount > 0)
      {
        // Only Google Flow upstream jobs are active/queued: never stall them on Gemini.app window state.
        snap.state = paused ? "paused" : "busy"
        lastQueueProgressAt = now
      } else {
      livenessWatchdog.updatePhase("checkAX")
      let app = try checkAX()
      var axPID: pid_t = 0
      AXUIElementGetPid(app, &axPID)
      if pendingGeminiRelaunch.state?.oldPID != axPID {
        pendingGeminiRelaunch.clear()
      }
      resolvedAppAX = app
      let focusGuard = BackgroundFocusGuard.capture()
      defer { _ = focusGuard.restoreIfGeminiStoleFocus() }
      _ = tryAutoApproveGeminiMCPConnectSheet(in: app)
      if let maint {
        livenessWatchdog.updatePhase("maintenance")
        try handleMaintenance(
          jobs, app, maint, active: active, waiting: waiting, paused: paused, limit: limit,
          extraModels: extraModels)
      }
      livenessWatchdog.updatePhase("screen")
      knownPrompts =
        (!waiting.isEmpty || !active.isEmpty || retry != nil || snapshot.state == "draft_present"
          || snapshot.state == "busy_or_draft" || snapshot.state == "ambiguous_selection")
        ? recentWorkerPrompts(jobs)
        : []
      let screen: Screen
      do {
        screen = try Screen(app)
      } catch let e as Problem where isAutoRecoverableWindowError(e.message) {
        if now - lastWindowAutoRecover >= 4.0 {
          attemptedWindowAutoRecoverThisTick = true
          lastWindowAutoRecover = now
          if tryAutoRecoverGeminiWindowState(
            app, reason: e.message, recentWorkerPrompts: knownPrompts)
          {
            screen = try Screen(app)
          } else {
            throw e
          }
        } else {
          throw e
        }
      }
      resolvedScreen = screen
      info["model"] = modelName(screen.selector?.label ?? "", extraModels: extraModels) ?? "unknown"
      info["mode"] = screen.mode ?? "conversation"
      snap.state = paused ? "paused" : (active.isEmpty ? "ready" : "busy")
      if let retry {
        livenessWatchdog.updatePhase("recover")
        try recover(
          jobs, app, retry, active: active, extraModels: extraModels,
          recentWorkerPrompts: knownPrompts)
      } else {
        do {
          let readyScreen: Screen
          if active.isEmpty {
            readyScreen = try ensureIdleScreen(
              app, screen, recentWorkerPrompts: knownPrompts)
          } else {
            readyScreen = screen
          }
          if limit == nil { snap.state = "config_error" }
          if !probe && maint == nil {
            let frontmost = isGeminiFrontmost(appAX: app)
            if active.isEmpty && waiting.isEmpty && !paused,
              let rssMB = geminiResidentMemoryMB(),
              shouldAutoRestartGemini(
                rssMB: rssMB,
                thresholdMB: restartThresholdMB,
                activeCount: active.count,
                queuedCount: waiting.count,
                hasPendingRecoveryOrMaintenance: false,
                isFrontmost: frontmost,
                hasDraft: false,
                cooldownElapsed: now - lastGeminiAutoRestart >= Self.geminiAutoRestartCooldown
              )
            {
              lastGeminiAutoRestart = now
              livenessWatchdog.updatePhase("restart_gemini")
              log(
                "Gemini.app RSS reached \(rssMB) MB (threshold \(restartThresholdMB) MB) while idle in background; restarting gracefully."
              )
              let restartResult = restartGeminiAppGracefullyWithReport()
              if restartResult.succeeded {
                pendingGeminiRelaunch.clear()
                snap.state = "starting"
                DispatchQueue.main.async { [weak self] in self?.onRequestAXReconnect?() }
              } else if restartResult.oldProcessExited {
                pendingGeminiRelaunch.arm(
                  oldPID: restartResult.oldPID, reason: "idle_rss_restart", now: now)
                snap.state = "open_gemini"
                WorkerLogger.notice(
                  "Gemini.app 旧进程已退出但即时重拉未成功，已登记后台补拉计划（最多 \(pendingGeminiRelaunch.retryDelays.count) 次）。"
                )
              }
            } else {
              livenessWatchdog.updatePhase("schedule")
              try schedule(
                jobs, app, readyScreen, active, waiting, paused ? 0 : (limit ?? 0),
                extraModels: extraModels, recentWorkerPrompts: knownPrompts)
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
          if !canDrive(app) {
            throw Problem("user_interacting")
          }
          if tryAutoClearReturnedWorkerDraft(app, recentWorkerPrompts: knownPrompts) {
            let fresh = try Screen(app)
            resolvedScreen = fresh
            if active.isEmpty { try fresh.idle() }
            if limit == nil { snap.state = "config_error" }
            if !probe && maint == nil {
              livenessWatchdog.updatePhase("schedule")
              try schedule(
                jobs, app, fresh, active, waiting, paused ? 0 : (limit ?? 0),
                extraModels: extraModels, recentWorkerPrompts: knownPrompts)
              if usageDue {
                attemptAutoUsageRefresh(
                  app,
                  mode: isBusyForUsage ? "active" : "idle",
                  intervalSeconds: Int(usageInterval)
                )
              }
            }
          } else {
            if !waiting.isEmpty
              && (lastComposerWaitLogState != e.message || now - lastComposerWaitLogAt >= 60.0)
            {
              lastComposerWaitLogAt = now
              lastComposerWaitLogState = e.message
              let draftText = (try? Screen(app))?.boxText ?? ""
              log(
                "检测到 Gemini 输入框占用（\(e.message)，字符数 \(draftText.count)），\(waiting.count) 个排队任务保持等待，前方草稿消失后自动继续。"
              )
            }
            if let draftText = (try? Screen(app))?.boxText, !draftText.isEmpty {
              info["draft_length"] = draftText.count
              info["draft_sha256"] = ObservationAnchor.shortHash(draftText)
            }
            throw e
          }
        }
      }
      }
    } catch let e as Problem {
      if !attemptedWindowAutoRecoverThisTick && isAutoRecoverableWindowError(e.message),
        now - lastWindowAutoRecover >= 4.0,
        let appAX = resolvedAppAX ?? (try? checkAX())
      {
        attemptedWindowAutoRecoverThisTick = true
        lastWindowAutoRecover = now
        let prompts =
          knownPrompts.isEmpty ? (db.map { recentWorkerPrompts($0) } ?? []) : knownPrompts
        if tryAutoRecoverGeminiWindowState(appAX, reason: e.message, recentWorkerPrompts: prompts),
          let fresh = try? Screen(appAX, settleAmbiguousSelection: false)
        {
          resolvedScreen = fresh
          info["model"] =
            modelName(fresh.selector?.label ?? "", extraModels: extraModels) ?? "unknown"
          info["mode"] = fresh.mode ?? "conversation"
          snap.state = paused ? "paused" : (active.isEmpty ? "ready" : "busy")
        } else {
          snap.state = e.message
        }
      } else {
        snap.state = e.message
      }
    } catch { snap.state = "worker_error" }
    if paused { snap.state = "paused" }
    if pendingGeminiRelaunch.expireIfStale(now: now) {
      WorkerLogger.notice("Gemini.app 后台补拉计划已超过最大生存期（TTL），自动清理以避免过期误拉。")
    }
    if !paused && !probe && snap.state == "open_gemini" && pendingGeminiRelaunch.isDue(now: now),
      let pendingState = pendingGeminiRelaunch.state
    {
      livenessWatchdog.updatePhase("relaunch_gemini_recovery")
      let excluding: Set<pid_t> = pendingState.oldPID.map { [$0] } ?? []
      let attemptNum = pendingState.attemptsMade + 1
      log(
        "检测到此前后台重启（\(pendingState.reason)）后 Gemini.app 仍未拉起，执行第 \(attemptNum)/\(pendingState.maxAttempts) 次后台补拉。"
      )
      let recoveryResult = relaunchGeminiAppInBackgroundWithReport(excludingPIDs: excluding)
      let exhausted = pendingGeminiRelaunch.recordAttempt(
        succeeded: recoveryResult.succeeded, now: now)
      if recoveryResult.succeeded {
        snap.state = "starting"
        DispatchQueue.main.async { [weak self] in self?.onRequestAXReconnect?() }
      } else if exhausted {
        WorkerLogger.error(
          "Gemini.app 后台补拉已耗尽全部 \(pendingState.maxAttempts) 次重试（原因：\(pendingState.reason)），请检查本机 Gemini.app 状态或手动启动。"
        )
      }
    }
    if !paused && !probe, let jobs = db {
      livenessWatchdog.updatePhase("self_heal")
      runQueueSelfAuditAndHealIfNeeded(
        jobs: jobs,
        appAX: resolvedAppAX ?? (try? checkAX()),
        screen: resolvedScreen,
        snap: &snap,
        info: &info,
        active: active,
        waiting: waiting,
        allowControlledRestart:
          loadedPrefs?.selfHealAutoRestart ?? Preferences.defaultSelfHealAutoRestart,
        queueExpireSeconds: queueExpireSeconds,
        serializedQueueExpireSeconds: serializedQueueExpireSeconds,
        limit: limit,
        extraModels: extraModels,
        recentWorkerPrompts: knownPrompts
      )
    }
    let latestActive =
      (try? db?.queryRecords("SELECT id,changed,request FROM jobs WHERE state='running'")) ?? []
    let latestWaitingCount =
      (try? db?.queryRecords("SELECT id FROM jobs WHERE state='queued'").count) ?? snap.waiting
    snap.running = latestActive.count
    snap.waiting = latestWaitingCount
    lastProbe = now
    writeReadySnapshot(snap: snap, baseInfo: info, active: latestActive)
  }

  private func writeReadySnapshot(
    snap: WorkerStatus,
    baseInfo: [String: Any],
    active: [Record]
  ) {
    let stateChanged =
      snap.state != snapshot.state || snap.running != snapshot.running
      || snap.waiting != snapshot.waiting || awaitingInput != lastAwaitingInput
    var info = baseInfo
    snapshot = snap
    lastStatus = info
    lastAwaitingInput = awaitingInput
    info["state"] = snap.state
    info["running"] = snap.running
    info["queued"] = snap.waiting
    info["max_running"] = snap.limit
    if lastExternalRunningCount > 0 {
      info["external_running"] = lastExternalRunningCount
      info["effective_running"] = snap.running + lastExternalRunningCount
    }
    if !activeFlowJobIDs.isEmpty {
      info["flow_running"] = activeFlowJobIDs.count
    }
    if EmergencyStop.shared.isActive {
      info["emergency_stop_active"] = true
      if let reason = EmergencyStop.shared.lastReason {
        info["emergency_stop_reason"] = reason
      }
    }
    if taskLimitCooldownUntil > now {
      info["task_limit_cooldown_s"] = max(1, Int(ceil(taskLimitCooldownUntil - now)))
    }
    if let observedLimit = observedGeminiTaskLimit {
      info["observed_task_limit"] = observedLimit
    }
    info["pid"] = ProcessInfo.processInfo.processIdentifier
    info["version"] = resolvedAppVersion
    var activeTelemetry = [String: [String: Any]]()
    var awaitingIDs: [String] = []
    var awaitingQuestionIDs: [String] = []
    for job in active {
      guard let id = job["id"] else { continue }
      let activityUptime = lastActivity[id] ?? now
      let req = try? request(job)
      let timeout = Double(req?.timeout ?? JobTimeoutPolicy.defaultSeconds(forMode: req?.mode))
      let stallEval = evaluateTaskStall(
        axIdleSeconds: max(0, now - activityUptime),
        workspaceActivityUptime: lastWorkspaceActivity[id],
        lastAXActivityUptime: activityUptime,
        nowUptime: now,
        timeoutSeconds: timeout
      )
      let idleSec = max(0, Int(stallEval.effectiveIdleSeconds))
      let wallTs =
        lastActivityWall[id] ?? (Double(job["changed"] ?? "") ?? Date().timeIntervalSince1970)
      var entry: [String: Any] = [
        "idle_s": idleSec,
        "last_activity_at": wallTs,
      ]
      if let pending = awaitingInput[id] {
        entry["awaiting_approval"] = true
        entry["awaiting_input_kind"] = pending.kind.rawValue
        entry["approval_prompt"] = pending.prompt
        awaitingIDs.append(id)
        if pending.kind == .question {
          entry["awaiting_question"] = true
          if let q = pending.question {
            entry["question"] = q
            entry["question_sha256"] = ObservationAnchor.shortHash(q)
          }
          entry["question_options"] = pending.options
          entry["question_allows_custom_answer"] = pending.allowsCustomAnswer
          awaitingQuestionIDs.append(id)
        }
      }
      activeTelemetry[id] = entry
    }
    if !activeTelemetry.isEmpty {
      info["active_jobs"] = activeTelemetry
    }
    if !awaitingIDs.isEmpty {
      info["awaiting_approval_jobs"] = awaitingIDs.sorted()
    }
    if !awaitingQuestionIDs.isEmpty {
      info["awaiting_question_jobs"] = awaitingQuestionIDs.sorted()
    }
    if let rssMB = geminiResidentMemoryMB() {
      info["gemini_rss_mb"] = rssMB
    }
    if let usage = latestUsage {
      info["usage_summary"] = usage.summary
      info["usage_fetched_at"] = usage.fetched_at
      if let quota = quotaExhaustionInfo(from: usage, maxAgeSeconds: 180) {
        info["quota_exhausted"] = true
        info["quota_exhausted_reason"] = quota.errorString
      }
    }
    var shDict = selfHeal.snapshot(now: now).toDictionary()
    let liveness = livenessWatchdog.snapshot()
    if liveness.stalled {
      shDict["liveness_stalled_s"] = liveness.stalledSeconds
      shDict["liveness_phase"] = liveness.phase
    }
    if liveness.stallCount > 0 {
      shDict["liveness_stall_count"] = liveness.stallCount
    }
    info["self_heal"] = shDict
    if let data = try? JSONSerialization.data(withJSONObject: info) {
      try? data.write(to: WorkerPaths.ready, options: .atomic)
    }
    if stateChanged {
      QueueNotify.postQueueChanged()
    }
    let status = snap
    DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
  }

  private func request(_ job: Record) throws -> Request {
    var r = try JSONDecoder().decode(Request.self, from: Data((job["request"] ?? "").utf8))
    r.cancelFile = WorkerPaths.cancel(try need(job["id"], "invalid_job")).path
    return r
  }

  private func recentWorkerPrompts(_ jobs: QueueStore) -> [String] {
    let activeRows =
      (try? jobs.queryRecords(
        "SELECT request FROM jobs WHERE state IN ('queued','starting','sending','running') ORDER BY rowid DESC LIMIT 100"
      )) ?? []
    let recentRows =
      (try? jobs.queryRecords("SELECT request FROM jobs ORDER BY rowid DESC LIMIT 100")) ?? []
    var prompts: [String] = []
    var seen: Set<String> = []
    for row in activeRows + recentRows {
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

  private func activeFlowCircuitReason(forKind kind: String) -> String? {
    if now < flowGlobalCircuitUntil {
      return flowGlobalCircuitReason ?? "flow_temporarily_unavailable"
    }
    if let until = flowKindCircuitUntil[kind], now < until {
      return flowKindCircuitReason[kind] ?? "flow_\(kind)_temporarily_unavailable"
    }
    return nil
  }

  private func recordFlowSuccess(kind: String) {
    flowGlobalCircuitUntil = -1e9
    flowGlobalCircuitReason = nil
    flowKindCircuitUntil.removeValue(forKey: kind)
    flowKindCircuitReason.removeValue(forKey: kind)
  }

  private func recordFlowFailureCircuit(code: String, kind: String) {
    switch GoogleFlowRouter.classifyFailureCircuitScope(code: code, kind: kind) {
    case .none:
      break
    case .allMedia:
      flowGlobalCircuitUntil = now + Self.flowCircuitCooldownSeconds
      flowGlobalCircuitReason = code
    case .kindOnly(let k):
      flowKindCircuitUntil[k] = now + Self.flowCircuitCooldownSeconds
      flowKindCircuitReason[k] = code
    }
  }

  private struct FlowDispatchResult {
    var excludeFromGemini = Set<String>()
    var heldForFlow = Set<String>()
  }

  private func launchGoogleFlowJobsIfNeeded(
    jobs: QueueStore,
    waiting: [Record],
    config: GoogleFlowConfig
  ) -> FlowDispatchResult {
    var result = FlowDispatchResult()
    var cachedSpec: GoogleFlowServerSpec?
    var specResolved = false

    func resolveSpecOnce() -> GoogleFlowServerSpec? {
      if !specResolved {
        cachedSpec = GoogleFlowDiscovery.resolveServer(config: config)
        specResolved = true
      }
      return cachedSpec
    }

    for job in waiting {
      guard let id = job["id"],
        let req = try? request(job),
        GoogleFlowRouter.shouldAttemptFlow(request: req, config: config)
      else { continue }

      let kind = req.expectVideo == true ? "video" : "image"
      let explicitFlowOnly =
        (req.mediaProvider ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        == "flow"

      guard let spec = resolveSpecOnce() else {
        if explicitFlowOnly {
          _ = try? jobs.finish(
            id, "error", error: "google_flow_not_installed", onlyFromStates: ["queued"])
          result.excludeFromGemini.insert(id)
        }
        continue
      }

      if let circuitReason = activeFlowCircuitReason(forKind: kind) {
        if explicitFlowOnly {
          _ = try? jobs.finish(
            id, "error", error: "google_flow_circuit_open:\(circuitReason)",
            onlyFromStates: ["queued"])
          result.excludeFromGemini.insert(id)
        } else {
          // Flow is in global/kind circuit cooldown (blocked/credits exhausted): immediately spill over to Gemini App.
          _ = try? jobs.markQueuedFlowCircuitFallback(
            id, fallbackReason: "flow_circuit_open:\(circuitReason)")
        }
        continue
      }

      guard activeFlowJobIDs.count < Self.maxParallelFlowJobs else {
        // Hold excess Flow-eligible jobs in the Flow queue instead of prematurely spilling them onto Gemini App.
        if GoogleFlowRouter.shouldHoldInFlowQueue(
          request: req, config: config, serverAvailable: true, circuitOpenForKind: false)
        {
          result.excludeFromGemini.insert(id)
          result.heldForFlow.insert(id)
        }
        continue
      }
      guard !activeFlowJobIDs.contains(id) else {
        result.excludeFromGemini.insert(id)
        continue
      }
      let previousChanged = Double(job["changed"] ?? job["created"] ?? "")
      guard (try? jobs.claimForFlow(id)) == true else { continue }
      activeFlowJobIDs.insert(id)
      result.excludeFromGemini.insert(id)
      lastActivity[id] = now
      lastActivityWall[id] = Date().timeIntervalSince1970
      recordQueueProgress()
      let kindLabel = req.expectVideo == true ? "视频" : "图片"
      log(
        "优先路由任务 \(id.prefix(8))（\(kindLabel)）至 Google Flow MCP（\(spec.source)），失败将自动回退至 Gemini App 额度。"
      )

      let cancelPath = req.cancelFile
      flowQueue.async { [weak self] in
        let isCancelled: () -> Bool = {
          cancelPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        }
        let outcome: Result<CollectedReply, Error>
        do {
          let reply = try GoogleFlowUpstream.execute(
            request: req,
            jobID: id,
            config: config,
            serverSpec: spec,
            isCancelled: isCancelled
          )
          outcome = .success(reply)
        } catch {
          outcome = .failure(error)
        }

        Self.shared.async { [weak self] in
          guard let self, let store = self.db else { return }
          self.activeFlowJobIDs.remove(id)
          self.lastActivity.removeValue(forKey: id)
          self.lastActivityWall.removeValue(forKey: id)

          switch outcome {
          case .success(let reply):
            self.recordFlowSuccess(kind: kind)
            do {
              try store.finishReply(
                id,
                reply,
                exportTo: req.imageOutputDirectory,
                videoExportTo: req.videoOutputDirectory,
                from: ["running"]
              )
              self.recordQueueProgress()
              log("Google Flow MCP 已完成任务 \(id.prefix(8))（\(reply.text)），未消耗 Gemini App 额度。")
            } catch {
              let errText = (error as? Problem)?.message ?? error.localizedDescription
              _ = try? store.finish(
                id, "error", error: "flow_ingest_failed:\(errText)", onlyFromStates: ["running"])
              log("Google Flow MCP 输出入库失败（任务 \(id.prefix(8))）：\(errText)")
            }
          case .failure(let err):
            let code = (err as? Problem)?.message ?? err.localizedDescription
            if isCancelled() || code == "canceled_by_user" {
              _ = try? store.finish(id, "canceled", error: nil, onlyFromStates: ["running"])
              log("任务 \(id.prefix(8)) 在 Google Flow 执行期间已被用户取消。")
            } else if code.hasPrefix("flow_unconfirmed") {
              _ = try? store.finish(
                id, "unconfirmed", error: code, onlyFromStates: ["running"])
              log("任务 \(id.prefix(8)) 在 Google Flow 执行状态未确认（\(code)），已标记为 unconfirmed，不自动重发以免重复扣点。")
            } else {
              self.recordFlowFailureCircuit(code: code, kind: kind)
              if explicitFlowOnly {
                _ = try? store.finish(
                  id, "error", error: "google_flow_failed:\(code)", onlyFromStates: ["running"])
                log("任务 \(id.prefix(8)) 指定仅使用 Google Flow 但执行失败：\(code)")
              } else {
                do {
                  let requeued = try store.requeueFromFlowFallback(
                    id, fallbackReason: code, restoreChanged: previousChanged)
                  if requeued {
                    log(
                      "Google Flow MCP 执行失败（\(code)），任务 \(id.prefix(8)) 已自动回退至 Gemini App 额度继续执行。"
                    )
                  }
                } catch {
                  _ = try? store.finish(
                    id, "error", error: "flow_fallback_failed:\(code)", onlyFromStates: ["running"])
                }
              }
            }
          }
          self.tick()
        }
      }
    }
    return result
  }

  private func recordQueueProgress() {
    let wasCircuitOpen = selfHeal.circuitOpen
    lastQueueProgressAt = now
    unexpectedUIStateSince = nil
    selfHeal.recordForwardProgress(now: now)
    if wasCircuitOpen {
      SelfHealIncidentRecorder.clearIncident()
      log("队列自愈熔断已自动解除：检测到任务恢复正常推进。")
    }
  }

  private func runQueueSelfAuditAndHealIfNeeded(
    jobs: QueueStore,
    appAX: AX?,
    screen: Screen?,
    snap: inout WorkerStatus,
    info: inout [String: Any],
    active: [Record],
    waiting: [Record],
    allowControlledRestart: Bool,
    queueExpireSeconds: Int,
    serializedQueueExpireSeconds: Int,
    limit: Int?,
    extraModels: [String],
    recentWorkerPrompts: [String]
  ) {
    let hasWork = !active.isEmpty || !waiting.isEmpty
    let currentModel = info["model"] as? String
    let isUnexpectedNow =
      hasWork
      && (currentModel == "unknown"
        || (!WorkerClient.normalStates.contains(snap.state)
          && !WorkerClient.composerWaitStates.contains(snap.state)
          && !selfHealExternalBlockerStates.contains(snap.state)))
    if isUnexpectedNow {
      if unexpectedUIStateSince == nil { unexpectedUIStateSince = now }
    } else {
      unexpectedUIStateSince = nil
    }

    if !hasWork {
      if WorkerClient.normalStates.contains(snap.state) {
        recordQueueProgress()
      }
      return
    }

    let userInteracting: Bool = {
      if snap.state == "user_interacting" { return true }
      if let appAX { return !canDrive(appAX) }
      return false
    }()

    let facts: ComposerAuditFacts = {
      guard let appAX else {
        return ComposerAuditFacts(
          boxEmpty: true,
          hasAttachment: false,
          hasStopButton: false,
          hasEnabledSendButton: false,
          hasGenuineUserDraft: false,
          hasOpenPanelOrSheet: false,
          hasOpenMenu: false
        )
      }
      let prompts = recentWorkerPrompts.isEmpty ? self.recentWorkerPrompts(jobs) : recentWorkerPrompts
      return inspectComposerStateForAudit(appAX, screen: screen, recentWorkerPrompts: prompts)
    }()

    let auditRecords: [ActiveJobAuditRecord] = active.compactMap { job in
      guard let id = job["id"] else { return nil }
      let req = try? request(job)
      let timeout = Double(req?.timeout ?? JobTimeoutPolicy.defaultSeconds(forMode: req?.mode))
      return ActiveJobAuditRecord(
        id: id,
        changedWallTime: Double(job["changed"] ?? ""),
        timeoutSeconds: timeout
      )
    }
    let starvationMetrics = computeActiveJobStarvationMetrics(
      active: auditRecords,
      lastPolledAt: lastPolledAt,
      lastActivity: lastActivity,
      lastWorkspaceActivity: lastWorkspaceActivity,
      daemonStartedAt: daemonStartedAt,
      nowUptime: now,
      nowWallTime: Date().timeIntervalSince1970,
      overdueGraceSeconds: selfHeal.policy.activeOverdueGraceSeconds
    )
    let maxPollStarvation = starvationMetrics.maxPollStarvationSeconds
    let maxOverdueStall = starvationMetrics.maxOverdueStallSeconds
    let allActiveOverdue = starvationMetrics.allActiveOverdue
    let allActiveAwaitingUser =
      !active.isEmpty
      && active.allSatisfy { job in
        guard let id = job["id"] else { return false }
        return awaitingInput[id] != nil
      }

    let auditInput = QueueAuditInput(
      state: snap.state,
      paused: false,
      activeCount: active.count,
      queuedCount: waiting.count,
      allActiveAwaitingUser: allActiveAwaitingUser,
      hasGenuineUserDraft: facts.hasGenuineUserDraft,
      userInteracting: userInteracting,
      boxEmpty: facts.boxEmpty,
      hasAttachment: facts.hasAttachment,
      hasStopButton: facts.hasStopButton,
      modelName: currentModel,
      maxActivePollStarvationSeconds: maxPollStarvation,
      maxActiveOverdueStallSeconds: maxOverdueStall,
      pollIntervalSeconds: pollIntervalSeconds(activeCount: max(1, active.count)),
      secondsSinceQueueProgress: max(0, now - lastQueueProgressAt),
      secondsInUnexpectedUIState: unexpectedUIStateSince.map { max(0, now - $0) } ?? 0
    )

    let anomalies = detectQueueAnomalies(auditInput, policy: selfHeal.policy)
    let isFrontmost = isGeminiFrontmost(appAX: appAX)
    let canSafelyRestartGemini =
      appAX != nil
      && !isFrontmost
      && !userInteracting
      && !facts.hasGenuineUserDraft
      && !facts.hasAttachment
      && !facts.hasOpenPanelOrSheet
      && (active.isEmpty || (allActiveOverdue && screen == nil))

    let action = selfHeal.evaluate(
      anomalies: anomalies,
      now: now,
      allowControlledRestart: allowControlledRestart,
      canSafelyRestartGemini: canSafelyRestartGemini,
      hasGenuineUserDraft: facts.hasGenuineUserDraft,
      userInteracting: userInteracting
    )

    let managedRunning = Set(active.compactMap { $0["conversation"] })
    let prompts = recentWorkerPrompts.isEmpty ? self.recentWorkerPrompts(jobs) : recentWorkerPrompts

    switch action {
    case .none:
      break
    case .cooldownWait(let nextLevel, let retryAfter):
      if now - lastSelfHealCooldownLogAt >= 60.0 {
        lastSelfHealCooldownLogAt = now
        log(
          "队列自检发现异常（\(anomalies.map(\.rawValue).joined(separator: ","))），等待冷却 \(retryAfter)s 后执行 \(nextLevel.label)。"
        )
      }
    case .runL1NonDestructiveUI(let reason):
      guard let appAX else {
        selfHeal.recordAttempt(level: .l1NonDestructiveUI, now: now, succeeded: false, reason: reason)
        return
      }
      let healed = trySelfHealNonDestructiveUI(
        appAX,
        reason: reason,
        managedRunningConversations: managedRunning,
        recentWorkerPrompts: prompts
      )
      selfHeal.recordAttempt(level: .l1NonDestructiveUI, now: now, succeeded: healed, reason: reason)
      if healed, let fresh = try? Screen(appAX) {
        info["model"] = modelName(fresh.selector?.label ?? "", extraModels: extraModels) ?? "unknown"
        info["mode"] = fresh.mode ?? "conversation"
        if (try? fresh.idle(leavingRunning: !active.isEmpty)) != nil {
          snap.state = active.isEmpty ? "ready" : "busy"
          unexpectedUIStateSince = nil
        }
      }
    case .runL2ReconcileAndReconnect(let reason):
      log("队列自愈 L2（\(reason)）：触发 AX 观察器重连并执行在途任务全量对账。")
      DispatchQueue.main.async { [weak self] in self?.onRequestAXReconnect?() }
      var reconciledAny = false
      _ = try? jobs.expireStaleQueued(
        maxAge: TimeInterval(queueExpireSeconds),
        serializedMaxAge: TimeInterval(serializedQueueExpireSeconds),
        capacity: limit,
        externalRunningCount: lastExternalRunningCount
      )
      if let appAX {
        reconciledAny = reconcileStarvedRunningJobs(
          jobs: jobs,
          app: appAX,
          active: active,
          hasGenuineUserDraft: facts.hasGenuineUserDraft,
          extraModels: extraModels,
          recentWorkerPrompts: prompts
        )
      }
      selfHeal.recordAttempt(
        level: .l2ReconcileAndReconnect, now: now, succeeded: reconciledAny, reason: reason)
      if reconciledAny {
        lastQueueProgressAt = now
      }
      if let appAX, let fresh = try? Screen(appAX) {
        info["model"] = modelName(fresh.selector?.label ?? "", extraModels: extraModels) ?? "unknown"
        info["mode"] = fresh.mode ?? "conversation"
        if (try? fresh.idle(leavingRunning: !active.isEmpty)) != nil {
          snap.state = active.isEmpty ? "ready" : "busy"
          unexpectedUIStateSince = nil
        }
      }
    case .runL3ControlledRestart(let reason):
      livenessWatchdog.updatePhase("restart_gemini")
      log(
        "队列自愈 L3（\(reason)）：连续 L1/L2 自愈未恢复，且已核验无用户草稿/不在前台，正在后台优雅重启 Gemini.app（1 小时熔断上限 \(selfHeal.policy.l3MaxRestartsPerWindow) 次）。"
      )
      let restartResult = restartGeminiAppGracefullyWithReport()
      let restarted = restartResult.succeeded
      selfHeal.recordAttempt(
        level: .l3ControlledRestart, now: now, succeeded: restarted, reason: reason)
      if restarted {
        pendingGeminiRelaunch.clear()
        lastGeminiAutoRestart = now
        lastQueueProgressAt = now
        unexpectedUIStateSince = nil
        snap.state = "starting"
        DispatchQueue.main.async { [weak self] in self?.onRequestAXReconnect?() }
      } else if restartResult.oldProcessExited {
        lastGeminiAutoRestart = now
        pendingGeminiRelaunch.arm(
          oldPID: restartResult.oldPID, reason: "l3_self_heal(\(reason))", now: now)
        snap.state = "open_gemini"
      }
    case .tripL4CircuitBreaker(let reason):
      let incidentPath = SelfHealIncidentRecorder.writeIncident(
        reason: reason,
        workerState: snap.state,
        runningCount: active.count,
        queuedCount: waiting.count,
        anomalies: anomalies.map(\.rawValue),
        selfHeal: selfHeal.snapshot(now: now).toDictionary(),
        liveness: livenessWatchdog.snapshot(),
        appAX: appAX
      )
      selfHeal.recordAttempt(
        level: .l4CircuitBroken,
        now: now,
        succeeded: false,
        reason: reason,
        incidentFile: incidentPath
      )
      log(
        "队列自愈 L4 熔断已打开（\(reason)）：停止继续盲目重试，已保存脱敏诊断快照 \(incidentPath ?? "unavailable")。"
      )
    }
  }

  private func reconcileStarvedRunningJobs(
    jobs: QueueStore,
    app: AX,
    active: [Record],
    hasGenuineUserDraft: Bool,
    extraModels: [String],
    recentWorkerPrompts: [String]
  ) -> Bool {
    guard !active.isEmpty, canDrive(app) else { return false }
    var liveScreen = try? Screen(app)
    if liveScreen == nil && !hasGenuineUserDraft {
      _ = tryAutoRecoverGeminiWindowState(
        app, reason: "open_full_window", recentWorkerPrompts: recentWorkerPrompts)
      liveScreen = try? Screen(app, settleAmbiguousSelection: false)
    }
    guard let screen = liveScreen else { return false }
    let sidebarSnap = screen.visibleSidebarSnapshot()
    let managedRunning = Set(active.compactMap { $0["conversation"] })
    // Sort most-starved jobs first; if a genuine user draft exists, ONLY inspect the currently open conversation
    // so we never switch away from or disturb the user's unsent draft.
    let candidates = active
      .filter { job in
        guard let cid = job["conversation"] else { return false }
        if hasGenuineUserDraft && cid != screen.current { return false }
        return true
      }
      .sorted { a, b in
        let ta = lastPolledAt[a["id"] ?? ""] ?? 0
        let tb = lastPolledAt[b["id"] ?? ""] ?? 0
        return ta < tb
      }
    let summary = runBoundedL2Reconcile(
      candidates: candidates,
      maxCandidates: 3,
      maxStallStopsPerTick: 1
    ) { job, allowStallStop in
      do {
        let outcome = try pollRunningJob(
          jobs,
          app,
          job: job,
          active: active,
          managedRunning: managedRunning,
          sidebarAttentionIDs: sidebarSnap.attentionIDs,
          isAttentionPreemption: false,
          allowStallStop: allowStallStop,
          extraModels: extraModels,
          recentWorkerPrompts: recentWorkerPrompts
        )
        return L2ReconcilePollOutcome(
          inspected: true,
          triggeredStallStop: outcome.triggeredStallStop,
          wasStallEligible: outcome.wasStallEligible
        )
      } catch {
        return L2ReconcilePollOutcome(
          inspected: false,
          triggeredStallStop: false,
          wasStallEligible: false
        )
      }
    }
    if summary.deferredStallCandidates > 0 {
      log(
        "队列自愈 L2 限停节流：本轮已执行 \(summary.stallStopsTriggered) 次 stalled_timeout 强停，其余 \(summary.deferredStallCandidates) 条已到期在途任务保留待下一轮正常轮询复核。"
      )
    }
    return summary.inspectedCount > 0
  }

  private struct PollJobResult {
    let progressed: Bool
    let triggeredStallStop: Bool
    let wasStallEligible: Bool
  }

  private func clearActiveTracking(for id: String, keepLastPolled: Bool = true) {
    lastActivity.removeValue(forKey: id)
    lastActivityWall.removeValue(forKey: id)
    lastWorkspaceActivity.removeValue(forKey: id)
    lastWorkspaceMtime.removeValue(forKey: id)
    lastWorkspaceProbeAt.removeValue(forKey: id)
    inFlightWorkspaceProbes.remove(id)
    lastFingerprint.removeValue(forKey: id)
    awaitingInput.removeValue(forKey: id)
    attentionCooldown.removeValue(forKey: id)
    if !keepLastPolled {
      nextPoll.removeValue(forKey: id)
      lastPolledAt.removeValue(forKey: id)
    }
  }

  private func scheduleWorkspaceProbeIfNeeded(
    jobID: String,
    request: Request,
    isBaseline: Bool = false
  ) {
    guard request.mode?.lowercased() == "task",
      let projectPath = request.project,
      WorkspaceMtimeScanner.isEligibleProjectDirectory(projectPath)
    else { return }
    let probeNow = now
    guard !inFlightWorkspaceProbes.contains(jobID) else { return }
    if !isBaseline,
      let prevProbe = lastWorkspaceProbeAt[jobID],
      probeNow - prevProbe < WorkspaceMtimeScanner.minProbeIntervalSeconds
    {
      return
    }
    inFlightWorkspaceProbes.insert(jobID)
    lastWorkspaceProbeAt[jobID] = probeNow
    workspaceProbeQueue.async { [weak self] in
      let scan = WorkspaceMtimeScanner.scanMaxMtime(at: projectPath)
      Self.shared.async { [weak self] in
        guard let self else { return }
        self.inFlightWorkspaceProbes.remove(jobID)
        // Ignore stale results after the job left active tracking.
        guard self.lastActivity[jobID] != nil || self.lastPolledAt[jobID] != nil else { return }
        guard let maxMtime = scan.maxMtime else { return }
        let observedNow = now
        if let prev = self.lastWorkspaceMtime[jobID] {
          if !isBaseline && maxMtime > prev + 0.001 {
            self.lastWorkspaceMtime[jobID] = maxMtime
            self.lastWorkspaceActivity[jobID] = observedNow
          }
        } else {
          self.lastWorkspaceMtime[jobID] = maxMtime
        }
      }
    }
  }

  @discardableResult
  private func pollRunningJob(
    _ jobs: QueueStore,
    _ app: AX,
    job: Record,
    active: [Record],
    managedRunning: Set<String>,
    sidebarAttentionIDs: Set<String>,
    isAttentionPreemption: Bool,
    allowStallStop: Bool = true,
    extraModels: [String],
    recentWorkerPrompts: [String]
  ) throws -> PollJobResult {
    guard let id = job["id"], let cid = job["conversation"] else {
      return PollJobResult(progressed: false, triggeredStallStop: false, wasStallEligible: false)
    }
    let r = try request(job)
    let pollNow = now
    nextPoll[id] = pollNow + pollIntervalSeconds(activeCount: active.count)
    lastPolledAt[id] = pollNow
    let stallTimeout = Double(r.timeout ?? JobTimeoutPolicy.defaultSeconds(forMode: r.mode))
    let activityStart = lastActivity[id] ?? pollNow
    if lastActivity[id] == nil {
      lastActivity[id] = activityStart
      lastActivityWall[id] = Date().timeIntervalSince1970
    }
    let axIdleSeconds = max(0.0, pollNow - activityStart)
    if r.mode?.lowercased() == "task",
      axIdleSeconds >= WorkspaceMtimeScanner.minProbeIntervalSeconds || lastWorkspaceMtime[id] == nil
    {
      scheduleWorkspaceProbeIfNeeded(
        jobID: id, request: r, isBaseline: lastWorkspaceMtime[id] == nil)
    }
    let stallEval = evaluateTaskStall(
      axIdleSeconds: axIdleSeconds,
      workspaceActivityUptime: lastWorkspaceActivity[id],
      lastAXActivityUptime: activityStart,
      nowUptime: pollNow,
      timeoutSeconds: stallTimeout
    )
    let rawStallCandidate = stallEval.shouldStop
    let stallCandidate = allowStallStop && rawStallCandidate
    do {
      switch try inspectTurn(
        app,
        r,
        cid,
        managedRunningConversations: managedRunning,
        previousFingerprint: lastFingerprint[id],
        stopIfStalled: stallCandidate,
        allowAutoApprove: true,
        extraModels: extraModels,
        recentWorkerPrompts: recentWorkerPrompts
      ) {
      case .complete(let reply):
        clearActiveTracking(for: id)
        taskLimitRequeueCounts.removeValue(forKey: id)
        try jobs.finishReply(
          id, reply, exportTo: r.imageOutputDirectory, videoExportTo: r.videoOutputDirectory,
          from: ["running"])
        recordQueueProgress()
        return PollJobResult(progressed: true, triggeredStallStop: false, wasStallEligible: false)
      case .taskLimitExceeded(let reportedLimit):
        clearActiveTracking(for: id, keepLastPolled: false)
        observedGeminiTaskLimit = min(
          observedGeminiTaskLimit ?? Preferences.maxRunningRange.upperBound,
          max(1, reportedLimit)
        )
        let remainingRunning = max(1, (active.count - 1) + lastExternalRunningCount)
        taskLimitCooldownUntil = now + Self.taskLimitCooldownSeconds
        taskLimitCooldownRunning = remainingRunning
        if r.conversation == nil && !canceled(r) {
          let attempt = (taskLimitRequeueCounts[id] ?? 0) + 1
          if attempt <= Self.maxTaskLimitRequeues, try jobs.requeueAfterTaskLimit(id) {
            taskLimitRequeueCounts[id] = attempt
            log(
              "Gemini 提示并发任务已达上限（\(reportedLimit) 个），任务 \(id.prefix(8)) 已自动回队等待空闲槽位（第 \(attempt)/\(Self.maxTaskLimitRequeues) 次）。"
            )
          } else {
            taskLimitRequeueCounts.removeValue(forKey: id)
            try jobs.finish(
              id, "error", error: "gemini_task_limit_exceeded", onlyFromStates: ["running"])
            log(
              "Gemini 提示并发任务已达上限（\(reportedLimit) 个），任务 \(id.prefix(8)) 已达自动回队上限（\(Self.maxTaskLimitRequeues) 次），标记为失败。"
            )
          }
        } else {
          taskLimitRequeueCounts.removeValue(forKey: id)
          let targetState = canceled(r) ? "canceled" : "error"
          let targetErr = canceled(r) ? nil : "gemini_task_limit_exceeded"
          try jobs.finish(id, targetState, error: targetErr, onlyFromStates: ["running"])
          log(
            "Gemini 提示并发任务已达上限（\(reportedLimit) 个），续接任务 \(id.prefix(8)) 标记为 \(targetState)。"
          )
        }
        recordQueueProgress()
        return PollJobResult(progressed: true, triggeredStallStop: false, wasStallEligible: false)
      case .canceled(let partialText):
        clearActiveTracking(for: id)
        try jobs.finish(
          id, "canceled", answer: partialText, incomplete: partialText != nil,
          onlyFromStates: ["running"])
        recordQueueProgress()
        return PollJobResult(progressed: true, triggeredStallStop: false, wasStallEligible: false)
      case .stalledStopped(let partialText):
        clearActiveTracking(for: id)
        try jobs.finish(
          id, "error", error: "stalled_timeout", answer: partialText,
          incomplete: partialText != nil, onlyFromStates: ["running"])
        recordQueueProgress()
        return PollJobResult(progressed: true, triggeredStallStop: true, wasStallEligible: true)
      case .failed(let err, let unconfirmed, let partialText):
        clearActiveTracking(for: id)
        try jobs.finish(
          id, unconfirmed ? "unconfirmed" : "error", error: err, answer: partialText,
          incomplete: partialText != nil, onlyFromStates: ["running"])
        recordQueueProgress()
        return PollJobResult(progressed: true, triggeredStallStop: false, wasStallEligible: false)
      case .waiting(let fp, _, let pendingInput):
        if let pendingInput {
          awaitingInput[id] = pendingInput
          // Manual-approval cards wait longer before red-flag preemption so they don't starve other jobs.
          attentionCooldown[id] = now + (pendingInput.kind == .question ? 30.0 : 20.0)
        } else {
          awaitingInput.removeValue(forKey: id)
          if isAttentionPreemption || sidebarAttentionIDs.contains(cid) {
            // Short cooldown after auto-approving (fp == nil) so follow-up cards still preempt quickly,
            // slightly longer if the red flag was transient with no actionable card.
            attentionCooldown[id] = now + (fp == nil ? 4.0 : 12.0)
          }
        }
        if let fp, lastFingerprint[id] != fp {
          lastFingerprint[id] = fp
          lastActivity[id] = now
          lastActivityWall[id] = Date().timeIntervalSince1970
          lastWorkspaceActivity.removeValue(forKey: id)
          recordQueueProgress()
          return PollJobResult(progressed: true, triggeredStallStop: false, wasStallEligible: false)
        }
        return PollJobResult(
          progressed: false, triggeredStallStop: false, wasStallEligible: rawStallCandidate)
      }
    } catch let e as Problem {
      if e.message == "gemini_server_error" || e.message == "gemini_session_ended" {
        clearActiveTracking(for: id)
        try jobs.finish(id, "error", error: e.message, onlyFromStates: ["running"])
        recordQueueProgress()
        return PollJobResult(progressed: true, triggeredStallStop: false, wasStallEligible: false)
      } else if [
        "conversation_modified",
        "gemini_failed_turn",
        "stop_unconfirmed",
        "stalled_timeout_stop_unconfirmed",
        "stalled_timeout_check_gemini",
        "response_not_text",
      ].contains(e.message) {
        let isStallStop =
          e.message == "stalled_timeout_stop_unconfirmed"
          || e.message == "stalled_timeout_check_gemini"
        clearActiveTracking(for: id)
        try jobs.finish(id, "unconfirmed", error: e.message, onlyFromStates: ["running"])
        recordQueueProgress()
        return PollJobResult(
          progressed: true, triggeredStallStop: isStallStop, wasStallEligible: rawStallCandidate)
      } else {
        throw e
      }
    }
  }

  private func schedule(
    _ jobs: QueueStore, _ app: AX, _ screen: Screen, _ active: [Record], _ waiting: [Record],
    _ capacity: Int, extraModels: [String], recentWorkerPrompts: [String] = []
  ) throws {
    let activeIDs = Set(active.compactMap { $0["id"] })
    let liveIDs = activeIDs.union(waiting.compactMap { $0["id"] })
    nextPoll = nextPoll.filter { activeIDs.contains($0.key) }
    lastPolledAt = lastPolledAt.filter { activeIDs.contains($0.key) }
    attentionCooldown = attentionCooldown.filter { activeIDs.contains($0.key) }
    lastActivity = lastActivity.filter { activeIDs.contains($0.key) }
    lastActivityWall = lastActivityWall.filter { activeIDs.contains($0.key) }
    lastWorkspaceActivity = lastWorkspaceActivity.filter { activeIDs.contains($0.key) }
    lastWorkspaceMtime = lastWorkspaceMtime.filter { activeIDs.contains($0.key) }
    lastWorkspaceProbeAt = lastWorkspaceProbeAt.filter { activeIDs.contains($0.key) }
    inFlightWorkspaceProbes = inFlightWorkspaceProbes.intersection(activeIDs)
    lastFingerprint = lastFingerprint.filter { activeIDs.contains($0.key) }
    awaitingInput = awaitingInput.filter { activeIDs.contains($0.key) }
    taskLimitRequeueCounts = taskLimitRequeueCounts.filter { liveIDs.contains($0.key) }
    if active.isEmpty { lastPollCursorIndex = -1 }
    let running = try active.map { try request($0) }
    let managedRunning = Set(active.compactMap { $0["conversation"] })
    let hasStop = screen.button("stop_button") != nil
    let leavingManagedRunning = hasStop && managedRunning.contains(screen.current)
    let canLeaveCurrent = canLeaveActiveScreen(
      current: screen.current,
      hasStopButton: hasStop,
      managedRunningConversations: managedRunning
    )
    let sidebarSnap = screen.visibleSidebarSnapshot()
    if !waiting.isEmpty {
      if quotaExhaustionInfo(from: latestUsage) != nil && (now - lastUsageAttempt >= 30.0) {
        attemptAutoUsageRefresh(
          app, mode: "active", intervalSeconds: Int(Self.activeUsageInterval))
      }
      if let quota = quotaExhaustionInfo(from: latestUsage, maxAgeSeconds: 120) {
        var failedCount = 0
        for job in waiting {
          guard let wid = job["id"] else { continue }
          taskLimitRequeueCounts.removeValue(forKey: wid)
          try jobs.finish(wid, "error", error: quota.errorString, onlyFromStates: ["queued"])
          failedCount += 1
        }
        if failedCount > 0 {
          log(
            "检测到 Gemini 额度已耗尽（\(quota.errorString)），已将 \(failedCount) 个排队任务快速标记为失败，避免无限等待。"
          )
        }
        // Keep polling any already-running jobs below so in-flight work finishes cleanly.
      }
    }
    let hardCap = min(capacity, Preferences.maxRunningRange.upperBound)
    let remainingWaiting =
      quotaExhaustionInfo(from: latestUsage, maxAgeSeconds: 120) == nil ? waiting : []
    let shouldScanFullSidebar =
      !remainingWaiting.isEmpty && active.count < hardCap && canLeaveCurrent
    let observedInProgressSidebarIDs =
      shouldScanFullSidebar
      ? screen.allInProgressSidebarConversationIDs().union(sidebarSnap.inProgressIDs)
      : sidebarSnap.inProgressIDs
    let externalCandidates = observedInProgressSidebarIDs.subtracting(managedRunning)
    let terminalWorkerIDs =
      (try? jobs.terminalConversationIDs(matching: externalCandidates)) ?? []
    let gate = evaluateConcurrencyGate(
      managedRunningCount: active.count,
      managedConversationIDs: managedRunning,
      observedActiveSidebarIDs: observedInProgressSidebarIDs,
      terminalWorkerConversationIDs: terminalWorkerIDs,
      configuredCapacity: capacity,
      observedTaskLimit: observedGeminiTaskLimit,
      now: now,
      cooldownUntil: taskLimitCooldownUntil,
      cooldownObservedRunning: taskLimitCooldownRunning
    )
    lastExternalRunningCount = gate.externalRunning
    if !gate.blockedByCooldown && taskLimitCooldownUntil > now {
      taskLimitCooldownUntil = -1e9
      taskLimitCooldownRunning = nil
    }
    var launchComposerWaitError: Problem? = nil
    if gate.allowed && !remainingWaiting.isEmpty && canLeaveCurrent {
      for job in remainingWaiting {
        let r = try request(job)
        if running.contains(where: { overlap($0.workScope, r.workScope) }) { continue }
        if let cid = r.conversation, active.contains(where: { $0["conversation"] == cid }) {
          continue
        }
        do {
          let readyForLaunch = try ensureIdleScreen(
            app, screen, leavingRunning: leavingManagedRunning,
            recentWorkerPrompts: recentWorkerPrompts)
          try require(canDrive(app), "user_interacting")
          try launch(
            jobs, app, readyForLaunch, job, r, leavingRunning: leavingManagedRunning,
            extraModels: extraModels
          )
          return
        } catch let e as Problem
          where WorkerClient.composerWaitStates.contains(e.message) || e.message == "user_interacting"
        {
          // Never starve polling of already-running jobs if launching a queued job hits a composer wait.
          if !active.isEmpty && active.contains(where: { $0["conversation"] == screen.current }) {
            launchComposerWaitError = e
            break
          }
          throw e
        }
      }
    }
    let pollCandidates: [ActivePollCandidate] = active.compactMap { job in
      guard let id = job["id"], let cid = job["conversation"] else { return nil }
      if launchComposerWaitError != nil && cid != screen.current {
        return nil
      }
      return ActivePollCandidate(
        jobID: id,
        conversationID: cid,
        nextPollAt: nextPoll[id] ?? 0,
        lastPolledAt: lastPolledAt[id] ?? 0,
        attentionCooldownUntil: attentionCooldown[id] ?? 0,
        awaitingQuestion: awaitingInput[id]?.kind == .question
      )
    }
    guard
      let selection = selectNextPollJob(
        candidates: pollCandidates,
        now: now,
        sidebarOrder: sidebarSnap.orderedIDs,
        attentionConversations: sidebarSnap.attentionIDs,
        lastCursorIndex: lastPollCursorIndex
      ),
      let job = active.first(where: { $0["id"] == selection.jobID })
    else {
      if let launchComposerWaitError { throw launchComposerWaitError }
      return
    }
    if let nextCursor = selection.nextCursorIndex {
      lastPollCursorIndex = nextCursor
    }
    _ = try pollRunningJob(
      jobs,
      app,
      job: job,
      active: active,
      managedRunning: managedRunning,
      sidebarAttentionIDs: sidebarSnap.attentionIDs,
      isAttentionPreemption: selection.isAttentionPreemption,
      extraModels: extraModels,
      recentWorkerPrompts: recentWorkerPrompts
    )
  }

  private func launch(
    _ jobs: QueueStore, _ app: AX, _ screen: Screen, _ job: Record, _ r: Request,
    leavingRunning: Bool = false, extraModels: [String] = []
  ) throws {
    let previousChanged = Double(job["changed"] ?? job["created"] ?? "")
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
      let dispatched = try dispatchTurn(
        r, app, screen, leavingRunning: leavingRunning,
        extraModels: extraModels, recentWorkerPrompts: knownPrompts
      ) {
        try require(!canceled(r), "canceled_before_send")
        try jobs.exec(
          "UPDATE jobs SET state='sending',changed=? WHERE id=? AND state='starting'",
          [.double(Date().timeIntervalSince1970), .text(id)])
        try require(jobs.changes == 1, "job_changed")
        pressed = true
      }
      let cid = dispatched.conversation
      let actualModelVal: SQLValue =
        dispatched.actualModel.map(SQLValue.text) ?? .null
      try jobs.exec(
        "UPDATE jobs SET state='running',changed=?,conversation=?,actual_model=? WHERE id=?",
        [.double(Date().timeIntervalSince1970), .text(cid), actualModelVal, .text(id)])
      QueueNotify.postQueueChanged()
      let launchNow = now
      nextPoll[id] = launchNow + 3
      lastPolledAt[id] = launchNow
      lastActivity[id] = launchNow
      lastActivityWall[id] = Date().timeIntervalSince1970
      lastWorkspaceActivity.removeValue(forKey: id)
      lastWorkspaceMtime.removeValue(forKey: id)
      lastWorkspaceProbeAt.removeValue(forKey: id)
      lastFingerprint.removeValue(forKey: id)
      scheduleWorkspaceProbeIfNeeded(jobID: id, request: r, isBaseline: true)
      recordQueueProgress()
      let restored = restore(app, cid, screen.current)
      try jobs.exec("UPDATE jobs SET restored=? WHERE id=?", [.bool(restored), .text(id)])
    } catch {
      var code = (error as? Problem)?.message ?? "worker_error"
      if !pressed
        && ["model_quota_disabled", "model_unavailable", "model_not_applied", "send_not_ready", "send_missing"]
          .contains(code)
      {
        if now - lastUsageAttempt >= 20.0 {
          attemptAutoUsageRefresh(
            app, mode: "active", intervalSeconds: Int(Self.activeUsageInterval))
        }
        if let quota = quotaExhaustionInfo(from: latestUsage, maxAgeSeconds: 180) {
          code = quota.errorString
        } else if let banner = (try? Screen(app)).flatMap(detectQuotaExhaustedBanner) {
          code = "quota_exhausted: \(banner)"
        } else if code == "model_quota_disabled" {
          let m = r.model ?? "selected"
          code = "quota_exhausted: model '\(m)' disabled in Gemini (usage limit reached)"
        }
      }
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
    try? FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: WorkerPaths.usage.path)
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
    _ jobs: QueueStore, _ app: AX, _ item: Record, active: [Record], waiting: [Record],
    paused: Bool, limit: Int?, extraModels: [String]
  ) throws {
    guard let id = item["id"], let op = item["op"] else { return }
    do {
      if op == "clear_composer" {
        var expectedDraftHash: String? = nil
        if let rawPayload = item["payload"],
          let payloadData = rawPayload.data(using: .utf8),
          let reqObj = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
        {
          expectedDraftHash = reqObj["expected_draft_sha256"] as? String
        }
        let requirePhysical = (try? Preferences.load().physicalConfirmGate) ?? false
        let report = try clearComposer(
          app,
          expectedDraftHash: expectedDraftHash,
          requirePhysicalConfirm: requirePhysical,
          recentWorkerPrompts: recentWorkerPrompts(jobs)
        )
        recordQueueProgress()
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
          postInfo["model"] =
            modelName(postScreen.selector?.label ?? "", extraModels: extraModels) ?? "unknown"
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
        try jobs.exec(
          "UPDATE maintenance SET done=?,result=?,error=NULL WHERE id=?",
          [.double(Date().timeIntervalSince1970), .text(payload), .text(id)])
        QueueNotify.postQueueChanged()
      } else if op == "refresh_usage" {
        let isBusy = !active.isEmpty || !waiting.isEmpty
        let interval = Int(isBusy ? Self.activeUsageInterval : Self.idleUsageInterval)
        lastUsageAttempt = now
        let usage = try readUsageLimits(app, mode: "manual", intervalSeconds: interval)
        try persistUsage(usage)
        let payload = String(decoding: try JSONEncoder().encode(usage), as: UTF8.self)
        try jobs.exec(
          "UPDATE maintenance SET done=?,result=?,error=NULL WHERE id=?",
          [.double(Date().timeIntervalSince1970), .text(payload), .text(id)])
        QueueNotify.postQueueChanged()
      } else if op == "answer_question" {
        guard let rawPayload = item["payload"],
          let payloadData = rawPayload.data(using: .utf8),
          let reqObj = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
          let targetJobID = reqObj["job_id"] as? String, !targetJobID.isEmpty
        else {
          throw Problem("invalid_answer_question_payload")
        }
        guard let targetRow = try jobs.queryRecords(
          "SELECT state,conversation FROM jobs WHERE id=?", [.text(targetJobID)]
        ).first else {
          throw Problem("job_not_found")
        }
        guard targetRow["state"] == "running",
          let cid = targetRow["conversation"], !cid.isEmpty
        else {
          throw Problem("job_not_running")
        }
        let choice = reqObj["choice"] as? Int
        let text = reqObj["text"] as? String
        let dismiss = (reqObj["dismiss"] as? Bool) == true
        let expectedQuestionHash = reqObj["expected_question_sha256"] as? String
        let managedRunning = Set(active.compactMap { $0["conversation"] })
        let report = try answerInteractiveQuestionCard(
          app,
          jobID: targetJobID,
          cid: cid,
          choice: choice,
          text: text,
          dismiss: dismiss,
          expectedQuestionHash: expectedQuestionHash,
          managedRunningConversations: managedRunning
        )
        if let nextQ = report.next_question {
          awaitingInput[targetJobID] = .question(
            nextQ, options: report.next_options ?? [], allowsCustomAnswer: true)
        } else {
          awaitingInput.removeValue(forKey: targetJobID)
        }
        let answerNow = now
        lastPolledAt[targetJobID] = answerNow
        lastActivity[targetJobID] = answerNow
        lastActivityWall[targetJobID] = Date().timeIntervalSince1970
        lastWorkspaceActivity.removeValue(forKey: targetJobID)
        lastFingerprint.removeValue(forKey: targetJobID)
        nextPoll[targetJobID] = answerNow + 1.5
        let postSnap = WorkerStatus(
          state: paused ? "paused" : (active.isEmpty ? "ready" : "busy"),
          running: active.count,
          waiting: waiting.count,
          limit: limit ?? 1
        )
        writeReadySnapshot(snap: postSnap, baseInfo: lastStatus, active: active)
        let payload = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        try jobs.exec(
          "UPDATE maintenance SET done=?,result=?,error=NULL WHERE id=?",
          [.double(Date().timeIntervalSince1970), .text(payload), .text(id)])
        QueueNotify.postQueueChanged()
      } else {
        throw Problem("unsupported_maintenance_op")
      }
    } catch {
      try jobs.exec(
        "UPDATE maintenance SET done=?,error=? WHERE id=?",
        [
          .double(Date().timeIntervalSince1970),
          .text((error as? Problem)?.message ?? "\(op)_failed"),
          .text(id),
        ])
      QueueNotify.postQueueChanged()
    }
  }

  private func recover(
    _ jobs: QueueStore, _ app: AX, _ job: Record, active: [Record], extraModels: [String] = [],
    recentWorkerPrompts: [String] = []
  ) throws {
    guard let id = job["id"], let cid = job["conversation"] else { return }
    do {
      let allowFollowing = job["state"] == "done"
      let allowSwitch = (job["allow_switch"] ?? "1") != "0"
      let managedRunning = Set(active.compactMap { $0["conversation"] })
      let req = try request(job)
      let inspection = try inspectTurn(
        app,
        req,
        cid,
        currentOnly: !allowSwitch,
        allowFollowingTurns: allowFollowing,
        managedRunningConversations: managedRunning,
        extraModels: extraModels,
        recentWorkerPrompts: recentWorkerPrompts
      )
      switch inspection {
      case .complete(let reply):
        try jobs.finishReply(
          id,
          reply,
          exportTo: req.imageOutputDirectory,
          videoExportTo: req.videoOutputDirectory,
          from: ["done", "unconfirmed"]
        )
        try jobs.exec("DELETE FROM recovery WHERE id=?", [.text(id)])
        QueueNotify.postQueueChanged()
      case .taskLimitExceeded:
        throw Problem("gemini_task_limit_exceeded")
      case .failed(let err, _, _) where err == "quota_exhausted" || err.hasPrefix("quota_exhausted:"):
        throw Problem(err)
      default:
        throw Problem("no_complete_answer")
      }
    } catch {
      try jobs.exec(
        "UPDATE recovery SET error=? WHERE id=?",
        [.text((error as? Problem)?.message ?? "recovery_failed"), .text(id)])
      QueueNotify.postQueueChanged()
    }
  }
}
