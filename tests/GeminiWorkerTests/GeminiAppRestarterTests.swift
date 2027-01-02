import Darwin
import Foundation
import XCTest

@testable import GeminiWorkerCore

private final class FakeGeminiRestartDriver: GeminiRestartDriver {
  var nowUptime: Double = 1000.0
  var instances: [GeminiRunningInstance] = []
  /// Live processes keyed by PID -> start token (if absent, process is dead/reaped).
  var aliveProcesses: [pid_t: ProcessStartToken] = [:]
  var sleepLog: [Double] = []
  var terminateCalls: [(pid: pid_t, expectedStart: ProcessStartToken?)] = []
  var forceTerminateCalls: [(pid: pid_t, expectedStart: ProcessStartToken?)] = []
  var focusRefreshCount = 0
  var launchCallCount = 0
  var launchTimeouts: [Double] = []
  var focusRestoreCount = 0

  var onTerminate: ((pid_t, ProcessStartToken?, FakeGeminiRestartDriver) -> Bool)?
  var onForceTerminate: ((pid_t, ProcessStartToken?, FakeGeminiRestartDriver) -> Bool)?
  var onLaunch: ((Int, Double, FakeGeminiRestartDriver) -> GeminiLaunchOutcome)?
  var onTick: ((Double, FakeGeminiRestartDriver) -> Void)?

  func setAlive(_ pid: pid_t, token: ProcessStartToken = ProcessStartToken(sec: 100, usec: 1)) {
    aliveProcesses[pid] = token
  }

  func markExited(_ pid: pid_t) {
    aliveProcesses.removeValue(forKey: pid)
  }

  func runningInstances() -> [GeminiRunningInstance] {
    instances
  }

  func isProcessAlive(pid: pid_t, expectedStart: ProcessStartToken?) -> Bool {
    guard let actual = aliveProcesses[pid] else { return false }
    if let expectedStart, actual != expectedStart { return false }
    return true
  }

  func terminateGracefully(pid: pid_t, expectedStart: ProcessStartToken?) -> Bool {
    terminateCalls.append((pid: pid, expectedStart: expectedStart))
    if let onTerminate {
      return onTerminate(pid, expectedStart, self)
    }
    return true
  }

  func forceTerminate(pid: pid_t, expectedStart: ProcessStartToken?) -> Bool {
    forceTerminateCalls.append((pid: pid, expectedStart: expectedStart))
    if let onForceTerminate {
      return onForceTerminate(pid, expectedStart, self)
    }
    guard isProcessAlive(pid: pid, expectedStart: expectedStart) else { return false }
    aliveProcesses.removeValue(forKey: pid)
    instances.removeAll { $0.pid == pid }
    return true
  }

  func refreshFocusGuard() {
    focusRefreshCount += 1
  }

