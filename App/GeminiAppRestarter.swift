import AppKit
import Darwin
import Foundation

/// Kernel process start timestamp (`pbi_start_tvsec` / `pbi_start_tvusec`) used to detect PID reuse.
struct ProcessStartToken: Equatable, Hashable {
  let sec: UInt64
  let usec: UInt64
}

/// Snapshot of a process's BSD status and start timestamp from `proc_pidinfo(PROC_PIDTBSDINFO)`.
struct ProcessBSDStatus: Equatable {
  let status: UInt32
  let startToken: ProcessStartToken

  var isZombie: Bool { status == UInt32(SZOMB) }
}

func queryProcessBSDStatus(pid: pid_t) -> ProcessBSDStatus? {
  guard pid > 0 else { return nil }
  var info = proc_bsdinfo()
  let size = Int32(MemoryLayout<proc_bsdinfo>.size)
  let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
  guard rc == size else { return nil }
  return ProcessBSDStatus(
    status: info.pbi_status,
    startToken: ProcessStartToken(sec: info.pbi_start_tvsec, usec: info.pbi_start_tvusec)
  )
}

/// Snapshot of a running Gemini.app instance observed via AppKit/LaunchServices + BSD proc info.
struct GeminiRunningInstance: Equatable {
  let pid: pid_t
  let isTerminated: Bool
  let startToken: ProcessStartToken?

  init(pid: pid_t, isTerminated: Bool, startToken: ProcessStartToken? = nil) {
    self.pid = pid
    self.isTerminated = isTerminated
    self.startToken = startToken
  }
}

/// Outcome of a single non-activating background launch invocation (`/usr/bin/open -g -b`).
struct GeminiLaunchOutcome: Equatable {
  let succeeded: Bool
  let exitCode: Int32
  let detail: String?
}

/// Runs a subprocess with a hard wall-clock timeout and concurrent bounded stdout/stderr draining
/// so >64 KB pipe output can never deadlock `waitUntilExit()` and a hung child cannot freeze a
/// serial dispatch queue.
func runBoundedSubprocess(
  executableURL: URL,
  arguments: [String],
  timeoutSeconds: Double,
  maxCaptureBytes: Int = 8192
) -> GeminiLaunchOutcome {
  let proc = Process()
  proc.executableURL = executableURL
  proc.arguments = arguments
  let outPipe = Pipe()
  let errPipe = Pipe()
  proc.standardOutput = outPipe
  proc.standardError = errPipe

  let bufferLock = NSLock()
  var outData = Data()
  var errData = Data()

  func appendBounded(_ dst: inout Data, chunk: Data) {
    guard !chunk.isEmpty, dst.count < maxCaptureBytes else { return }
    let remaining = maxCaptureBytes - dst.count
    dst.append(chunk.prefix(remaining))
  }

  let outReader = outPipe.fileHandleForReading
  let errReader = errPipe.fileHandleForReading
  outReader.readabilityHandler = { handle in
    let chunk = handle.availableData
    if chunk.isEmpty {
      handle.readabilityHandler = nil
      return
    }
    bufferLock.lock()
    appendBounded(&outData, chunk: chunk)
    bufferLock.unlock()
  }
  errReader.readabilityHandler = { handle in
    let chunk = handle.availableData
    if chunk.isEmpty {
      handle.readabilityHandler = nil
      return
    }
    bufferLock.lock()
    appendBounded(&errData, chunk: chunk)
    bufferLock.unlock()
  }

  let done = DispatchSemaphore(value: 0)
  proc.terminationHandler = { _ in
    done.signal()
  }

  defer {
    outReader.readabilityHandler = nil
    errReader.readabilityHandler = nil
    try? outReader.close()
    try? errReader.close()
    try? outPipe.fileHandleForWriting.close()
    try? errPipe.fileHandleForWriting.close()
  }

  do {
    try proc.run()
  } catch {
    return GeminiLaunchOutcome(
      succeeded: false,
      exitCode: -1,
      detail: error.localizedDescription
    )
  }

  // Close parent's write ends immediately after launch so EOF propagates cleanly on child exit.
  try? outPipe.fileHandleForWriting.close()
  try? errPipe.fileHandleForWriting.close()

  let effectiveTimeout = max(0.05, timeoutSeconds)
  let waited = done.wait(timeout: .now() + effectiveTimeout)
  var timedOut = false
  if waited == .timedOut {
    timedOut = true
    if proc.isRunning {
      proc.terminate()
      if done.wait(timeout: .now() + 0.3) == .timedOut, proc.isRunning {
        _ = Darwin.kill(proc.processIdentifier, SIGKILL)
        _ = done.wait(timeout: .now() + 0.2)
      }
    }
  }

  // Drain any remaining buffered bytes after child exit (non-blocking once write ends are closed).
  outReader.readabilityHandler = nil
  errReader.readabilityHandler = nil
  if !timedOut {
    let tailOut = outReader.availableData
    let tailErr = errReader.availableData
    bufferLock.lock()
    appendBounded(&outData, chunk: tailOut)
    appendBounded(&errData, chunk: tailErr)
    bufferLock.unlock()
  }

  bufferLock.lock()
  let errText =
    String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  let outText =
    String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  bufferLock.unlock()
  let combined = [errText, outText].filter { !$0.isEmpty }.joined(separator: " | ")

  if timedOut {
    let base = "command timed out after \(String(format: "%.1fs", effectiveTimeout))"
    return GeminiLaunchOutcome(
      succeeded: false,
      exitCode: -2,
      detail: combined.isEmpty ? base : "\(base): \(combined)"
    )
  }

  return GeminiLaunchOutcome(
    succeeded: proc.terminationStatus == 0,
    exitCode: proc.terminationStatus,
    detail: combined.isEmpty ? nil : combined
  )
}

