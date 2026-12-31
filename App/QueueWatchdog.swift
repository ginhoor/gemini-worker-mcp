import AppKit
import ApplicationServices
import Foundation

// MARK: - Queue Self-Check & Tiered Self-Healing (Watchdog + Reconciler)

enum SelfHealLevel: Int, Comparable, Codable {
  case none = 0
  case l1NonDestructiveUI = 1
  case l2ReconcileAndReconnect = 2
  case l3ControlledRestart = 3
  case l4CircuitBroken = 4

  static func < (lhs: SelfHealLevel, rhs: SelfHealLevel) -> Bool {
    lhs.rawValue < rhs.rawValue
  }

  var label: String {
    switch self {
    case .none: return "healthy"
    case .l1NonDestructiveUI: return "L1_ui_reset"
    case .l2ReconcileAndReconnect: return "L2_reconcile_reconnect"
    case .l3ControlledRestart: return "L3_controlled_restart"
    case .l4CircuitBroken: return "L4_circuit_open"
    }
  }
}

enum QueueInvariantAnomaly: String, Equatable, Codable, Hashable {
  /// Composer reported busy_or_draft/draft_present while text is empty, no attachment, and no active stop button.
  case phantomComposerBlocker = "phantom_composer_blocker"
  /// One or more running jobs have not been polled within expected bounds or exceeded stall timeout without convergence.
  case activeJobStarvation = "active_job_starvation"
  /// Queue has active or queued work yet made zero forward progress for an extended period without a user blocker.
  case queueProgressStalled = "queue_progress_stalled"
  /// Gemini window/UI drifted into an unexpected/unreadable state or unknown model while work is pending.
  case unexpectedUIState = "unexpected_ui_state"
  /// Independent liveness watchdog observed DesktopQueue.shared stalled in a single tick.
  case serialQueueFrozen = "serial_queue_frozen"
}

struct QueueAuditInput: Equatable {
  let state: String
  let paused: Bool
  let activeCount: Int
  let queuedCount: Int
  /// True when every running job is explicitly awaiting user input (question card or manual approval).
  let allActiveAwaitingUser: Bool
  /// True when Gemini composer currently holds a real user draft or attachment (never auto-cleared).
  let hasGenuineUserDraft: Bool
  /// True when user is actively typing/clicking in Gemini.app.
  let userInteracting: Bool
  let boxEmpty: Bool
  let hasAttachment: Bool
  let hasStopButton: Bool
  let modelName: String?
  /// Seconds since the most-starved running job was last polled (0 if no active jobs).
  let maxActivePollStarvationSeconds: Double
  /// Seconds past stall timeout for the most-overdue running job (<= 0 if none overdue).
  let maxActiveOverdueStallSeconds: Double
  let pollIntervalSeconds: Double
  /// Seconds since last queue forward progress (launch, finish, active fingerprint change, or healthy idle).
  let secondsSinceQueueProgress: Double
  /// Seconds continuously spent in an unexpected/unknown UI state while work is pending.
  let secondsInUnexpectedUIState: Double
}

struct QueueWatchdogPolicy: Equatable {
  let activePollStarvationMinSeconds: Double
  let activePollStarvationMultiplier: Double
  let activeOverdueGraceSeconds: Double
  let queueProgressStallSeconds: Double
  let unexpectedUIStateSeconds: Double
  let serialQueueFreezeSeconds: Double
  let l1CooldownSeconds: Double
  let l2CooldownSeconds: Double
  let l3CooldownSeconds: Double
  let l3WindowSeconds: Double
  let l3MaxRestartsPerWindow: Int
  let l1MaxConsecutiveAttempts: Int
  let l2MaxConsecutiveAttempts: Int

  static let `default` = QueueWatchdogPolicy(
    activePollStarvationMinSeconds: 90.0,
    activePollStarvationMultiplier: 3.0,
    activeOverdueGraceSeconds: 120.0,
    queueProgressStallSeconds: 180.0,
    unexpectedUIStateSeconds: 30.0,
    serialQueueFreezeSeconds: 45.0,
    l1CooldownSeconds: 20.0,
    l2CooldownSeconds: 60.0,
    l3CooldownSeconds: 1800.0,
    l3WindowSeconds: 3600.0,
    l3MaxRestartsPerWindow: 2,
    l1MaxConsecutiveAttempts: 2,
    l2MaxConsecutiveAttempts: 2
  )
}

