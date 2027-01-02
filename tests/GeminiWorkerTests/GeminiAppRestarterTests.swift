import Foundation
import XCTest

@testable import GeminiWorkerCore

private final class FakeGeminiRestartDriver: GeminiRestartDriver {
  var nowUptime: Double = 1000.0
  var instances: [GeminiRunningInstance] = []
  var alivePIDs: Set<pid_t> = []
  var sleepLog: [Double] = []
  var terminateCalls: [pid_t] = []
  var forceTerminateCalls: [pid_t] = []
  var launchCallCount = 0
  var focusRestoreCount = 0

  var onTerminate: ((pid_t, FakeGeminiRestartDriver) -> Bool)?
  var onForceTerminate: ((pid_t, FakeGeminiRestartDriver) -> Bool)?
  var onLaunch: ((Int, FakeGeminiRestartDriver) -> GeminiLaunchOutcome)?
  var onTick: ((Double, FakeGeminiRestartDriver) -> Void)?

  func runningInstances() -> [GeminiRunningInstance] {
    instances
  }

  func isProcessAlive(pid: pid_t) -> Bool {
    alivePIDs.contains(pid)
  }

  func terminateGracefully(pid: pid_t) -> Bool {
    terminateCalls.append(pid)
    if let onTerminate {
      return onTerminate(pid, self)
    }
    return true
  }

  func forceTerminate(pid: pid_t) -> Bool {
    forceTerminateCalls.append(pid)
    if let onForceTerminate {
      return onForceTerminate(pid, self)
    }
    alivePIDs.remove(pid)
    instances.removeAll { $0.pid == pid }
    return true
  }

  func launchInBackground() -> GeminiLaunchOutcome {
    launchCallCount += 1
    if let onLaunch {
      return onLaunch(launchCallCount, self)
    }
    return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
  }

  func restoreFocusIfNeeded() -> Bool {
    focusRestoreCount += 1
    return true
  }

  func currentUptime() -> Double {
    nowUptime
  }

  func sleep(_ seconds: Double) {
    sleepLog.append(seconds)
    nowUptime += seconds
    onTick?(nowUptime, self)
  }
}

final class GeminiAppRestarterTests: XCTestCase {
  private let testConfig = GeminiRestartConfig(
    gracefulExitTimeout: 10.0,
    forceTerminateOnTimeout: true,
    forceExitTimeout: 3.0,
    postExitSettleSeconds: 0.8,
    maxLaunchAttempts: 3,
    launchConfirmTimeout: 4.0,
    postLaunchSettleSeconds: 0.5,
    retryBackoffSeconds: [1.0, 2.0],
    pollInterval: 0.5
  )