/// Dependency seam for deterministic unit testing of Gemini.app graceful restart & relaunch.
protocol GeminiRestartDriver {
  func runningInstances() -> [GeminiRunningInstance]
  func isProcessAlive(pid: pid_t, expectedStart: ProcessStartToken?) -> Bool
  func terminateGracefully(pid: pid_t, expectedStart: ProcessStartToken?) -> Bool
  func forceTerminate(pid: pid_t, expectedStart: ProcessStartToken?) -> Bool
  func refreshFocusGuard()
  func launchInBackground(timeoutSeconds: Double) -> GeminiLaunchOutcome
  func restoreFocusIfNeeded() -> Bool
  func currentUptime() -> Double
  func sleep(_ seconds: Double)
}

struct GeminiRestartConfig: Equatable {
  let gracefulExitTimeout: Double
  let forceTerminateOnTimeout: Bool
  let forceExitTimeout: Double
  let postExitSettleSeconds: Double
  let maxLaunchAttempts: Int
  let launchCommandTimeout: Double
  let launchConfirmTimeout: Double
  let postLaunchSettleSeconds: Double
  let retryBackoffSeconds: [Double]
  let pollInterval: Double
  /// Hard wall-clock ceiling for a single synchronous `restart()` call so `tick()` always retains
  /// >= 15s headroom below `SerialQueueWatchdog`'s 45s freeze threshold.
  let overallBudgetSeconds: Double

  static let `default` = GeminiRestartConfig(
    gracefulExitTimeout: 15.0,
    forceTerminateOnTimeout: true,
    forceExitTimeout: 4.0,
    postExitSettleSeconds: 0.8,
    maxLaunchAttempts: 3,
    launchCommandTimeout: 5.0,
    launchConfirmTimeout: 5.0,
    postLaunchSettleSeconds: 0.6,
    retryBackoffSeconds: [1.0, 2.0],
    pollInterval: 0.25,
    overallBudgetSeconds: 30.0
  )

  func backoff(forFailedAttempt attempt: Int) -> Double {
    guard !retryBackoffSeconds.isEmpty else { return 0 }
    let idx = max(0, min(attempt - 1, retryBackoffSeconds.count - 1))
    return max(0, retryBackoffSeconds[idx])
  }
}