/// Non-recoverable external states that require explicit user/system action rather than self-healing.
let selfHealExternalBlockerStates: Set<String> = [
  "paused",
  "open_gemini",
  "config_error",
  "accessibility_denied",
  "user_interacting",
]

/// Pure invariant audit detecting contradictions or starvation in queue + Gemini UI state.
func detectQueueAnomalies(
  _ input: QueueAuditInput,
  policy: QueueWatchdogPolicy = .default
) -> [QueueInvariantAnomaly] {
  if input.paused { return [] }
  let hasWork = input.activeCount > 0 || input.queuedCount > 0
  var anomalies: [QueueInvariantAnomaly] = []

  // Rule A: Phantom composer blocker — reported busy_or_draft/draft_present despite empty box, no attachment, no Stop.
  if (input.state == "busy_or_draft" || input.state == "draft_present")
    && input.boxEmpty
    && !input.hasAttachment
    && !input.hasStopButton
    && !input.hasGenuineUserDraft
    && !input.userInteracting
  {
    anomalies.append(.phantomComposerBlocker)
  }

  // Rule B: Active running job starvation / overdue stall timeout that failed to converge.
  // Scale starvation threshold with active concurrency so 10-15 concurrent serial polls
  // do not trigger chronic false-positive active_job_starvation storms.
  if input.activeCount > 0 && !input.userInteracting {
    let concurrencyBudget = Double(input.activeCount) * 12.0 + 30.0
    let starvationThreshold = max(
      policy.activePollStarvationMinSeconds,
      policy.activePollStarvationMultiplier * max(1.0, input.pollIntervalSeconds),
      concurrencyBudget
    )
    if input.maxActivePollStarvationSeconds >= starvationThreshold
      || input.maxActiveOverdueStallSeconds >= policy.activeOverdueGraceSeconds
    {
      anomalies.append(.activeJobStarvation)
    }
  }

  // Rule C: Unexpected/unknown UI drift while work is pending and user is idle.
  if hasWork && !input.userInteracting && !input.hasGenuineUserDraft {
    let isUnexpectedState =
      !WorkerClient.normalStates.contains(input.state)
      && !WorkerClient.composerWaitStates.contains(input.state)
      && !selfHealExternalBlockerStates.contains(input.state)
    let isUnknownModel = (input.modelName == "unknown")
    if (isUnexpectedState || isUnknownModel)
      && input.secondsInUnexpectedUIState >= policy.unexpectedUIStateSeconds
    {
      anomalies.append(.unexpectedUIState)
    }
  }

  // Rule D: Queue-level progress stall (work exists, zero forward progress, not blocked by user or awaiting-only jobs).
  let solelyAwaitingUser = input.queuedCount == 0 && input.activeCount > 0 && input.allActiveAwaitingUser
  if hasWork
    && !input.userInteracting
    && !input.hasGenuineUserDraft
    && !solelyAwaitingUser
    && !selfHealExternalBlockerStates.contains(input.state)
    && input.secondsSinceQueueProgress >= policy.queueProgressStallSeconds
  {
    anomalies.append(.queueProgressStalled)
  }

  return anomalies
}

enum SelfHealAction: Equatable {
  case none
  case cooldownWait(nextLevel: SelfHealLevel, retryAfterSeconds: Int)
  case runL1NonDestructiveUI(reason: String)
  case runL2ReconcileAndReconnect(reason: String)
  case runL3ControlledRestart(reason: String)
  case tripL4CircuitBreaker(reason: String)
}

struct SelfHealStatusSnapshot: Equatable {
  let status: String
  let activeAnomalies: [String]
  let l1Attempts: Int
  let l2Attempts: Int
  let l3RestartsInWindow: Int
  let l3MaxRestartsPerWindow: Int
  let circuitOpen: Bool
  let circuitReason: String?
  let lastAction: String?
  let lastActionAt: Double?
  let lastActionSucceeded: Bool?
  let incidentFile: String?

  func toDictionary() -> [String: Any] {
    var out: [String: Any] = [
      "status": status,
      "anomalies": activeAnomalies,
      "l1_attempts": l1Attempts,
      "l2_attempts": l2Attempts,
      "l3_restarts_1h": l3RestartsInWindow,
      "l3_max_restarts_1h": l3MaxRestartsPerWindow,
      "circuit_open": circuitOpen,
    ]
    if let circuitReason { out["circuit_reason"] = circuitReason }
    if let lastAction { out["last_action"] = lastAction }
    if let lastActionAt { out["last_action_at"] = lastActionAt }
    if let lastActionSucceeded { out["last_action_succeeded"] = lastActionSucceeded }
    if let incidentFile { out["incident_file"] = incidentFile }
    return out
  }
}