  func testGracefulRestartNormalSuccess() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 30673
    let newPID: pid_t = 17219
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false)]
    driver.alivePIDs = [oldPID]

    driver.onTerminate = { pid, d in
      d.alivePIDs.remove(pid)
      d.instances = [GeminiRunningInstance(pid: pid, isTerminated: true)]
      return true
    }
    driver.onLaunch = { _, d in
      XCTAssertFalse(d.isProcessAlive(pid: oldPID), "Must never launch while old PID is alive")
      d.alivePIDs.insert(newPID)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false)]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertEqual(result.phase, .succeeded)
    XCTAssertEqual(result.oldPID, oldPID)
    XCTAssertEqual(result.newPID, newPID)
    XCTAssertTrue(result.oldProcessExited)
    XCTAssertFalse(result.usedForceTerminate)
    XCTAssertEqual(result.launchAttempts, 1)
    XCTAssertNil(result.lastError)
    XCTAssertEqual(driver.terminateCalls, [oldPID])
    XCTAssertTrue(driver.forceTerminateCalls.isEmpty)
    XCTAssertGreaterThanOrEqual(driver.focusRestoreCount, 2)
    XCTAssertTrue(driver.sleepLog.contains(testConfig.postExitSettleSeconds))
  }

  func testSlowGracefulExitWaitsForOSProcessExitEvenIfAppKitFlagFlipsEarly() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 42301
    let newPID: pid_t = 71590
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false)]
    driver.alivePIDs = [oldPID]

    let exitAt = driver.nowUptime + 4.0
    driver.onTerminate = { pid, d in
      // Simulate AppKit marking isTerminated=true early while kernel process is still tearing down.
      d.instances = [GeminiRunningInstance(pid: pid, isTerminated: true)]
      return true
    }
    driver.onTick = { now, d in
      if now >= exitAt && d.alivePIDs.contains(oldPID) {
        d.alivePIDs.remove(oldPID)
        d.instances = []
      }
    }
    driver.onLaunch = { _, d in
      XCTAssertGreaterThanOrEqual(
        d.nowUptime, exitAt + self.testConfig.postExitSettleSeconds - 0.001,
        "Must wait for OS exit + postExitSettleSeconds before launching"
      )
      XCTAssertFalse(d.isProcessAlive(pid: oldPID))
      d.alivePIDs.insert(newPID)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false)]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertEqual(result.newPID, newPID)
    XCTAssertFalse(result.usedForceTerminate)
    XCTAssertGreaterThanOrEqual(result.exitDurationSeconds, 4.0)
    XCTAssertEqual(driver.launchCallCount, 1)
  }

  func testGracefulExitTimeoutFallsBackToForceTerminateThenRelaunches() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 50001
    let newPID: pid_t = 50002
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false)]
    driver.alivePIDs = [oldPID]

    // Graceful terminate is ignored by bloated/wedged process.
    driver.onTerminate = { _, _ in true }
    driver.onForceTerminate = { pid, d in
      d.alivePIDs.remove(pid)
      d.instances = []
      return true
    }
    driver.onLaunch = { _, d in
      d.alivePIDs.insert(newPID)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false)]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertEqual(result.phase, .succeeded)
    XCTAssertEqual(result.oldPID, oldPID)
    XCTAssertEqual(result.newPID, newPID)
    XCTAssertTrue(result.usedForceTerminate)
    XCTAssertEqual(driver.forceTerminateCalls, [oldPID])
    XCTAssertEqual(driver.launchCallCount, 1)
  }

  func testExitTimeoutWithoutForceTerminateDoesNotLaunchDuplicate() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 60001
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false)]
    driver.alivePIDs = [oldPID]
    driver.onTerminate = { _, _ in true }

    let noForceConfig = GeminiRestartConfig(
      gracefulExitTimeout: 2.0,
      forceTerminateOnTimeout: false,
      forceExitTimeout: 1.0,
      postExitSettleSeconds: 0.5,
      maxLaunchAttempts: 3,
      launchConfirmTimeout: 2.0,
      postLaunchSettleSeconds: 0.5,
      retryBackoffSeconds: [1.0],
      pollInterval: 0.5
    )

    let result = GeminiAppRestarter(driver: driver, config: noForceConfig).restart()
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.phase, .exitTimeout)
    XCTAssertFalse(result.oldProcessExited)
    XCTAssertFalse(result.usedForceTerminate)
    XCTAssertEqual(driver.launchCallCount, 0)
    XCTAssertNotNil(result.lastError)
  }

  func testFirstLaunchFailsWithLaunchServicesErrorThenRetrySucceeds() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 70001
    let newPID: pid_t = 70002
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false)]
    driver.alivePIDs = [oldPID]

    driver.onTerminate = { pid, d in
      d.alivePIDs.remove(pid)
      d.instances = []
      return true
    }
    driver.onLaunch = { attempt, d in
      if attempt == 1 {
        return GeminiLaunchOutcome(
          succeeded: false,
          exitCode: 1,
          detail: "LSOpenURLsWithRole() failed with error -600"
        )
      }
      d.alivePIDs.insert(newPID)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false)]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertEqual(result.phase, .succeeded)
    XCTAssertEqual(result.newPID, newPID)
    XCTAssertEqual(result.launchAttempts, 2)
    XCTAssertTrue(driver.sleepLog.contains(1.0), "Should apply retry backoff after failed attempt 1")
  }

  func testLaunchExitsZeroButNewPIDDiesDuringSettleThenRetrySucceeds() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 80001
    let transientPID: pid_t = 80002
    let durablePID: pid_t = 80003
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false)]
    driver.alivePIDs = [oldPID]

    driver.onTerminate = { pid, d in
      d.alivePIDs.remove(pid)
      d.instances = []
      return true
    }
    driver.onLaunch = { attempt, d in
      if attempt == 1 {
        // Spawns a PID that dies during the postLaunchSettleSeconds check.
        d.alivePIDs.insert(transientPID)
        d.instances = [GeminiRunningInstance(pid: transientPID, isTerminated: false)]
        d.onTick = { _, inner in
          inner.alivePIDs.remove(transientPID)
          inner.instances = [GeminiRunningInstance(pid: transientPID, isTerminated: true)]
        }
        return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
      }
      d.onTick = nil
      d.alivePIDs.insert(durablePID)
      d.instances = [GeminiRunningInstance(pid: durablePID, isTerminated: false)]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertEqual(result.newPID, durablePID)
    XCTAssertEqual(result.launchAttempts, 2)
  }

  func testRelaunchRetriesExhaustedReportsStructuredFailure() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 90001
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false)]
    driver.alivePIDs = [oldPID]

    driver.onTerminate = { pid, d in
      d.alivePIDs.remove(pid)
      d.instances = []
      return true
    }
    driver.onLaunch = { _, _ in
      // Launch exits 0 (e.g. routed to dying instance) yet never produces a new live PID.
      GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.phase, .relaunchExhausted)
    XCTAssertTrue(result.oldProcessExited)
    XCTAssertNil(result.newPID)
    XCTAssertEqual(result.launchAttempts, 3)
    XCTAssertNotNil(result.lastError)
    XCTAssertTrue(result.logSummary.contains("relaunch_exhausted"))
    XCTAssertTrue(result.logSummary.contains("oldPID已退出=true"))
  }

  func testNotRunningReturnsNotRunningWithoutSideEffects() {
    let driver = FakeGeminiRestartDriver()
    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.phase, .notRunning)
    XCTAssertFalse(result.oldProcessExited)
    XCTAssertEqual(driver.terminateCalls.count, 0)
    XCTAssertEqual(driver.launchCallCount, 0)
  }

  func testPendingRelaunchTrackerBackoffClearAndExhaustion() {
    var tracker = PendingGeminiRelaunchTracker(retryDelays: [10.0, 20.0, 40.0])
    XCTAssertFalse(tracker.isArmed)
    XCTAssertFalse(tracker.isDue(now: 100.0))

    tracker.arm(oldPID: 30673, reason: "idle_rss_restart", now: 100.0)
    XCTAssertTrue(tracker.isArmed)
    XCTAssertFalse(tracker.isDue(now: 109.9))
    XCTAssertTrue(tracker.isDue(now: 110.0))

    // Failure 1 -> next attempt at +20s.
    XCTAssertFalse(tracker.recordAttempt(succeeded: false, now: 110.0))
    XCTAssertTrue(tracker.isArmed)
    XCTAssertFalse(tracker.isDue(now: 129.0))
    XCTAssertTrue(tracker.isDue(now: 130.0))

    // Failure 2 -> next attempt at +40s.
    XCTAssertFalse(tracker.recordAttempt(succeeded: false, now: 130.0))
    XCTAssertTrue(tracker.isArmed)
    XCTAssertFalse(tracker.isDue(now: 169.0))
    XCTAssertTrue(tracker.isDue(now: 170.0))

    // Failure 3 -> exhausted and disarmed.
    XCTAssertTrue(tracker.recordAttempt(succeeded: false, now: 170.0))
    XCTAssertFalse(tracker.isArmed)

    // Re-arm and verify success clears immediately.
    tracker.arm(oldPID: 30673, reason: "idle_rss_restart", now: 200.0)
    XCTAssertFalse(tracker.recordAttempt(succeeded: true, now: 210.0))
    XCTAssertFalse(tracker.isArmed)
  }

  func testShouldAutoRestartGeminiSafetyGates() {
    // Baseline: idle, background, no draft, cooldown elapsed, above threshold -> true.
    XCTAssertTrue(
      shouldAutoRestartGemini(
        rssMB: 3500, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
        cooldownElapsed: true
      )
    )
    // Non-idle: active job -> false.
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 5000, thresholdMB: 3072, activeCount: 1, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
        cooldownElapsed: true
      )
    )
    // Non-idle: queued job -> false.
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 5000, thresholdMB: 3072, activeCount: 0, queuedCount: 1,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
        cooldownElapsed: true
      )
    )
    // Frontmost -> false.
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 5000, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: true, hasDraft: false,
        cooldownElapsed: true
      )
    )
    // Draft present -> false.
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 5000, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: true,
        cooldownElapsed: true
      )
    )
    // Cooldown not elapsed -> false.
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 5000, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
        cooldownElapsed: false
      )
    )
  }

  func testDefaultRestartConfigFitsInsideSerialQueueWatchdogBudget() {
    let cfg = GeminiRestartConfig.default
    let backoffSum = (1..<cfg.maxLaunchAttempts).reduce(0.0) { $0 + cfg.backoff(forFailedAttempt: $1) }
    let worstCaseSeconds =
      cfg.gracefulExitTimeout
      + (cfg.forceTerminateOnTimeout ? cfg.forceExitTimeout : 0)
      + cfg.postExitSettleSeconds
      + Double(cfg.maxLaunchAttempts) * cfg.launchConfirmTimeout
      + backoffSum
      + cfg.postLaunchSettleSeconds
    XCTAssertLessThan(
      worstCaseSeconds,
      QueueWatchdogPolicy.default.serialQueueFreezeSeconds,
      "Worst-case synchronous restart must stay below SerialQueueWatchdog freeze threshold"
    )
  }
}