enum GeminiRestartPhase: String, Equatable {
  case succeeded = "succeeded"
  case notRunning = "not_running"
  case terminateRequestFailed = "terminate_request_failed"
  case exitTimeout = "exit_timeout"
  case relaunchExhausted = "relaunch_exhausted"
}

struct GeminiRestartResult: Equatable {
  let succeeded: Bool
  let phase: GeminiRestartPhase
  let oldPID: pid_t?
  let newPID: pid_t?
  let oldProcessExited: Bool
  let usedForceTerminate: Bool
  let exitDurationSeconds: Double
  let totalDurationSeconds: Double
  let launchAttempts: Int
  let lastError: String?

  var logSummary: String {
    let exitStr = String(format: "%.1fs", exitDurationSeconds)
    let totalStr = String(format: "%.1fs", totalDurationSeconds)
    if succeeded {
      return
        "Gemini.app 后台重启成功：oldPID=\(oldPID.map(String.init) ?? "none") → newPID=\(newPID.map(String.init) ?? "unknown")（退出耗时 \(exitStr)，强制终止=\(usedForceTerminate ? "是" : "否")，拉起尝试 \(launchAttempts) 次，总耗时 \(totalStr)）。"
    }
    let detail = lastError ?? "unknown"
    return
      "Gemini.app 后台重启失败（阶段=\(phase.rawValue)，oldPID=\(oldPID.map(String.init) ?? "none")，oldPID已退出=\(oldProcessExited)，强制终止=\(usedForceTerminate ? "是" : "否")，退出耗时 \(exitStr)，拉起尝试 \(launchAttempts) 次，总耗时 \(totalStr)，错误=\(detail)）。"
  }
}

/// Deterministic state machine for terminating an idle background Gemini.app instance,
/// verifying OS-level PID exit (zombie & PID-reuse safe), waiting for LaunchServices unregister
/// settle, and relaunching in the background without stealing focus, with new-PID liveness
/// verification, bounded retries, and an overall wall-clock budget.
struct GeminiAppRestarter {
  let driver: GeminiRestartDriver
  let config: GeminiRestartConfig

  init(driver: GeminiRestartDriver, config: GeminiRestartConfig = .default) {
    self.driver = driver
    self.config = config
  }