/// Erlang/OTP-inspired tiered supervisor with bounded restart intensity and automatic recovery reset.
final class SelfHealSupervisor {
  let policy: QueueWatchdogPolicy
  private(set) var l1Attempts: Int = 0
  private(set) var l2Attempts: Int = 0
  private(set) var l3RestartTimestamps: [Double] = []
  private(set) var lastL1At: Double = -1e9
  private(set) var lastL2At: Double = -1e9
  private(set) var lastL3At: Double = -1e9
  private(set) var circuitOpen: Bool = false
  private(set) var circuitReason: String?
  private(set) var lastAction: String?
  private(set) var lastActionWallTime: Double?
  private(set) var lastActionSucceeded: Bool?
  private(set) var incidentFilePath: String?
  private(set) var currentAnomalies: [QueueInvariantAnomaly] = []

  init(policy: QueueWatchdogPolicy = .default) {
    self.policy = policy
  }

  private func pruneRestartWindow(now: Double) {
    l3RestartTimestamps = l3RestartTimestamps.filter { now - $0 < policy.l3WindowSeconds }
  }

  /// Called whenever genuine queue forward progress happens (job launched/completed/progressed or clean idle).
  /// Resets consecutive L1/L2 escalation counters and closes the circuit breaker while retaining the
  /// 1-hour L3 restart-intensity window to prevent restart storms.
  func recordForwardProgress(now: Double) {
    pruneRestartWindow(now: now)
    l1Attempts = 0
    l2Attempts = 0
    currentAnomalies = []
    if circuitOpen {
      circuitOpen = false
      circuitReason = nil
      incidentFilePath = nil
    }
  }

  func evaluate(
    anomalies: [QueueInvariantAnomaly],
    now: Double,
    allowControlledRestart: Bool,
    canSafelyRestartGemini: Bool,
    hasGenuineUserDraft: Bool,
    userInteracting: Bool
  ) -> SelfHealAction {
    pruneRestartWindow(now: now)
    currentAnomalies = anomalies
    guard !anomalies.isEmpty else {
      return .none
    }
    if userInteracting {
      return .none
    }
    let reason = anomalies.map(\.rawValue).joined(separator: ",")
    if circuitOpen {
      return .none
    }

    // Priority 1: Active job starvation favors L2 reconciliation & AX reconnect — EXCEPT when
    // a non-draft UI drift (e.g. ambiguous_selection / phantom composer blocker) is also active
    // and Tier-L1 has remaining budget, because L2 reconciliation requires a readable UI first.
    let hasRecoverableUIAnomaly =
      anomalies.contains(.unexpectedUIState) || anomalies.contains(.phantomComposerBlocker)
    let preferL1ForUI =
      hasRecoverableUIAnomaly && !hasGenuineUserDraft
      && l1Attempts < policy.l1MaxConsecutiveAttempts
    if !preferL1ForUI, anomalies.contains(.activeJobStarvation),
      l2Attempts < policy.l2MaxConsecutiveAttempts
    {
      let sinceL2 = now - lastL2At
      if sinceL2 >= policy.l2CooldownSeconds {
        return .runL2ReconcileAndReconnect(reason: reason)
      }
      return .cooldownWait(
        nextLevel: .l2ReconcileAndReconnect,
        retryAfterSeconds: max(1, Int(ceil(policy.l2CooldownSeconds - sinceL2)))
      )
    }

    // Never perform UI reset or app restart when a genuine user draft is present.
    if hasGenuineUserDraft {
      return .none
    }

    // Tier L1: Non-destructive UI reset (empty-box verified, focus-guarded).
    if l1Attempts < policy.l1MaxConsecutiveAttempts {
      let sinceL1 = now - lastL1At
      if sinceL1 >= policy.l1CooldownSeconds {
        return .runL1NonDestructiveUI(reason: reason)
      }
      return .cooldownWait(
        nextLevel: .l1NonDestructiveUI,
        retryAfterSeconds: max(1, Int(ceil(policy.l1CooldownSeconds - sinceL1)))
      )
    }

    // Tier L2: Full DB-vs-sidebar reconciliation & AX observer reconnect.
    if l2Attempts < policy.l2MaxConsecutiveAttempts {
      let sinceL2 = now - lastL2At
      if sinceL2 >= policy.l2CooldownSeconds {
        return .runL2ReconcileAndReconnect(reason: reason)
      }
      return .cooldownWait(
        nextLevel: .l2ReconcileAndReconnect,
        retryAfterSeconds: max(1, Int(ceil(policy.l2CooldownSeconds - sinceL2)))
      )
    }

    // Tier L3: Controlled graceful restart of Gemini.app with Erlang/OTP restart intensity limit.
    if allowControlledRestart && canSafelyRestartGemini {
      if l3RestartTimestamps.count < policy.l3MaxRestartsPerWindow {
        let sinceL3 = now - lastL3At
        if sinceL3 >= policy.l3CooldownSeconds {
          return .runL3ControlledRestart(reason: reason)
        }
        return .cooldownWait(
          nextLevel: .l3ControlledRestart,
          retryAfterSeconds: max(1, Int(ceil(policy.l3CooldownSeconds - sinceL3)))
        )
      }
      return .tripL4CircuitBreaker(
        reason: "restart_budget_exhausted(\(l3RestartTimestamps.count)/\(policy.l3MaxRestartsPerWindow)h): \(reason)"
      )
    }

    // Tier L4: Circuit breaker open — record redacted incident snapshot and stop blind retry storms.
    let suffix =
      !allowControlledRestart
      ? "l3_disabled"
      : "l3_unsafe_precondition"
    return .tripL4CircuitBreaker(reason: "\(suffix): \(reason)")
  }