  func launchInBackground(timeoutSeconds: Double) -> GeminiLaunchOutcome {
    launchCallCount += 1
    launchTimeouts.append(timeoutSeconds)
    if let onLaunch {
      return onLaunch(launchCallCount, timeoutSeconds, self)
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
    launchCommandTimeout: 5.0,
    launchConfirmTimeout: 4.0,
    postLaunchSettleSeconds: 0.5,
    retryBackoffSeconds: [1.0, 2.0],
    pollInterval: 0.5,
    overallBudgetSeconds: 30.0
  )

  func testGracefulRestartNormalSuccessAndRefreshesFocusBeforeLaunch() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 30673
    let newPID: pid_t = 17219
    let oldToken = ProcessStartToken(sec: 1000, usec: 10)
    let newToken = ProcessStartToken(sec: 1005, usec: 20)
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driver.setAlive(oldPID, token: oldToken)

    driver.onTerminate = { pid, expected, d in
      XCTAssertEqual(expected, oldToken)
      d.markExited(pid)
      d.instances = [GeminiRunningInstance(pid: pid, isTerminated: true, startToken: oldToken)]
      return true
    }
    driver.onLaunch = { _, _, d in
      XCTAssertEqual(d.focusRefreshCount, 1, "Must refresh focus guard immediately before launch")
      XCTAssertFalse(d.isProcessAlive(pid: oldPID, expectedStart: oldToken))
      d.setAlive(newPID, token: newToken)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false, startToken: newToken)]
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
    XCTAssertEqual(driver.terminateCalls.map(\.pid), [oldPID])
    XCTAssertTrue(driver.forceTerminateCalls.isEmpty)
    XCTAssertGreaterThanOrEqual(driver.focusRestoreCount, 2)
    XCTAssertTrue(driver.sleepLog.contains(testConfig.postExitSettleSeconds))
  }

  func testSlowGracefulExitWaitsForOSProcessExitEvenIfAppKitFlagFlipsEarly() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 42301
    let newPID: pid_t = 71590
    let oldToken = ProcessStartToken(sec: 2000, usec: 1)
    let newToken = ProcessStartToken(sec: 2010, usec: 2)
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driver.setAlive(oldPID, token: oldToken)

    let exitAt = driver.nowUptime + 4.0
    driver.onTerminate = { pid, _, d in
      // Simulate AppKit marking isTerminated=true early while kernel process is still tearing down.
      d.instances = [GeminiRunningInstance(pid: pid, isTerminated: true, startToken: oldToken)]
      return true
    }
    driver.onTick = { now, d in
      if now >= exitAt && d.isProcessAlive(pid: oldPID, expectedStart: oldToken) {
        d.markExited(oldPID)
        d.instances = []
      }
    }
    driver.onLaunch = { _, _, d in
      XCTAssertGreaterThanOrEqual(
        d.nowUptime, exitAt + self.testConfig.postExitSettleSeconds - 0.001,
        "Must wait for OS exit + postExitSettleSeconds before launching"
      )
      XCTAssertFalse(d.isProcessAlive(pid: oldPID, expectedStart: oldToken))
      d.setAlive(newPID, token: newToken)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false, startToken: newToken)]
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
    let oldToken = ProcessStartToken(sec: 3000, usec: 1)
    let newToken = ProcessStartToken(sec: 3020, usec: 2)
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driver.setAlive(oldPID, token: oldToken)

    driver.onTerminate = { _, _, _ in true }
    driver.onForceTerminate = { pid, expected, d in
      XCTAssertEqual(expected, oldToken)
      d.markExited(pid)
      d.instances = []
      return true
    }
    driver.onLaunch = { _, _, d in
      d.setAlive(newPID, token: newToken)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false, startToken: newToken)]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertEqual(result.phase, .succeeded)
    XCTAssertEqual(result.oldPID, oldPID)
    XCTAssertEqual(result.newPID, newPID)
    XCTAssertTrue(result.usedForceTerminate)
    XCTAssertEqual(driver.forceTerminateCalls.map(\.pid), [oldPID])
    XCTAssertEqual(driver.launchCallCount, 1)
  }

  func testTerminateGracefullyReturnsFalseFallsBackAndFailsWhenDisabled() {
    // Case A: forceTerminateOnTimeout = true -> recovers via forceTerminate and relaunches.
    let driverA = FakeGeminiRestartDriver()
    let oldPID: pid_t = 51001
    let newPID: pid_t = 51002
    let oldToken = ProcessStartToken(sec: 3100, usec: 1)
    let newToken = ProcessStartToken(sec: 3105, usec: 2)
    driverA.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driverA.setAlive(oldPID, token: oldToken)
    driverA.onTerminate = { _, _, _ in false }
    driverA.onLaunch = { _, _, d in
      d.setAlive(newPID, token: newToken)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false, startToken: newToken)]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let resA = GeminiAppRestarter(driver: driverA, config: testConfig).restart()
    XCTAssertTrue(resA.succeeded)
    XCTAssertTrue(resA.usedForceTerminate)
    XCTAssertEqual(resA.newPID, newPID)

    // Case B: forceTerminateOnTimeout = false -> returns .terminateRequestFailed without launching.
    let driverB = FakeGeminiRestartDriver()
    driverB.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driverB.setAlive(oldPID, token: oldToken)
    driverB.onTerminate = { _, _, _ in false }
    let noForceCfg = GeminiRestartConfig(
      gracefulExitTimeout: 2.0,
      forceTerminateOnTimeout: false,
      forceExitTimeout: 1.0,
      postExitSettleSeconds: 0.5,
      maxLaunchAttempts: 3,
      launchCommandTimeout: 5.0,
      launchConfirmTimeout: 2.0,
      postLaunchSettleSeconds: 0.5,
      retryBackoffSeconds: [1.0],
      pollInterval: 0.5,
      overallBudgetSeconds: 30.0
    )
    let resB = GeminiAppRestarter(driver: driverB, config: noForceCfg).restart()
    XCTAssertFalse(resB.succeeded)
    XCTAssertEqual(resB.phase, .terminateRequestFailed)
    XCTAssertFalse(resB.oldProcessExited)
    XCTAssertEqual(driverB.launchCallCount, 0)
  }

  func testMultipleRunningInstancesAllTerminatedBeforeRelaunch() {
    let driver = FakeGeminiRestartDriver()
    let pid1: pid_t = 52001
    let pid2: pid_t = 52002
    let newPID: pid_t = 52003
    let tok1 = ProcessStartToken(sec: 3200, usec: 1)
    let tok2 = ProcessStartToken(sec: 3201, usec: 2)
    let tok3 = ProcessStartToken(sec: 3210, usec: 3)
    driver.instances = [
      GeminiRunningInstance(pid: pid1, isTerminated: false, startToken: tok1),
      GeminiRunningInstance(pid: pid2, isTerminated: false, startToken: tok2),
    ]
    driver.setAlive(pid1, token: tok1)
    driver.setAlive(pid2, token: tok2)

    let pid2ExitAt = driver.nowUptime + 1.5
    driver.onTerminate = { pid, _, d in
      if pid == pid1 {
        d.markExited(pid1)
        d.instances.removeAll { $0.pid == pid1 }
      }
      return true
    }
    driver.onTick = { now, d in
      if now >= pid2ExitAt && d.isProcessAlive(pid: pid2, expectedStart: tok2) {
        d.markExited(pid2)
        d.instances.removeAll { $0.pid == pid2 }
      }
    }
    driver.onLaunch = { _, _, d in
      XCTAssertFalse(d.isProcessAlive(pid: pid1, expectedStart: tok1))
      XCTAssertFalse(d.isProcessAlive(pid: pid2, expectedStart: tok2))
      d.setAlive(newPID, token: tok3)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false, startToken: tok3)]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertEqual(Set(driver.terminateCalls.map(\.pid)), Set([pid1, pid2]))
    XCTAssertEqual(result.newPID, newPID)
  }

  func testPIDReuseAndZombieStatusNeverKillUnrelatedProcess() {
    // Verify SZOMB detection on ProcessBSDStatus.
    let zombie = ProcessBSDStatus(
      status: UInt32(SZOMB), startToken: ProcessStartToken(sec: 10, usec: 1))
    XCTAssertTrue(zombie.isZombie)
    let running = ProcessBSDStatus(
      status: UInt32(SRUN), startToken: ProcessStartToken(sec: 10, usec: 1))
    XCTAssertFalse(running.isZombie)

    // Simulate PID reuse: old Gemini exits and the OS immediately reuses the same PID for an
    // unrelated process with a different startToken. Restarter must recognize old Gemini exited
    // and NEVER call forceTerminate on the recycled PID.
    let driver = FakeGeminiRestartDriver()
    let recycledPID: pid_t = 53001
    let newGeminiPID: pid_t = 53002
    let oldToken = ProcessStartToken(sec: 4000, usec: 1)
    let unrelatedToken = ProcessStartToken(sec: 4001, usec: 999)
    let newGeminiToken = ProcessStartToken(sec: 4002, usec: 5)
    driver.instances = [
      GeminiRunningInstance(pid: recycledPID, isTerminated: false, startToken: oldToken)
    ]
    driver.setAlive(recycledPID, token: oldToken)

    driver.onTerminate = { pid, _, d in
      // Old Gemini exits; OS assigns recycledPID to an unrelated process.
      d.setAlive(pid, token: unrelatedToken)
      d.instances = []
      return true
    }
    driver.onLaunch = { _, _, d in
      d.setAlive(newGeminiPID, token: newGeminiToken)
      d.instances = [
        GeminiRunningInstance(pid: newGeminiPID, isTerminated: false, startToken: newGeminiToken)
      ]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertFalse(result.usedForceTerminate)
    XCTAssertTrue(driver.forceTerminateCalls.isEmpty, "Must never force-kill a recycled PID")
    XCTAssertEqual(result.newPID, newGeminiPID)
  }

  func testExitTimeoutWithoutForceTerminateDoesNotLaunchDuplicate() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 60001
    let oldToken = ProcessStartToken(sec: 5000, usec: 1)
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driver.setAlive(oldPID, token: oldToken)
    driver.onTerminate = { _, _, _ in true }

    let noForceConfig = GeminiRestartConfig(
      gracefulExitTimeout: 2.0,
      forceTerminateOnTimeout: false,
      forceExitTimeout: 1.0,
      postExitSettleSeconds: 0.5,
      maxLaunchAttempts: 3,
      launchCommandTimeout: 5.0,
      launchConfirmTimeout: 2.0,
      postLaunchSettleSeconds: 0.5,
      retryBackoffSeconds: [1.0],
      pollInterval: 0.5,
      overallBudgetSeconds: 30.0
    )

    let result = GeminiAppRestarter(driver: driver, config: noForceConfig).restart()
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.phase, .exitTimeout)
    XCTAssertFalse(result.oldProcessExited)
    XCTAssertFalse(result.usedForceTerminate)
    XCTAssertEqual(driver.launchCallCount, 0)
    XCTAssertNotNil(result.lastError)
  }

  func testFirstLaunchFailsWithLaunchServicesErrorThenRetrySucceedsAndRefreshesFocusEachTime() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 70001
    let newPID: pid_t = 70002
    let oldToken = ProcessStartToken(sec: 6000, usec: 1)
    let newToken = ProcessStartToken(sec: 6005, usec: 2)
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driver.setAlive(oldPID, token: oldToken)

    driver.onTerminate = { pid, _, d in
      d.markExited(pid)
      d.instances = []
      return true
    }
    driver.onLaunch = { attempt, _, d in
      if attempt == 1 {
        return GeminiLaunchOutcome(
          succeeded: false,
          exitCode: 1,
          detail: "LSOpenURLsWithRole() failed with error -600"
        )
      }
      d.setAlive(newPID, token: newToken)
      d.instances = [GeminiRunningInstance(pid: newPID, isTerminated: false, startToken: newToken)]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertEqual(result.phase, .succeeded)
    XCTAssertEqual(result.newPID, newPID)
    XCTAssertEqual(result.launchAttempts, 2)
    XCTAssertEqual(driver.focusRefreshCount, 2, "Must refresh focus guard before each launch attempt")
    XCTAssertTrue(driver.sleepLog.contains(1.0), "Should apply retry backoff after failed attempt 1")
  }

  func testLaunchConfirmRequiresRunningInstanceEntryNotJustAlivePID() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 80001
    let transientPID: pid_t = 80002
    let durablePID: pid_t = 80003
    let oldToken = ProcessStartToken(sec: 7000, usec: 1)
    let transientToken = ProcessStartToken(sec: 7002, usec: 2)
    let durableToken = ProcessStartToken(sec: 7004, usec: 3)
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driver.setAlive(oldPID, token: oldToken)

    driver.onTerminate = { pid, _, d in
      d.markExited(pid)
      d.instances = []
      return true
    }
    driver.onLaunch = { attempt, _, d in
      if attempt == 1 {
        // PID disappears from runningInstances() during settle even if kernel entry lingered.
        d.setAlive(transientPID, token: transientToken)
        d.instances = [
          GeminiRunningInstance(pid: transientPID, isTerminated: false, startToken: transientToken)
        ]
        d.onTick = { _, inner in
          inner.instances = []
        }
        return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
      }
      d.onTick = nil
      d.setAlive(durablePID, token: durableToken)
      d.instances = [
        GeminiRunningInstance(pid: durablePID, isTerminated: false, startToken: durableToken)
      ]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: testConfig).restart()
    XCTAssertTrue(result.succeeded)
    XCTAssertEqual(result.newPID, durablePID)
    XCTAssertEqual(result.launchAttempts, 2)
  }

  func testOverallBudgetStopsRetriesEarlyAndHandsOffToPendingTracker() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 85001
    let oldToken = ProcessStartToken(sec: 7500, usec: 1)
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driver.setAlive(oldPID, token: oldToken)

    let tightBudgetConfig = GeminiRestartConfig(
      gracefulExitTimeout: 15.0,
      forceTerminateOnTimeout: true,
      forceExitTimeout: 4.0,
      postExitSettleSeconds: 0.8,
      maxLaunchAttempts: 3,
      launchCommandTimeout: 5.0,
      launchConfirmTimeout: 5.0,
      postLaunchSettleSeconds: 0.6,
      retryBackoffSeconds: [1.0, 2.0],
      pollInterval: 0.5,
      overallBudgetSeconds: 22.0
    )

    // Exit takes full 15s + force exit immediately -> ~15.8s spent, leaving ~6.2s budget.
    driver.onTerminate = { _, _, _ in true }
    driver.onLaunch = { _, _, _ in
      // Launch exits 0 but no new PID appears -> burns ~5s confirm wait -> remaining budget < backoff.
      GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }

    let result = GeminiAppRestarter(driver: driver, config: tightBudgetConfig).restart()
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.phase, .relaunchExhausted)
    XCTAssertTrue(result.oldProcessExited)
    XCTAssertEqual(result.launchAttempts, 1, "Must stop retrying once overall budget is nearly spent")
    XCTAssertLessThanOrEqual(result.totalDurationSeconds, tightBudgetConfig.overallBudgetSeconds + 1.0)
    XCTAssertTrue(result.lastError?.contains("overall restart budget") == true)
  }

  func testRelaunchOnlyAndAlreadyUpShortCircuit() {
    // Already-up short-circuit: fresh instance already running -> succeeds with 0 open calls.
    let driverAlreadyUp = FakeGeminiRestartDriver()
    let freshPID: pid_t = 86002
    let freshToken = ProcessStartToken(sec: 7600, usec: 1)
    driverAlreadyUp.setAlive(freshPID, token: freshToken)
    driverAlreadyUp.instances = [
      GeminiRunningInstance(pid: freshPID, isTerminated: false, startToken: freshToken)
    ]
    let resUp = GeminiAppRestarter(driver: driverAlreadyUp, config: testConfig).relaunchOnly(
      excludingPIDs: [86001], maxAttempts: 1)
    XCTAssertTrue(resUp.succeeded)
    XCTAssertEqual(resUp.newPID, freshPID)
    XCTAssertEqual(driverAlreadyUp.launchCallCount, 0)

    // Normal relaunchOnly path: launches in background and confirms new PID.
    let driverLaunch = FakeGeminiRestartDriver()
    driverLaunch.onLaunch = { _, _, d in
      d.setAlive(freshPID, token: freshToken)
      d.instances = [
        GeminiRunningInstance(pid: freshPID, isTerminated: false, startToken: freshToken)
      ]
      return GeminiLaunchOutcome(succeeded: true, exitCode: 0, detail: nil)
    }
    let resLaunch = GeminiAppRestarter(driver: driverLaunch, config: testConfig).relaunchOnly(
      excludingPIDs: [86001], maxAttempts: 1)
    XCTAssertTrue(resLaunch.succeeded)
    XCTAssertEqual(resLaunch.newPID, freshPID)
    XCTAssertEqual(driverLaunch.launchCallCount, 1)
  }

  func testRelaunchRetriesExhaustedReportsStructuredFailure() {
    let driver = FakeGeminiRestartDriver()
    let oldPID: pid_t = 90001
    let oldToken = ProcessStartToken(sec: 8000, usec: 1)
    driver.instances = [GeminiRunningInstance(pid: oldPID, isTerminated: false, startToken: oldToken)]
    driver.setAlive(oldPID, token: oldToken)

    driver.onTerminate = { pid, _, d in
      d.markExited(pid)
      d.instances = []
      return true
    }
    driver.onLaunch = { _, _, _ in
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

  func testRunBoundedSubprocessTimeoutAndLargePipeOutputNoDeadlock() {
    // 1. Timeout enforcement: /bin/sleep 5 must terminate promptly within ~0.3s.
    let t0 = ProcessInfo.processInfo.systemUptime
    let timeoutRes = runBoundedSubprocess(
      executableURL: URL(fileURLWithPath: "/bin/sleep"),
      arguments: ["5"],
      timeoutSeconds: 0.25
    )
    let elapsed = ProcessInfo.processInfo.systemUptime - t0
    XCTAssertFalse(timeoutRes.succeeded)
    XCTAssertEqual(timeoutRes.exitCode, -2)
    XCTAssertTrue(timeoutRes.detail?.contains("timed out") == true)
    XCTAssertLessThan(elapsed, 2.5, "Timed-out child must be terminated promptly")

    // 2. >64KB stdout AND >64KB stderr concurrently must not deadlock pipe buffers.
    let pipeRes = runBoundedSubprocess(
      executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
      arguments: [
        "-c",
        "import sys; sys.stdout.write('A' * 131072); sys.stdout.flush(); sys.stderr.write('B' * 131072); sys.stderr.flush()",
      ],
      timeoutSeconds: 5.0,
      maxCaptureBytes: 1024
    )
    XCTAssertTrue(pipeRes.succeeded)
    XCTAssertEqual(pipeRes.exitCode, 0)
    XCTAssertNotNil(pipeRes.detail)
    XCTAssertLessThanOrEqual(pipeRes.detail?.utf8.count ?? 0, 2100)
  }

  func testPendingRelaunchTrackerBackoffClearExhaustionAndTTLExpiry() {
    var tracker = PendingGeminiRelaunchTracker(
      retryDelays: [10.0, 20.0, 40.0],
      maxAgeSeconds: 180.0
    )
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

    // TTL expiration: armed at 200s, checked at 380s (>= 180s later) -> not due and expires cleanly.
    tracker.arm(oldPID: 30673, reason: "idle_rss_restart", now: 200.0)
    XCTAssertFalse(tracker.isDue(now: 380.0), "Past TTL must never be due")
    XCTAssertTrue(tracker.expireIfStale(now: 380.0))
    XCTAssertFalse(tracker.isArmed)

    // Success clears immediately.
    tracker.arm(oldPID: 30673, reason: "idle_rss_restart", now: 400.0)
    XCTAssertFalse(tracker.recordAttempt(succeeded: true, now: 410.0))
    XCTAssertFalse(tracker.isArmed)
  }

  func testShouldAutoRestartGeminiSafetyGates() {
    XCTAssertTrue(
      shouldAutoRestartGemini(
        rssMB: 3500, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
        cooldownElapsed: true
      )
    )
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 5000, thresholdMB: 3072, activeCount: 1, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
        cooldownElapsed: true
      )
    )
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 5000, thresholdMB: 3072, activeCount: 0, queuedCount: 1,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
        cooldownElapsed: true
      )
    )
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 5000, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: true, hasDraft: false,
        cooldownElapsed: true
      )
    )
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 5000, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: true,
        cooldownElapsed: true
      )
    )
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
    let freezeLimit = QueueWatchdogPolicy.default.serialQueueFreezeSeconds
    let requiredTickHeadroom = 15.0

    // 1. Overall restart budget leaves >= 15s headroom for the rest of tick().
    XCTAssertLessThanOrEqual(
      cfg.overallBudgetSeconds,
      freezeLimit - requiredTickHeadroom,
      "overallBudgetSeconds must leave >= 15s headroom below SerialQueueWatchdog freeze threshold"
    )

    // 2. Even if an in-progress final attempt's command + post-launch settle completes right at the
    //    budget boundary, worst-case bounded overrun stays strictly below freezeLimit.
    let maxBoundedOverrun =
      cfg.overallBudgetSeconds + cfg.launchCommandTimeout + cfg.postLaunchSettleSeconds
    XCTAssertLessThan(
      maxBoundedOverrun,
      freezeLimit,
      "Bounded worst-case restart including launchCommandTimeout + postLaunchSettleSeconds must stay below freezeLimit"
    )

    // 3. Verify the unbounded formula (including launchCommandTimeout + postLaunchSettleSeconds
    //    per attempt) would exceed freezeLimit without overallBudgetSeconds, confirming the budget
    //    guard is load-bearing, while still allowing exit + settle + >= 1 full launch confirmation.
    let backoffSum = (1..<cfg.maxLaunchAttempts).reduce(0.0) { $0 + cfg.backoff(forFailedAttempt: $1) }
    let unboundedWorstCase =
      cfg.gracefulExitTimeout
      + (cfg.forceTerminateOnTimeout ? cfg.forceExitTimeout : 0)
      + cfg.postExitSettleSeconds
      + Double(cfg.maxLaunchAttempts)
        * (cfg.launchCommandTimeout + cfg.launchConfirmTimeout + cfg.postLaunchSettleSeconds)
      + backoffSum
    XCTAssertGreaterThan(unboundedWorstCase, cfg.overallBudgetSeconds)
    XCTAssertGreaterThanOrEqual(
      cfg.overallBudgetSeconds,
      cfg.gracefulExitTimeout + (cfg.forceTerminateOnTimeout ? cfg.forceExitTimeout : 0)
        + cfg.postExitSettleSeconds + cfg.launchConfirmTimeout,
      "overallBudgetSeconds must cover exit wait + settle + at least one launch confirmation window"
    )
  }
}