  func restart() -> GeminiRestartResult {
    let startedAt = driver.currentUptime()
    let overallDeadline =
      config.overallBudgetSeconds > 0 ? startedAt + config.overallBudgetSeconds : Double.infinity
    defer { _ = driver.restoreFocusIfNeeded() }

    let initialInstances = driver.runningInstances().filter {
      !$0.isTerminated && driver.isProcessAlive(pid: $0.pid, expectedStart: $0.startToken)
    }
    guard let primary = initialInstances.first else {
      return GeminiRestartResult(
        succeeded: false,
        phase: .notRunning,
        oldPID: nil,
        newPID: nil,
        oldProcessExited: false,
        usedForceTerminate: false,
        exitDurationSeconds: 0,
        totalDurationSeconds: max(0, driver.currentUptime() - startedAt),
        launchAttempts: 0,
        lastError: "Gemini.app is not running"
      )
    }

    let oldPID = primary.pid
    var oldTargets: [(pid: pid_t, startToken: ProcessStartToken?)] = []
    var seenPIDs = Set<pid_t>()
    for inst in initialInstances where !seenPIDs.contains(inst.pid) {
      seenPIDs.insert(inst.pid)
      oldTargets.append((pid: inst.pid, startToken: inst.startToken))
    }
    let exitStartedAt = driver.currentUptime()

    // Phase 1: Send graceful terminate to every live Gemini.app instance.
    var terminateRequestedAny = false
    for target in oldTargets {
      if driver.terminateGracefully(pid: target.pid, expectedStart: target.startToken) {
        terminateRequestedAny = true
      }
    }

    var usedForce = false
    if !terminateRequestedAny && anyTargetAlive(oldTargets) {
      if config.forceTerminateOnTimeout {
        usedForce = true
        for target in oldTargets
        where driver.isProcessAlive(pid: target.pid, expectedStart: target.startToken) {
          _ = driver.forceTerminate(pid: target.pid, expectedStart: target.startToken)
        }
        let exitedAfterForce = waitUntilAllExited(oldTargets, timeout: config.forceExitTimeout)
        let exitElapsed = max(0, driver.currentUptime() - exitStartedAt)
        if !exitedAfterForce {
          return GeminiRestartResult(
            succeeded: false,
            phase: .terminateRequestFailed,
            oldPID: oldPID,
            newPID: nil,
            oldProcessExited: false,
            usedForceTerminate: true,
            exitDurationSeconds: exitElapsed,
            totalDurationSeconds: max(0, driver.currentUptime() - startedAt),
            launchAttempts: 0,
            lastError: "terminate() failed and forceTerminate() did not exit oldPID=\(oldPID)"
          )
        }
      } else {
        return GeminiRestartResult(
          succeeded: false,
          phase: .terminateRequestFailed,
          oldPID: oldPID,
          newPID: nil,
          oldProcessExited: false,
          usedForceTerminate: false,
          exitDurationSeconds: max(0, driver.currentUptime() - exitStartedAt),
          totalDurationSeconds: max(0, driver.currentUptime() - startedAt),
          launchAttempts: 0,
          lastError: "terminate() returned false for oldPID=\(oldPID)"
        )
      }
    } else {
      // Phase 2: Wait for OS-level exit of all old PIDs (zombie & PID-reuse safe).
      var allExited = waitUntilAllExited(oldTargets, timeout: config.gracefulExitTimeout)
      if !allExited && config.forceTerminateOnTimeout {
        usedForce = true
        for target in oldTargets
        where driver.isProcessAlive(pid: target.pid, expectedStart: target.startToken) {
          _ = driver.forceTerminate(pid: target.pid, expectedStart: target.startToken)
        }
        allExited = waitUntilAllExited(oldTargets, timeout: config.forceExitTimeout)
      }
      let exitElapsed = max(0, driver.currentUptime() - exitStartedAt)
      if !allExited {
        return GeminiRestartResult(
          succeeded: false,
          phase: .exitTimeout,
          oldPID: oldPID,
          newPID: nil,
          oldProcessExited: false,
          usedForceTerminate: usedForce,
          exitDurationSeconds: exitElapsed,
          totalDurationSeconds: max(0, driver.currentUptime() - startedAt),
          launchAttempts: 0,
          lastError:
            "oldPID=\(oldPID) still alive after \(String(format: "%.1fs", exitElapsed)) (forceTerminate=\(usedForce))"
        )
      }
    }

    let exitElapsed = max(0, driver.currentUptime() - exitStartedAt)

    // Phase 3: Brief settle so LaunchServices finishes unregistering the exited process.
    if config.postExitSettleSeconds > 0 {
      driver.sleep(config.postExitSettleSeconds)
    }

    // Phase 4: Background relaunch with fresh focus guard, new-PID liveness verification,
    // bounded retries, and wall-clock budget enforcement.
    return performRelaunchAttempts(
      oldPID: oldPID,
      excludingPIDs: seenPIDs,
      startedAt: startedAt,
      overallDeadline: overallDeadline,
      exitDurationSeconds: exitElapsed,
      usedForceTerminate: usedForce,
      maxAttempts: max(1, config.maxLaunchAttempts)
    )
  }

  /// Attempts a bounded background relaunch when Gemini.app is already exited (e.g. follow-up
  /// recovery after a transient LaunchServices failure during restart).
  func relaunchOnly(excludingPIDs: Set<pid_t>, maxAttempts: Int = 1) -> GeminiRestartResult {
    let startedAt = driver.currentUptime()
    let overallDeadline =
      config.overallBudgetSeconds > 0 ? startedAt + config.overallBudgetSeconds : Double.infinity
    defer { _ = driver.restoreFocusIfNeeded() }
    return performRelaunchAttempts(
      oldPID: excludingPIDs.first,
      excludingPIDs: excludingPIDs,
      startedAt: startedAt,
      overallDeadline: overallDeadline,
      exitDurationSeconds: 0,
      usedForceTerminate: false,
      maxAttempts: max(1, maxAttempts)
    )
  }