  func recordAttempt(
    level: SelfHealLevel,
    now: Double,
    wallTime: Double = Date().timeIntervalSince1970,
    succeeded: Bool,
    reason: String? = nil,
    incidentFile: String? = nil
  ) {
    pruneRestartWindow(now: now)
    lastAction = level.label
    lastActionWallTime = wallTime
    lastActionSucceeded = succeeded
    switch level {
    case .none:
      break
    case .l1NonDestructiveUI:
      l1Attempts += 1
      lastL1At = now
    case .l2ReconcileAndReconnect:
      l2Attempts += 1
      lastL2At = now
    case .l3ControlledRestart:
      lastL3At = now
      l3RestartTimestamps.append(now)
      // Give fresh restarted app a clean L1/L2 allowance once it comes back up.
      l1Attempts = 0
      l2Attempts = 0
    case .l4CircuitBroken:
      circuitOpen = true
      circuitReason = reason
      incidentFilePath = incidentFile
    }
  }

  func snapshot(now: Double) -> SelfHealStatusSnapshot {
    pruneRestartWindow(now: now)
    let status: String
    if circuitOpen {
      status = "circuit_open"
    } else if !currentAnomalies.isEmpty {
      status = "recovering"
    } else {
      status = "healthy"
    }
    return SelfHealStatusSnapshot(
      status: status,
      activeAnomalies: currentAnomalies.map(\.rawValue),
      l1Attempts: l1Attempts,
      l2Attempts: l2Attempts,
      l3RestartsInWindow: l3RestartTimestamps.count,
      l3MaxRestartsPerWindow: policy.l3MaxRestartsPerWindow,
      circuitOpen: circuitOpen,
      circuitReason: circuitReason,
      lastAction: lastAction,
      lastActionAt: lastActionWallTime,
      lastActionSucceeded: lastActionSucceeded,
      incidentFile: incidentFilePath
    )
  }
}

// MARK: - Independent Serial-Queue Liveness Watchdog (systemd WatchdogSec style)

struct SerialQueueLivenessSnapshot: Equatable {
  let stalled: Bool
  let stalledSeconds: Int
  let phase: String
  let stallCount: Int
}

/// Runs on an isolated dispatch queue (never `DesktopQueue.shared`) so it still fires
/// even if an Accessibility IPC call freezes the main serial worker queue.
final class SerialQueueWatchdog {
  private let queue = DispatchQueue(label: "GeminiWorker.watchdog", qos: .utility)
  private var timer: DispatchSourceTimer?
  private let lock = NSLock()
  private let freezeThresholdSeconds: Double
  private let checkIntervalSeconds: Double
  private var tickInProgress = false
  private var tickStartedAt: Double = 0
  private var lastTickCompletedAt: Double = 0
  private var currentPhase: String = "idle"
  private var stalled = false
  private var stalledSeconds = 0
  private var stallCount = 0
  private var lastAlertLoggedAt: Double = -1e9
  private var onFreeze: ((SerialQueueLivenessSnapshot) -> Void)?

