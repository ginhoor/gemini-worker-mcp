import AppKit
import Darwin
import Foundation

/// Snapshot of a running Gemini.app instance observed via AppKit/LaunchServices.
struct GeminiRunningInstance: Equatable {
  let pid: pid_t
  let isTerminated: Bool
}

/// Outcome of a single non-activating background launch invocation (`/usr/bin/open -g -b`).
struct GeminiLaunchOutcome: Equatable {
  let succeeded: Bool
  let exitCode: Int32
  let detail: String?
}

/// Dependency seam for deterministic unit testing of Gemini.app graceful restart & relaunch.
protocol GeminiRestartDriver {
  func runningInstances() -> [GeminiRunningInstance]
  func isProcessAlive(pid: pid_t) -> Bool
  func terminateGracefully(pid: pid_t) -> Bool
  func forceTerminate(pid: pid_t) -> Bool
  func launchInBackground() -> GeminiLaunchOutcome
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
  let launchConfirmTimeout: Double
  let postLaunchSettleSeconds: Double
  let retryBackoffSeconds: [Double]
  let pollInterval: Double

  /// Keeps worst-case synchronous runtime under `SerialQueueWatchdog`'s 45s freeze threshold
  /// while giving bloated 3–15 GB Gemini.app processes ample time to flush and exit cleanly.
  static let `default` = GeminiRestartConfig(
    gracefulExitTimeout: 15.0,
    forceTerminateOnTimeout: true,
    forceExitTimeout: 4.0,
    postExitSettleSeconds: 0.8,
    maxLaunchAttempts: 3,
    launchConfirmTimeout: 5.0,
    postLaunchSettleSeconds: 0.6,
    retryBackoffSeconds: [1.0, 2.0],
    pollInterval: 0.25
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
/// verifying OS-level PID exit, waiting for LaunchServices unregister settle, and relaunching
/// in the background without stealing focus, with new-PID liveness verification and bounded retries.
struct GeminiAppRestarter {
  let driver: GeminiRestartDriver
  let config: GeminiRestartConfig

  init(driver: GeminiRestartDriver, config: GeminiRestartConfig = .default) {
    self.driver = driver
    self.config = config
  }

  func restart() -> GeminiRestartResult {
    let startedAt = driver.currentUptime()
    defer { _ = driver.restoreFocusIfNeeded() }

    let initialInstances = driver.runningInstances().filter {
      !$0.isTerminated && driver.isProcessAlive(pid: $0.pid)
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
    let oldPIDs = Set(initialInstances.map(\.pid))
    let exitStartedAt = driver.currentUptime()

    // Phase 1: Send graceful terminate to every live Gemini.app instance.
    var terminateRequestedAny = false
    for pid in oldPIDs {
      if driver.terminateGracefully(pid: pid) {
        terminateRequestedAny = true
      }
    }

    var usedForce = false
    if !terminateRequestedAny && anyPIDAlive(oldPIDs) {
      // If AppleEvent quit was rejected while still alive, fall back to forceTerminate if enabled.
      if config.forceTerminateOnTimeout {
        usedForce = true
        for pid in oldPIDs where driver.isProcessAlive(pid: pid) {
          _ = driver.forceTerminate(pid: pid)
        }
        let exitedAfterForce = waitUntilAllExited(oldPIDs, timeout: config.forceExitTimeout)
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
      // Phase 2: Wait for OS-level exit of all old PIDs (`!isProcessAlive`).
      var allExited = waitUntilAllExited(oldPIDs, timeout: config.gracefulExitTimeout)
      if !allExited && config.forceTerminateOnTimeout {
        usedForce = true
        for pid in oldPIDs where driver.isProcessAlive(pid: pid) {
          _ = driver.forceTerminate(pid: pid)
        }
        allExited = waitUntilAllExited(oldPIDs, timeout: config.forceExitTimeout)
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

    // Phase 4: Background relaunch with new-PID liveness verification and bounded backoff retries.
    return performRelaunchAttempts(
      oldPID: oldPID,
      excludingPIDs: oldPIDs,
      startedAt: startedAt,
      exitDurationSeconds: exitElapsed,
      usedForceTerminate: usedForce,
      maxAttempts: max(1, config.maxLaunchAttempts)
    )
  }

  /// Attempts a bounded background relaunch when Gemini.app is already exited (e.g. follow-up
  /// recovery after a transient LaunchServices failure during restart).
  func relaunchOnly(excludingPIDs: Set<pid_t>, maxAttempts: Int = 1) -> GeminiRestartResult {
    let startedAt = driver.currentUptime()
    defer { _ = driver.restoreFocusIfNeeded() }
    return performRelaunchAttempts(
      oldPID: excludingPIDs.first,
      excludingPIDs: excludingPIDs,
      startedAt: startedAt,
      exitDurationSeconds: 0,
      usedForceTerminate: false,
      maxAttempts: max(1, maxAttempts)
    )
  }

  private func anyPIDAlive(_ pids: Set<pid_t>) -> Bool {
    pids.contains { driver.isProcessAlive(pid: $0) }
  }

  private func waitUntilAllExited(_ pids: Set<pid_t>, timeout: Double) -> Bool {
    if !anyPIDAlive(pids) { return true }
    let deadline = driver.currentUptime() + max(0, timeout)
    while driver.currentUptime() < deadline {
      driver.sleep(config.pollInterval)
      if !anyPIDAlive(pids) { return true }
    }
    return !anyPIDAlive(pids)
  }

  private func findLiveNewPID(excludingPIDs: Set<pid_t>) -> pid_t? {
    for inst in driver.runningInstances() {
      if excludingPIDs.contains(inst.pid) { continue }
      if !inst.isTerminated && driver.isProcessAlive(pid: inst.pid) {
        return inst.pid
      }
    }
    return nil
  }

  private func confirmPIDRemainsAlive(_ pid: pid_t) -> Bool {
    if config.postLaunchSettleSeconds > 0 {
      driver.sleep(config.postLaunchSettleSeconds)
    }
    _ = driver.restoreFocusIfNeeded()
    guard driver.isProcessAlive(pid: pid) else { return false }
    if let inst = driver.runningInstances().first(where: { $0.pid == pid }), inst.isTerminated {
      return false
    }
    return true
  }

  private func performRelaunchAttempts(
    oldPID: pid_t?,
    excludingPIDs: Set<pid_t>,
    startedAt: Double,
    exitDurationSeconds: Double,
    usedForceTerminate: Bool,
    maxAttempts: Int
  ) -> GeminiRestartResult {
    var lastError: String?
    var attemptsUsed = 0

    for attempt in 1...maxAttempts {
      attemptsUsed = attempt

      // Before invoking `open`, check if a fresh live instance is already up.
      if let alreadyUp = findLiveNewPID(excludingPIDs: excludingPIDs),
        confirmPIDRemainsAlive(alreadyUp)
      {
        return GeminiRestartResult(
          succeeded: true,
          phase: .succeeded,
          oldPID: oldPID,
          newPID: alreadyUp,
          oldProcessExited: true,
          usedForceTerminate: usedForceTerminate,
          exitDurationSeconds: exitDurationSeconds,
          totalDurationSeconds: max(0, driver.currentUptime() - startedAt),
          launchAttempts: attemptsUsed,
          lastError: nil
        )
      }

      let outcome = driver.launchInBackground()
      _ = driver.restoreFocusIfNeeded()

      if !outcome.succeeded {
        let detail = outcome.detail ?? "no stderr"
        lastError = "attempt \(attempt)/\(maxAttempts) launch failed (exit=\(outcome.exitCode)): \(detail)"
      } else {
        let confirmDeadline = driver.currentUptime() + max(0, config.launchConfirmTimeout)
        var candidatePID: pid_t? = findLiveNewPID(excludingPIDs: excludingPIDs)
        while candidatePID == nil && driver.currentUptime() < confirmDeadline {
          driver.sleep(config.pollInterval)
          candidatePID = findLiveNewPID(excludingPIDs: excludingPIDs)
        }
        if let pid = candidatePID {
          if confirmPIDRemainsAlive(pid) {
            return GeminiRestartResult(
              succeeded: true,
              phase: .succeeded,
              oldPID: oldPID,
              newPID: pid,
              oldProcessExited: true,
              usedForceTerminate: usedForceTerminate,
              exitDurationSeconds: exitDurationSeconds,
              totalDurationSeconds: max(0, driver.currentUptime() - startedAt),
              launchAttempts: attemptsUsed,
              lastError: nil
            )
          }
          lastError =
            "attempt \(attempt)/\(maxAttempts) launched PID \(pid) exited immediately during settle"
        } else {
          lastError =
            "attempt \(attempt)/\(maxAttempts) launch exited 0 but no live new PID appeared within \(String(format: "%.1fs", config.launchConfirmTimeout))"
        }
      }

      if attempt < maxAttempts {
        let delay = config.backoff(forFailedAttempt: attempt)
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
/// Never triggers unless Gemini Worker itself just terminated Gemini.app, and disarms immediately
/// once Gemini.app is observed running or bounded retries are exhausted.
struct PendingGeminiRelaunchTracker: Equatable {
  struct State: Equatable {
    let oldPID: pid_t?
    let reason: String
    var attemptsMade: Int
    let maxAttempts: Int
    var nextAttemptAt: Double
  }

  private(set) var state: State?
  let retryDelays: [Double]

  init(retryDelays: [Double] = [10.0, 20.0, 40.0]) {
    self.retryDelays = retryDelays
  }

  var isArmed: Bool { state != nil }

  mutating func arm(oldPID: pid_t?, reason: String, now: Double) {
    let firstDelay = retryDelays.first ?? 10.0
    state = State(
      oldPID: oldPID,
      reason: reason,
      attemptsMade: 0,
      maxAttempts: max(1, retryDelays.count),
      nextAttemptAt: now + firstDelay
    )
  }

  mutating func clear() {
    state = nil
  }

  func isDue(now: Double) -> Bool {
    guard let s = state else { return false }
    return s.attemptsMade < s.maxAttempts && now >= s.nextAttemptAt
  }

  /// Records a follow-up relaunch outcome. Returns `true` if retries are now exhausted.
  @discardableResult
  mutating func recordAttempt(succeeded: Bool, now: Double) -> Bool {
    guard var s = state else { return false }
    if succeeded {
      state = nil
      return false
    }
    s.attemptsMade += 1
    if s.attemptsMade >= s.maxAttempts {
      state = nil
      return true
    }
    let nextDelay = retryDelays[min(s.attemptsMade, retryDelays.count - 1)]
    s.nextAttemptAt = now + nextDelay
    state = s
    return false
  }
}

/// Live macOS implementation backed by `NSRunningApplication`, POSIX `kill(pid, 0)`,
/// `/usr/bin/open -g -b`, and `BackgroundFocusGuard`.
final class LiveGeminiRestartDriver: GeminiRestartDriver {
  private let bundleID: String
  private let focusGuard: BackgroundFocusGuard

  init(bundleID: String = geminiBundleID, focusGuard: BackgroundFocusGuard = .capture()) {
    self.bundleID = bundleID
    self.focusGuard = focusGuard
  }

  func runningInstances() -> [GeminiRunningInstance] {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map {
      GeminiRunningInstance(pid: $0.processIdentifier, isTerminated: $0.isTerminated)
    }
  }

  func isProcessAlive(pid: pid_t) -> Bool {
    guard pid > 0 else { return false }
    if Darwin.kill(pid, 0) == 0 { return true }
    return errno == EPERM
  }

  func terminateGracefully(pid: pid_t) -> Bool {
    guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
    return app.terminate()
  }

  func forceTerminate(pid: pid_t) -> Bool {
    guard let app = NSRunningApplication(processIdentifier: pid) else {
      return Darwin.kill(pid, SIGKILL) == 0
    }
    if app.forceTerminate() { return true }
    return Darwin.kill(pid, SIGKILL) == 0
  }

  func launchInBackground() -> GeminiLaunchOutcome {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    proc.arguments = ["-g", "-b", bundleID]
    let errPipe = Pipe()
    let outPipe = Pipe()
    proc.standardError = errPipe
    proc.standardOutput = outPipe
    do {
      try proc.run()
      proc.waitUntilExit()
      let errText =
        String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let outText =
        String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let combined = [errText, outText].filter { !$0.isEmpty }.joined(separator: " | ")
      return GeminiLaunchOutcome(
        succeeded: proc.terminationStatus == 0,
        exitCode: proc.terminationStatus,
        detail: combined.isEmpty ? nil : combined
      )
    } catch {
      return GeminiLaunchOutcome(
        succeeded: false,
        exitCode: -1,
        detail: error.localizedDescription
      )
    }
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