  private func anyTargetAlive(_ targets: [(pid: pid_t, startToken: ProcessStartToken?)]) -> Bool {
    targets.contains { driver.isProcessAlive(pid: $0.pid, expectedStart: $0.startToken) }
  }

  private func waitUntilAllExited(
    _ targets: [(pid: pid_t, startToken: ProcessStartToken?)],
    timeout: Double
  ) -> Bool {
    if !anyTargetAlive(targets) { return true }
    let deadline = driver.currentUptime() + max(0, timeout)
    while driver.currentUptime() < deadline {
      driver.sleep(config.pollInterval)
      if !anyTargetAlive(targets) { return true }
    }
    return !anyTargetAlive(targets)
  }

  private func findLiveNewInstance(excludingPIDs: Set<pid_t>) -> GeminiRunningInstance? {
    for inst in driver.runningInstances() {
      if excludingPIDs.contains(inst.pid) { continue }
      if !inst.isTerminated && driver.isProcessAlive(pid: inst.pid, expectedStart: inst.startToken)
      {
        return inst
      }
    }
    return nil
  }

  private func confirmInstanceRemainsAlive(_ inst: GeminiRunningInstance) -> Bool {
    if config.postLaunchSettleSeconds > 0 {
      driver.sleep(config.postLaunchSettleSeconds)
    }
    _ = driver.restoreFocusIfNeeded()
    guard driver.isProcessAlive(pid: inst.pid, expectedStart: inst.startToken) else {
      return false
    }
    // Require the new PID to remain present and non-terminated in AppKit/LaunchServices.
    return driver.runningInstances().contains { current in
      current.pid == inst.pid
        && !current.isTerminated
        && (inst.startToken == nil || current.startToken == nil
          || current.startToken == inst.startToken)
    }
  }

  private func performRelaunchAttempts(
    oldPID: pid_t?,
    excludingPIDs: Set<pid_t>,
    startedAt: Double,
    overallDeadline: Double,
    exitDurationSeconds: Double,
    usedForceTerminate: Bool,
    maxAttempts: Int
  ) -> GeminiRestartResult {
    var lastError: String?
    var attemptsUsed = 0

    for attempt in 1...maxAttempts {
      // Refresh focus guard right before checking/launching so user activity during exit wait
      // never causes stale focus restoration.
      driver.refreshFocusGuard()

      // Before invoking `open`, check if a fresh live instance is already up.
      if let alreadyUp = findLiveNewInstance(excludingPIDs: excludingPIDs),
        confirmInstanceRemainsAlive(alreadyUp)
      {
        return GeminiRestartResult(
          succeeded: true,
          phase: .succeeded,
          oldPID: oldPID,
          newPID: alreadyUp.pid,
          oldProcessExited: true,
          usedForceTerminate: usedForceTerminate,
          exitDurationSeconds: exitDurationSeconds,
          totalDurationSeconds: max(0, driver.currentUptime() - startedAt),
          launchAttempts: attemptsUsed,
          lastError: nil
        )
      }

      // Enforce overall wall-clock budget before starting another launch attempt.
      let remainingBudget = overallDeadline - driver.currentUptime()
      if remainingBudget < 0.5 {
        let budgetNote =
          "overall restart budget (\(String(format: "%.1fs", config.overallBudgetSeconds))) exhausted before attempt \(attempt)/\(maxAttempts)"
        if let prev = lastError {
          lastError = "\(prev); \(budgetNote)"
        } else {
          lastError = budgetNote
        }
        break
      }

      attemptsUsed = attempt
      let cmdTimeout = min(config.launchCommandTimeout, max(0.5, remainingBudget))
      let outcome = driver.launchInBackground(timeoutSeconds: cmdTimeout)
      _ = driver.restoreFocusIfNeeded()

      if !outcome.succeeded {
        let detail = outcome.detail ?? "no stderr"
        lastError =
          "attempt \(attempt)/\(maxAttempts) launch failed (exit=\(outcome.exitCode)): \(detail)"
      } else {
        let confirmWait = min(
          max(0, config.launchConfirmTimeout),
          max(0, overallDeadline - driver.currentUptime())
        )
        let confirmDeadline = driver.currentUptime() + confirmWait
        var candidate = findLiveNewInstance(excludingPIDs: excludingPIDs)
        while candidate == nil && driver.currentUptime() < confirmDeadline {
          driver.sleep(config.pollInterval)
          candidate = findLiveNewInstance(excludingPIDs: excludingPIDs)
        }
        if let inst = candidate {
          if confirmInstanceRemainsAlive(inst) {
            return GeminiRestartResult(
              succeeded: true,
              phase: .succeeded,
              oldPID: oldPID,
              newPID: inst.pid,
              oldProcessExited: true,
              usedForceTerminate: usedForceTerminate,
              exitDurationSeconds: exitDurationSeconds,
              totalDurationSeconds: max(0, driver.currentUptime() - startedAt),
              launchAttempts: attemptsUsed,
              lastError: nil
            )
          }
          lastError =
            "attempt \(attempt)/\(maxAttempts) launched PID \(inst.pid) exited immediately during settle"
        } else {
          lastError =
            "attempt \(attempt)/\(maxAttempts) launch exited 0 but no live new PID appeared within \(String(format: "%.1fs", confirmWait))"
        }
      }

      if attempt < maxAttempts {
        let delay = config.backoff(forFailedAttempt: attempt)
        let remainingAfter = overallDeadline - driver.currentUptime()
        if remainingAfter <= delay + 0.5 {
          lastError =
            "\(lastError ?? "attempt failed"); overall restart budget (\(String(format: "%.1fs", config.overallBudgetSeconds))) exhausted before retry \(attempt + 1)/\(maxAttempts)"
          break
        }
        if delay > 0 { driver.sleep(delay) }
      }
    }

    return GeminiRestartResult(
      succeeded: false,
      phase: .relaunchExhausted,
      oldPID: oldPID,
      newPID: nil,
      oldProcessExited: true,
      usedForceTerminate: usedForceTerminate,
      exitDurationSeconds: exitDurationSeconds,
      totalDurationSeconds: max(0, driver.currentUptime() - startedAt),
      launchAttempts: attemptsUsed,
      lastError: lastError ?? "relaunch attempts exhausted"
    )
  }
}