  init(
    freezeThresholdSeconds: Double = QueueWatchdogPolicy.default.serialQueueFreezeSeconds,
    checkIntervalSeconds: Double = 15.0
  ) {
    self.freezeThresholdSeconds = freezeThresholdSeconds
    self.checkIntervalSeconds = checkIntervalSeconds
  }

  func start(onFreeze: @escaping (SerialQueueLivenessSnapshot) -> Void) {
    lock.lock()
    self.onFreeze = onFreeze
    lastTickCompletedAt = now
    lock.unlock()

    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(
      deadline: .now() + checkIntervalSeconds,
      repeating: checkIntervalSeconds,
      leeway: .seconds(2)
    )
    t.setEventHandler { [weak self] in
      self?.check(at: now)
    }
    timer = t
    t.resume()
  }

  func stop() {
    timer?.cancel()
    timer = nil
  }

  func markTickStarted(phase: String = "tick", at timestamp: Double = now) {
    lock.lock()
    tickInProgress = true
    tickStartedAt = timestamp
    currentPhase = phase
    lock.unlock()
  }

  func updatePhase(_ phase: String) {
    lock.lock()
    currentPhase = phase
    lock.unlock()
  }

  func markTickFinished(at timestamp: Double = now) {
    lock.lock()
    let wasStalled = stalled
    let prevDuration = stalledSeconds
    let prevPhase = currentPhase
    tickInProgress = false
    lastTickCompletedAt = timestamp
    currentPhase = "idle"
    stalled = false
    stalledSeconds = 0
    lock.unlock()
    if wasStalled {
      log("Watchdog：串行调度队列已从阶段 \(prevPhase) 阻塞（约 \(prevDuration)s）中恢复。")
    }
  }

  @discardableResult
  func check(at timestamp: Double) -> SerialQueueLivenessSnapshot {
    lock.lock()
    var fireCallback: ((SerialQueueLivenessSnapshot) -> Void)?
    if tickInProgress {
      let elapsed = max(0, timestamp - tickStartedAt)
      if elapsed >= freezeThresholdSeconds {
        if !stalled {
          stallCount += 1
        }
        stalled = true
        stalledSeconds = Int(elapsed)
        if timestamp - lastAlertLoggedAt >= 60.0 {
          lastAlertLoggedAt = timestamp
          fireCallback = onFreeze
        }
      }
    }
    let snap = SerialQueueLivenessSnapshot(
      stalled: stalled,
      stalledSeconds: stalledSeconds,
      phase: currentPhase,
      stallCount: stallCount
    )
    lock.unlock()
    fireCallback?(snap)
    return snap
  }

  func snapshot() -> SerialQueueLivenessSnapshot {
    lock.lock()
    defer { lock.unlock() }
    return SerialQueueLivenessSnapshot(
      stalled: stalled,
      stalledSeconds: stalledSeconds,
      phase: currentPhase,
      stallCount: stallCount
    )
  }
}

// MARK: - Redacted Incident Snapshot Writer (Zero Raw User Content)

enum SelfHealIncidentRecorder {
  @discardableResult
  static func writeIncident(
    to file: URL = WorkerPaths.selfHealIncident,
    reason: String,
    workerState: String,
    runningCount: Int,
    queuedCount: Int,
    anomalies: [String],
    selfHeal: [String: Any],
    liveness: SerialQueueLivenessSnapshot? = nil,
    appAX: AX? = nil
  ) -> String? {
    var payload: [String: Any] = [
      "recorded_at": Date().timeIntervalSince1970,
      "app_version": resolvedAppVersion,
      "reason": reason,
      "worker_state": workerState,
      "running": runningCount,
      "queued": queuedCount,
      "anomalies": anomalies,
      "self_heal": selfHeal,
    ]
    if let liveness {
      payload["liveness"] = [
        "stalled": liveness.stalled,
        "stalled_s": liveness.stalledSeconds,
        "phase": liveness.phase,
        "stall_count": liveness.stallCount,
      ]
    }
    if let appAX {
      let allWindows = (ax(appAX, "AXWindows") as? [AX]) ?? []
      let mainWindows = geminiMainWindows(appAX)
      payload["window_count"] = allWindows.count
      payload["main_window_count"] = mainWindows.count
      var axSummaries: [[String: Any]] = []
      for w in mainWindows.prefix(2) {
        var budget = 80
        axSummaries.append(
          WorkerDoctor.redactedAXNodeSummary(w, depth: 0, maxDepth: 4, budget: &budget))
      }
      payload["redacted_ax_windows"] = axSummaries
    }
    guard
      let raw = try? JSONSerialization.data(
        withJSONObject: payload, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { return nil }
    var bytes = raw
    bytes.append(0x0A)
    do {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try bytes.write(to: file, options: .atomic)
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: file.path)
      return file.path
    } catch {
      return nil
    }
  }

  static func readIncident(from file: URL = WorkerPaths.selfHealIncident) -> [String: Any]? {
    guard let data = try? Data(contentsOf: file),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return obj
  }

  static func clearIncident(at file: URL = WorkerPaths.selfHealIncident) {
    try? FileManager.default.removeItem(at: file)
  }
}

// MARK: - Job Timeout Policy, Starvation Audit, Workspace Liveness & L2 Stall Throttling

enum JobTimeoutPolicy {
  static let defaultChatSeconds: Int = 600
  static let defaultTaskSeconds: Int = 900
  static let validRange: ClosedRange<Int> = 30...3600

  static func defaultSeconds(forMode mode: String?) -> Int {
    let normalized = mode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized == "task" ? defaultTaskSeconds : defaultChatSeconds
  }
}

struct ActiveJobAuditRecord: Equatable {
  let id: String
  let changedWallTime: Double?
  let timeoutSeconds: Double
}

struct ActiveJobStarvationMetrics: Equatable {
  let maxPollStarvationSeconds: Double
  let maxOverdueStallSeconds: Double
  let allActiveOverdue: Bool
}

struct TaskStallEvaluation: Equatable {
  let effectiveIdleSeconds: Double
  let shouldStop: Bool
  let extendedByWorkspace: Bool
  let hitWorkspaceHardCap: Bool
  /// Overdue seconds past the active stall deadline (<= 0 when not yet overdue).
  let overdueSeconds: Double
}

/// Evaluates inactivity stall for a running job, optionally factoring in recent bounded
/// workspace mtime activity (for `mode == "task"` jobs with a structured `project` directory).
/// Workspace mtime can keep a job alive past a single `timeoutSeconds` window when Gemini's
/// folded task AX tail is static, while enforcing a strict hard cap
/// (`effectiveTimeout + min(effectiveTimeout, maxWorkspaceExtensionCapSeconds)`) since the
/// last AX progress so runaway temp-file loops can never extend a job forever.
func evaluateTaskStall(
  axIdleSeconds: Double,
  workspaceActivityUptime: Double?,
  lastAXActivityUptime: Double,
  nowUptime: Double,
  timeoutSeconds: Double,
  maxWorkspaceExtensionCapSeconds: Double = 900.0
) -> TaskStallEvaluation {
  let effectiveTimeout = max(30.0, timeoutSeconds)
  let clampedAXIdle = max(0.0, axIdleSeconds)
  guard let wsAt = workspaceActivityUptime, wsAt > lastAXActivityUptime else {
    let stop = shouldStopForStall(
      idleSeconds: clampedAXIdle, timeoutSeconds: effectiveTimeout, progressed: false)
    return TaskStallEvaluation(
      effectiveIdleSeconds: clampedAXIdle,
      shouldStop: stop,
      extendedByWorkspace: false,
      hitWorkspaceHardCap: false,
      overdueSeconds: clampedAXIdle - effectiveTimeout
    )
  }
  let maxExtension = min(effectiveTimeout, max(30.0, maxWorkspaceExtensionCapSeconds))
  let hardNoAXCap = effectiveTimeout + maxExtension
  if clampedAXIdle >= hardNoAXCap {
    return TaskStallEvaluation(
      effectiveIdleSeconds: clampedAXIdle,
      shouldStop: true,
      extendedByWorkspace: false,
      hitWorkspaceHardCap: true,
      overdueSeconds: clampedAXIdle - hardNoAXCap
    )
  }
  let wsIdle = max(0.0, nowUptime - wsAt)
  let effectiveIdle = min(clampedAXIdle, wsIdle)
  let stop = shouldStopForStall(
    idleSeconds: effectiveIdle, timeoutSeconds: effectiveTimeout, progressed: false)
  let extended = !stop && clampedAXIdle >= effectiveTimeout
  return TaskStallEvaluation(
    effectiveIdleSeconds: effectiveIdle,
    shouldStop: stop,
    extendedByWorkspace: extended,
    hitWorkspaceHardCap: false,
    overdueSeconds: effectiveIdle - effectiveTimeout
  )
}