/// Bounded follow-up relaunch tracker used by `QueueRunner` when a Worker-initiated restart
/// exited the old Gemini.app process but the synchronous relaunch attempts did not succeed.
/// Never triggers unless Gemini Worker itself just terminated Gemini.app, enforces a hard TTL
/// (`maxAgeSeconds`), and disarms immediately once Gemini.app is observed running or retries/TTL expire.
struct PendingGeminiRelaunchTracker: Equatable {
  struct State: Equatable {
    let oldPID: pid_t?
    let reason: String
    let armedAt: Double
    var attemptsMade: Int
    let maxAttempts: Int
    var nextAttemptAt: Double
  }

  private(set) var state: State?
  let retryDelays: [Double]
  let maxAgeSeconds: Double

  init(retryDelays: [Double] = [10.0, 20.0, 40.0], maxAgeSeconds: Double = 180.0) {
    self.retryDelays = retryDelays
    self.maxAgeSeconds = max(1.0, maxAgeSeconds)
  }

  var isArmed: Bool { state != nil }

  mutating func arm(oldPID: pid_t?, reason: String, now: Double) {
    let firstDelay = retryDelays.first ?? 10.0
    state = State(
      oldPID: oldPID,
      reason: reason,
      armedAt: now,
      attemptsMade: 0,
      maxAttempts: max(1, retryDelays.count),
      nextAttemptAt: now + firstDelay
    )
  }

  mutating func clear() {
    state = nil
  }

  /// Clears state if TTL (`maxAgeSeconds`) has elapsed. Returns `true` if expired and cleared.
  @discardableResult
  mutating func expireIfStale(now: Double) -> Bool {
    guard let s = state else { return false }
    if now - s.armedAt >= maxAgeSeconds {
      state = nil
      return true
    }
    return false
  }