/// Computes poll-starvation and stall-overdue metrics for active running jobs.
/// When `lastPolledAt[id]` is missing (e.g., defensive fallback for a newly launched job or a
/// running job restored from `queue.sqlite` across a daemon restart), falls back to the newest
/// of `daemonStartedAt`, `lastActivity[id]`, and the job's `changed` timestamp projected onto
/// the monotonic uptime clock — ensuring newly launched jobs never inherit a stale multi-hour
/// `daemonStartedAt` while genuinely unpolled restored jobs still trip starvation once the
/// post-restart threshold elapses.
func computeActiveJobStarvationMetrics(
  active: [ActiveJobAuditRecord],
  lastPolledAt: [String: Double],
  lastActivity: [String: Double],
  lastWorkspaceActivity: [String: Double] = [:],
  daemonStartedAt: Double,
  nowUptime: Double,
  nowWallTime: Double,
  overdueGraceSeconds: Double
) -> ActiveJobStarvationMetrics {
  var maxPollStarvation = 0.0
  var maxOverdueStall = 0.0
  var allActiveOverdue = !active.isEmpty

  for job in active {
    let changedUptime: Double? = job.changedWallTime.map { changedWall in
      let age = max(0.0, nowWallTime - changedWall)
      return min(nowUptime, nowUptime - age)
    }
    let fallbackPollBaseline =
      [daemonStartedAt, lastActivity[job.id], changedUptime]
      .compactMap { $0 }
      .max() ?? daemonStartedAt
    let effectiveLastPolled = lastPolledAt[job.id] ?? fallbackPollBaseline
    maxPollStarvation = max(maxPollStarvation, max(0.0, nowUptime - effectiveLastPolled))

    let fallbackActivityBaseline = max(daemonStartedAt, changedUptime ?? daemonStartedAt)
    let effectiveLastActivity = lastActivity[job.id] ?? fallbackActivityBaseline
    let stallEval = evaluateTaskStall(
      axIdleSeconds: max(0.0, nowUptime - effectiveLastActivity),
      workspaceActivityUptime: lastWorkspaceActivity[job.id],
      lastAXActivityUptime: effectiveLastActivity,
      nowUptime: nowUptime,
      timeoutSeconds: job.timeoutSeconds
    )
    if stallEval.overdueSeconds > maxOverdueStall {
      maxOverdueStall = stallEval.overdueSeconds
    }
    if stallEval.overdueSeconds < overdueGraceSeconds {
      allActiveOverdue = false
    }
  }

  return ActiveJobStarvationMetrics(
    maxPollStarvationSeconds: maxPollStarvation,
    maxOverdueStallSeconds: maxOverdueStall,
    allActiveOverdue: allActiveOverdue
  )
}

struct WorkspaceMtimeScanResult: Equatable {
  let maxMtime: Double?
  let scannedEntries: Int
  let truncated: Bool
}

enum WorkspaceMtimeScanner {
  static let ignoredNames: Set<String> = [
    ".git",
    "node_modules",
    ".build",
    "DerivedData",
    ".venv",
    ".DS_Store",
  ]
  static let defaultMaxDepth: Int = 4
  static let defaultMaxEntries: Int = 1000
  static let defaultMaxDurationSeconds: Double = 0.05
  static let minProbeIntervalSeconds: Double = 30.0

  static func isEligibleProjectDirectory(_ path: String) -> Bool {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != "/" else { return false }
    let resolved = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().path
    let homeResolved =
      FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
    guard resolved != "/", resolved != homeResolved else { return false }
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir) && isDir.boolValue
  }

  /// Performs a strictly bounded, non-symlink-following BFS scan of `rootPath` to find the
  /// newest modification timestamp among non-ignored files and subdirectories.
  /// Always intended to run off `DesktopQueue.shared` (e.g. on a background utility queue).
  static func scanMaxMtime(
    at rootPath: String,
    maxDepth: Int = defaultMaxDepth,
    maxEntries: Int = defaultMaxEntries,
    maxDurationSeconds: Double = defaultMaxDurationSeconds,
    nowWallTime: Double = Date().timeIntervalSince1970
  ) -> WorkspaceMtimeScanResult {
    guard isEligibleProjectDirectory(rootPath), maxDepth >= 1, maxEntries >= 1 else {
      return WorkspaceMtimeScanResult(maxMtime: nil, scannedEntries: 0, truncated: false)
    }
    let fm = FileManager.default
    let rootURL = URL(fileURLWithPath: rootPath).resolvingSymlinksInPath()
    let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
    let startUptime = now
    let maxAcceptableWall = nowWallTime + 5.0

    var queue: [(url: URL, depth: Int)] = [(rootURL, 0)]
    var head = 0
    var scanned = 0
    var truncated = false
    var maxMtime: Double? = nil

    while head < queue.count {
      if now - startUptime >= maxDurationSeconds {
        truncated = true
        break
      }
      let current = queue[head]
      head += 1
      guard current.depth < maxDepth else { continue }
      guard
        let children = try? fm.contentsOfDirectory(
          at: current.url,
          includingPropertiesForKeys: keys,
          options: [.skipsPackageDescendants]
        )
      else { continue }

      for child in children {
        if scanned >= maxEntries {
          truncated = true
          break
        }
        if scanned > 0 && (scanned % 64) == 0 && (now - startUptime >= maxDurationSeconds) {
          truncated = true
          break
        }
        let name = child.lastPathComponent
        if ignoredNames.contains(name) { continue }
        scanned += 1

        guard
          let values = try? child.resourceValues(forKeys: Set(keys))
        else { continue }
        if values.isSymbolicLink == true { continue }

        if let modDate = values.contentModificationDate {
          let ts = modDate.timeIntervalSince1970
          if ts <= maxAcceptableWall {
            if let prev = maxMtime {
              if ts > prev { maxMtime = ts }
            } else {
              maxMtime = ts
            }
          }
        }
        if values.isDirectory == true && current.depth + 1 < maxDepth {
          queue.append((child, current.depth + 1))
        }
      }
      if truncated { break }
    }

    return WorkspaceMtimeScanResult(
      maxMtime: maxMtime,
      scannedEntries: scanned,
      truncated: truncated
    )
  }
}

struct L2ReconcilePollOutcome: Equatable {
  let inspected: Bool
  let triggeredStallStop: Bool
  let wasStallEligible: Bool
}

struct L2ReconcileSummary: Equatable {
  let inspectedCount: Int
  let stallStopsTriggered: Int
  let deferredStallCandidates: Int
}

/// Runs bounded L2 reconciliation over up to `maxCandidates` starved jobs while allowing
/// at most `maxStallStopsPerTick` (default 1) `stalled_timeout` stops in a single L2 tick.
/// Remaining candidates are still inspected for completion/progress/approvals with
/// `allowStallStop = false` so overdue peers are re-verified on subsequent normal poll ticks
/// instead of being cascade-stopped in one burst.
func runBoundedL2Reconcile<Candidate>(
  candidates: [Candidate],
  maxCandidates: Int = 3,
  maxStallStopsPerTick: Int = 1,
  poll: (_ candidate: Candidate, _ allowStallStop: Bool) -> L2ReconcilePollOutcome
) -> L2ReconcileSummary {
  let candidateLimit = max(0, maxCandidates)
  let stopLimit = max(0, maxStallStopsPerTick)
  var inspectedCount = 0
  var stallStopsTriggered = 0
  var deferredStallCandidates = 0

  for candidate in candidates.prefix(candidateLimit) {
    let allowStallStop = stallStopsTriggered < stopLimit
    let outcome = poll(candidate, allowStallStop)
    if outcome.inspected {
      inspectedCount += 1
    }
    if outcome.triggeredStallStop {
      stallStopsTriggered += 1
    } else if !allowStallStop && outcome.wasStallEligible {
      deferredStallCandidates += 1
    }
  }

  return L2ReconcileSummary(
    inspectedCount: inspectedCount,
    stallStopsTriggered: stallStopsTriggered,
    deferredStallCandidates: deferredStallCandidates
  )
}