  func isDue(now: Double) -> Bool {
    guard let s = state else { return false }
    guard now - s.armedAt < maxAgeSeconds else { return false }
    return s.attemptsMade < s.maxAttempts && now >= s.nextAttemptAt
  }

  /// Records a follow-up relaunch outcome. Returns `true` if retries are now exhausted or TTL expired.
  @discardableResult
  mutating func recordAttempt(succeeded: Bool, now: Double) -> Bool {
    guard var s = state else { return false }
    if succeeded {
      state = nil
      return false
    }
    s.attemptsMade += 1
    if s.attemptsMade >= s.maxAttempts || now - s.armedAt >= maxAgeSeconds {
      state = nil
      return true
    }
    let nextDelay = retryDelays[min(s.attemptsMade, retryDelays.count - 1)]
    s.nextAttemptAt = now + nextDelay
    if s.nextAttemptAt - s.armedAt >= maxAgeSeconds {
      state = nil
      return true
    }
    state = s
    return false
  }
}

/// Live macOS implementation backed by `NSRunningApplication`, `proc_pidinfo(PROC_PIDTBSDINFO)`,
/// bounded `/usr/bin/open -g -b`, and freshly captured `BackgroundFocusGuard`.
final class LiveGeminiRestartDriver: GeminiRestartDriver {
  private let bundleID: String
  private var focusGuard: BackgroundFocusGuard

  init(bundleID: String = geminiBundleID, focusGuard: BackgroundFocusGuard = .capture()) {
    self.bundleID = bundleID
    self.focusGuard = focusGuard
  }

  func runningInstances() -> [GeminiRunningInstance] {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map { app in
      let pid = app.processIdentifier
      let bsd = queryProcessBSDStatus(pid: pid)
      let terminated = app.isTerminated || bsd == nil || (bsd?.isZombie ?? true)
      return GeminiRunningInstance(
        pid: pid,
        isTerminated: terminated,
        startToken: bsd?.startToken
      )
    }
  }

  func isProcessAlive(pid: pid_t, expectedStart: ProcessStartToken?) -> Bool {
    guard let bsd = queryProcessBSDStatus(pid: pid) else { return false }
    if bsd.isZombie { return false }
    if let expectedStart, bsd.startToken != expectedStart { return false }
    return true
  }

  private func matchesTargetIdentity(pid: pid_t, expectedStart: ProcessStartToken?) -> NSRunningApplication? {
    guard isProcessAlive(pid: pid, expectedStart: expectedStart) else { return nil }
    guard let app = NSRunningApplication(processIdentifier: pid),
      app.bundleIdentifier == bundleID,
      !app.isTerminated
    else { return nil }
    return app
  }

  func terminateGracefully(pid: pid_t, expectedStart: ProcessStartToken?) -> Bool {
    guard let app = matchesTargetIdentity(pid: pid, expectedStart: expectedStart) else {
      return false
    }
    return app.terminate()
  }

  func forceTerminate(pid: pid_t, expectedStart: ProcessStartToken?) -> Bool {
    guard let app = matchesTargetIdentity(pid: pid, expectedStart: expectedStart) else {
      return false
    }
    if app.forceTerminate() { return true }
    // Re-verify identity immediately before SIGKILL so a recycled PID can never be killed.
    guard isProcessAlive(pid: pid, expectedStart: expectedStart) else { return false }
    return Darwin.kill(pid, SIGKILL) == 0
  }

  func refreshFocusGuard() {
    focusGuard = BackgroundFocusGuard.capture()
  }

  func launchInBackground(timeoutSeconds: Double) -> GeminiLaunchOutcome {
    runBoundedSubprocess(
      executableURL: URL(fileURLWithPath: "/usr/bin/open"),
      arguments: ["-g", "-b", bundleID],
      timeoutSeconds: timeoutSeconds
    )
  }

  func restoreFocusIfNeeded() -> Bool {
    focusGuard.restoreIfGeminiStoleFocus()
  }

  func currentUptime() -> Double {
    now
  }

  func sleep(_ seconds: Double) {
    guard seconds > 0 else { return }
    nap(seconds)
  }
}
