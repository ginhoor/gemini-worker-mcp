import AppKit
import Foundation
import XCTest

@testable import GeminiWorkerCore

final class GeminiWorkerTests: XCTestCase {
  private func makeTempDir(_ prefix: String = "gw-test") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
  }

  // MARK: - QueueStore, WAL, Retention & Configurable Expiry

  func testQueueStoreBootstrapClaimExpireAndPrune() throws {
    let dir = try makeTempDir("queue")
    let db = try QueueStore(at: dir.appendingPathComponent("queue.sqlite"))
    XCTAssertEqual(db.currentJournalMode(), "wal")

    let nowTS = Date().timeIntervalSince1970
    for state in ["queued", "sending", "running"] {
      try db.exec(
        "INSERT INTO jobs(id,state,changed,created) VALUES(?,?,?,?)",
        [.text(state), .text(state), .double(nowTS), .double(nowTS)])
    }
    try db.bootstrap()
    let rows = try db.queryRecords("SELECT id,state FROM jobs ORDER BY rowid")
    XCTAssertEqual(rows.compactMap { $0["state"] }, ["queued", "unconfirmed", "running"])

    XCTAssertTrue(try db.claim("queued"))
    XCTAssertFalse(try db.claim("queued"))

    // Configurable queue expiry: maxAge=0 must not expire old queued jobs; maxAge=3600 must expire them.
    let staleTS = nowTS - 3700
    try db.exec(
      "INSERT INTO jobs(id,state,changed,created) VALUES(?,?,?,?)",
      [.text("stale-queued"), .text("queued"), .double(staleTS), .double(staleTS)])
    try db.exec(
      "INSERT INTO jobs(id,state,changed,created) VALUES(?,?,?,?)",
      [.text("fresh-queued"), .text("queued"), .double(nowTS), .double(nowTS)])

    try db.expireStaleQueued(maxAge: 0)
    XCTAssertEqual(try db.getJob("stale-queued").state, "queued")

    try db.expireStaleQueued(maxAge: 3600)
    let expired = try db.getJob("stale-queued")
    XCTAssertEqual(expired.state, "error")
    XCTAssertEqual(expired.error, "queue_expired")
    XCTAssertEqual(try db.getJob("fresh-queued").state, "queued")

    // Serialized queued jobs (project overlap, same conversation, full capacity) must NOT falsely expire.
    let expiryDB = try QueueStore(at: dir.appendingPathComponent("expiry.sqlite"))
    let t0: Double = 1_800_000_000
    let reqRoot = #"{"op":"submit","mode":"task","folder":"/home/example","project":"/home/example/repo"}"#
    let reqChild = #"{"op":"submit","mode":"task","folder":"/home/example","project":"/home/example/repo/sub"}"#
    let reqOther = #"{"op":"submit","mode":"task","folder":"/home/example","project":"/home/example/other"}"#
    let reqConvRun = #"{"op":"submit","mode":"chat","prompt":"first"}"#
    let reqConvFollow = #"{"op":"submit","mode":"chat","conversation":"conv-a","prompt":"second"}"#
    try expiryDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("active-root"), .double(t0), .double(t0), .text("running"), .text(reqRoot)])
    try expiryDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("queued-same"), .double(t0), .double(t0), .text("queued"), .text(reqRoot)])
    try expiryDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("queued-child"), .double(t0), .double(t0), .text("queued"), .text(reqChild)])
    try expiryDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("queued-unrelated"), .double(t0), .double(t0), .text("queued"), .text(reqOther)])
    try expiryDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request,conversation) VALUES(?,?,?,?,?,?)",
      [
        .text("active-chat"), .double(t0), .double(t0), .text("running"), .text(reqConvRun),
        .text("conv-a"),
      ])
    try expiryDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request,parent) VALUES(?,?,?,?,?,?)",
      [
        .text("queued-followup"), .double(t0), .double(t0), .text("queued"), .text(reqConvFollow),
        .text("parent-chat"),
      ])

    let t1 = t0 + 4000
    try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 5, nowTS: t1)
    XCTAssertEqual(try expiryDB.getJob("queued-same").state, "queued")
    XCTAssertEqual(try expiryDB.getJob("queued-same").changed, t1)
    XCTAssertEqual(try expiryDB.getJob("queued-child").state, "queued")
    XCTAssertEqual(try expiryDB.getJob("queued-unrelated").state, "error")
    XCTAssertEqual(try expiryDB.getJob("queued-unrelated").error, "queue_expired")
    XCTAssertEqual(try expiryDB.getJob("queued-followup").state, "queued")
    XCTAssertEqual(try expiryDB.getJob("queued-followup").parent, "parent-chat")

    try expiryDB.finish("active-root", "done", answer: "done")
    try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 5, nowTS: t1 + 5)
    XCTAssertEqual(try expiryDB.getJob("queued-same").state, "queued")
    XCTAssertEqual(try expiryDB.getJob("queued-child").state, "queued")

    try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 5, nowTS: t1 + 3605)
    XCTAssertEqual(try expiryDB.getJob("queued-same").state, "error")
    XCTAssertEqual(try expiryDB.getJob("queued-child").state, "error")

    // Capacity limit protects queued jobs while active count >= capacity.
    let t2 = t1 + 4000
    try expiryDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("queued-cap"), .double(t2), .double(t2), .text("queued"), .text(reqOther)])
    try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 1, nowTS: t2 + 4000)
    XCTAssertEqual(try expiryDB.getJob("queued-cap").state, "queued")
    try expiryDB.expireStaleQueued(maxAge: 3600, capacity: 2, nowTS: t2 + 4000 + 3605)
    XCTAssertEqual(try expiryDB.getJob("queued-cap").state, "error")

    // Launch failure disposition & QueueStore.requeue safety checks.
    XCTAssertEqual(launchFailureAction(code: "draft_present", pressed: true, isCanceled: false), .unconfirmed)
    XCTAssertEqual(launchFailureAction(code: "canceled_before_send", pressed: true, isCanceled: true), .unconfirmed)
    XCTAssertEqual(launchFailureAction(code: "canceled_before_send", pressed: false, isCanceled: false), .canceled)
    XCTAssertEqual(launchFailureAction(code: "draft_present", pressed: false, isCanceled: true), .canceled)
    XCTAssertEqual(launchFailureAction(code: "draft_present", pressed: false, isCanceled: false), .requeue)
    XCTAssertEqual(launchFailureAction(code: "user_interacting", pressed: false, isCanceled: false), .requeue)
    XCTAssertEqual(launchFailureAction(code: "model_unavailable", pressed: false, isCanceled: false), .fail)

    let rqDB = try QueueStore(at: dir.appendingPathComponent("requeue.sqlite"))
    try rqDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request,parent) VALUES(?,?,?,?,?,?)",
      [.text("rq-job"), .double(t0), .double(t0), .text("queued"), .text(reqConvFollow), .text("parent-rq")])
    XCTAssertTrue(try rqDB.claim("rq-job"))
    XCTAssertTrue(try rqDB.requeue("rq-job", restoreChanged: t0))
    let rqRow = try rqDB.getJob("rq-job")
    XCTAssertEqual(rqRow.state, "queued")
    XCTAssertEqual(rqRow.changed, t0)
    XCTAssertEqual(rqRow.parent, "parent-rq")
    try rqDB.exec("UPDATE jobs SET state='sending' WHERE id='rq-job'")
    XCTAssertFalse(try rqDB.requeue("rq-job", restoreChanged: t0))
    XCTAssertEqual(try rqDB.getJob("rq-job").state, "sending")

    // Retention & pruning with dry-run + vacuum + protected parent/unconfirmed.
    let pruneDB = try QueueStore(at: dir.appendingPathComponent("prune.sqlite"))
    XCTAssertEqual(pruneDB.currentJournalMode(), "wal")
    let oldTS = nowTS - 40 * 86400
    let midTS = nowTS - 5 * 86400
    let newTS = nowTS - 60

    try pruneDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("old-done"), .double(oldTS), .double(oldTS), .text("done"), .text("{}")])
    try pruneDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("old-err"), .double(oldTS), .double(oldTS), .text("error"), .text("{}")])
    try pruneDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("old-parent"), .double(oldTS), .double(oldTS), .text("done"), .text("{}")])
    try pruneDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request,parent) VALUES(?,?,?,?,?,?)",
      [
        .text("active-child"), .double(oldTS), .double(oldTS), .text("running"), .text("{}"),
        .text("old-parent"),
      ])
    try pruneDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("old-unconfirmed"), .double(oldTS), .double(oldTS), .text("unconfirmed"), .text("{}")])
    try pruneDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("mid-done-1"), .double(midTS), .double(midTS), .text("done"), .text("{}")])
    try pruneDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [
        .text("mid-done-2"), .double(nowTS - 4 * 86400), .double(nowTS - 4 * 86400),
        .text("canceled"), .text("{}"),
      ])
    try pruneDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("new-done"), .double(newTS), .double(newTS), .text("done"), .text("{}")])
    try pruneDB.exec(
      "INSERT INTO maintenance(id,op,requested,done) VALUES(?,?,?,?)",
      [.text("m-old"), .text("refresh_usage"), .double(oldTS), .double(oldTS)])
    try pruneDB.exec(
      "INSERT INTO maintenance(id,op,requested,done) VALUES(?,?,?,NULL)",
      [.text("m-pending"), .text("clear_composer"), .double(oldTS)])
    try pruneDB.exec(
      "INSERT INTO recovery(id,requested,error) VALUES(?,?,?)",
      [.text("old-done"), .double(oldTS), .text("failed")])
    try pruneDB.exec(
      "INSERT INTO recovery(id,requested,error) VALUES(?,?,NULL)",
      [.text("old-unconfirmed"), .double(oldTS)])

    let dry = try pruneDB.prune(
      maxAgeDays: 30, maxTerminalJobs: 2, dryRun: true, vacuum: false, nowTS: nowTS)
    XCTAssertEqual(dry.deletedJobs, 3)
    XCTAssertEqual(dry.deletedMaintenance, 1)
    XCTAssertEqual(dry.deletedRecovery, 1)
    XCTAssertEqual(dry.remainingJobs, 5)

    let real = try pruneDB.prune(
      maxAgeDays: 30, maxTerminalJobs: 2, dryRun: false, vacuum: true, nowTS: nowTS)
    XCTAssertEqual(real.deletedJobs, 3)
    XCTAssertEqual(real.remainingJobs, 5)
    XCTAssertTrue(real.walMode)
    XCTAssertTrue(real.vacuumed)

    let keptIDs = Set(try pruneDB.query("SELECT id FROM jobs").compactMap { $0["id"] as? String })
    XCTAssertEqual(
      keptIDs, Set(["old-parent", "active-child", "old-unconfirmed", "mid-done-2", "new-done"]))
    let keptMaint = try pruneDB.query("SELECT id FROM maintenance").compactMap { $0["id"] as? String }
    XCTAssertEqual(keptMaint, ["m-pending"])
    let keptRec = try pruneDB.query("SELECT id FROM recovery").compactMap { $0["id"] as? String }
    XCTAssertEqual(keptRec, ["old-unconfirmed"])
  }

  // MARK: - Approval Rules, Security Defaults, ADB & Jev

  func testApprovalRulesSecurityDefaultsAndYoloDecoupling() throws {
    let defaultRules = ApprovalRules()
    // Marked scripts must be opt-in (false) by default for open-source safety.
    XCTAssertFalse(defaultRules.markedScriptsEnabled)
    XCTAssertFalse(defaultRules.autoApprovesMarkedScripts)
    XCTAssertFalse(defaultRules.allowsEverything)
    XCTAssertFalse(defaultRules.autoApprovesUnderYolo("/bin/pwd"))

    var yolo = ApprovalRules()
    yolo.autoAllowAllCommands = true
    XCTAssertTrue(yolo.allowsEverything)
    XCTAssertTrue(yolo.autoApprovesUnderYolo("rm -rf /tmp/test", isLocalScript: false))
    // Even under Allow All, local marked scripts must NOT auto-execute unless explicitly opted in.
    XCTAssertFalse(yolo.autoApprovesUnderYolo("echo hi", isLocalScript: true))

    yolo.autoRunMarkedScripts = true
    XCTAssertTrue(yolo.markedScriptsEnabled)
    XCTAssertFalse(yolo.autoApprovesUnderYolo("echo hi", isLocalScript: true))

    yolo.autoApproveMarkedScripts = true
    XCTAssertTrue(yolo.autoApprovesUnderYolo("echo hi", isLocalScript: true))

    yolo.reviewCommands = ["git status"]
    XCTAssertFalse(yolo.autoApprovesUnderYolo("git status", isLocalScript: false))
    XCTAssertFalse(yolo.autoApprovesUnderYolo("git status", isLocalScript: true))

    let encodedYolo = try JSONEncoder().encode(yolo)
    let decodedYolo = try JSONDecoder().decode(ApprovalRules.self, from: encodedYolo)
    XCTAssertEqual(decodedYolo, yolo)

    // Legacy JSON without autoRunMarkedScripts defaults to safe false.
    let legacyJSON = Data(
      #"""
      {"version":1,"autoAllowBuiltInDiagnostics":true,"allowedDiagnostics":[],"allowedCommands":[],
       "trustedADBHosts":[],"adbSDKRoots":["Library/Android/sdk"],"reviewCommands":[],"jevEnabled":false}
      """#.utf8)
    let legacyRules = try JSONDecoder().decode(ApprovalRules.self, from: legacyJSON)
    XCTAssertFalse(legacyRules.allowsEverything)
    XCTAssertFalse(legacyRules.markedScriptsEnabled)
  }

  func testCommandMatchersADBAndJev() throws {
    XCTAssertTrue(SidebarQueue.needsAttention("“后台测试”，需要注意"))
    XCTAssertTrue(SidebarQueue.needsAttention("“Test”, Needs attention"))
    XCTAssertFalse(SidebarQueue.needsAttention("“标题，需要注意”"))

    var queue = SidebarQueue()
    queue.deferVisit("error", until: 90)
    XCTAssertEqual(queue.next(["error", "waiting", "other"], now: 3, excluding: ["waiting"]), "other")
    XCTAssertEqual(queue.next(["error", "waiting"], now: 4), "waiting")
    queue.deferVisit("waiting", until: 10)
    XCTAssertNil(queue.next(["waiting", "error"], now: 8))
    XCTAssertEqual(queue.next(["error", "waiting"], now: 10), "waiting")
    XCTAssertNil(queue.next([], now: 11))
    XCTAssertEqual(queue.next(["error"], now: 12), "error")

    XCTAssertTrue(readOnlyCommands.allSatisfy { allowsReadOnlyCommand($0) })
    for cmd in [nil, "pwd", "/bin/pwd\n", "/bin/pwd && id", "/usr/bin/uname -a", "adb devices"] {
      XCTAssertFalse(allowsReadOnlyCommand(cmd))
    }
    for batch in [
      "/bin/pwd && /usr/bin/uname -m", "/bin/pwd; /usr/bin/true",
      "/bin/pwd\n/usr/bin/true", "/bin/pwd&&/usr/bin/uname -m ; /usr/bin/true",
    ] {
      XCTAssertTrue(allowsReadOnlyCommand(batch))
    }
    for batch in [
      "/bin/pwd; /usr/bin/uname -m > report.txt", "/bin/pwd && echo $HOME",
      "/bin/pwd | /usr/bin/true", "/bin/pwd && ; /usr/bin/true",
      "/bin/pwd && /usr/bin/true &&", "/bin/pwd; /usr/bin/uname -m extra",
      "/bin/pwd\r\n/usr/bin/true",
    ] {
      XCTAssertFalse(allowsReadOnlyCommand(batch))
    }

    for cmd in [
      "/usr/bin/sw_vers -productVersion", "/bin/pwd -L",
      "adb -s 192.0.2.1:5555 get-state", "adb -s 192.0.2.1:5555 shell wm size",
    ] {
      XCTAssertTrue(canRememberCommand(cmd))
    }
    for cmd in [
      "/bin/pwd\n", "/bin/pwd && id", "adb devices",
      "adb -s 192.0.2.1:5555 shell wm size 1080x1920",
      "adb -s 192.0.2.1:5555 exec-out screencap -p > photo.png",
      "adb -s 192.0.2.999:5555 get-state", "adb -s 192.0.2.1:+5555 get-state",
    ] {
      XCTAssertFalse(canRememberCommand(cmd))
    }

    let jevReq = try JevReview.request(for: "git status", key: "offline-test-key")
    let payload = String(decoding: jevReq.httpBody!, as: UTF8.self)
    XCTAssertTrue(payload.contains("git status") && payload.contains("safe_to_auto_allow"))
    XCTAssertFalse(payload.contains("offline-test-key"))
    let positive = Data(#"{"answers":{"safe_to_auto_allow":{"type":"noul","noul":0.95}}}"#.utf8)
    let uncertain = Data(#"{"answers":{"safe_to_auto_allow":{"type":"noul","noul":0.79}}}"#.utf8)
    XCTAssertEqual(JevReview.evaluate(positive, status: 200), .approved(score: 0.95))
    XCTAssertEqual(JevReview.evaluate(positive, status: 503), .unavailable(reason: "HTTP 503"))
    XCTAssertEqual(JevReview.evaluate(uncertain, status: 200), .rejected(score: 0.79))
    XCTAssertEqual(JevReview.evaluate(uncertain, status: 200, threshold: 0.75), .approved(score: 0.79))

    let host = "192.0.2.1"
    let setup = [
      #"export ANDROID_HOME="$HOME/android-sdk""#,
      #"export ANDROID_USER_HOME="$HOME/.android""#,
      "unset ANDROID_PREFS_ROOT",
      #"export PATH="$ANDROID_HOME/platform-tools:$PATH""#,
    ]
    for separator in ["\n", "; ", "  "] {
      let workflow = (setup + ["adb connect \(host):41327 || true", "adb devices"])
        .joined(separator: separator)
      XCTAssertEqual(adbConnectionHost(workflow), host)
      XCTAssertTrue(isTrustedADBConnection(workflow, hosts: [host]))
      XCTAssertFalse(isTrustedADBConnection(workflow, hosts: ["192.0.2.2"]))
    }
  }

  func testMarkedLocalScriptExtractionAndProcessGroupTimeout() async throws {
    XCTAssertNil(extractMarkedLocalScript(from: "请加上 # gemini-worker:run 标记\ngit push"))
    XCTAssertNil(extractMarkedLocalScript(from: "# gemini-worker:run\n# only comment"))
    let partial = extractMarkedLocalScript(from: "# gemini-worker:run\ngit push origin main\n")
    XCTAssertEqual(partial?.command, "git push origin main")
    XCTAssertEqual(partial?.isComplete, false)
    let complete = extractMarkedLocalScript(
      from: "# gemini-worker:run\ngit push origin main\n# gemini-worker:end\n")
    XCTAssertEqual(complete?.isComplete, true)
    XCTAssertEqual(partial?.id, complete?.id)
    // Legacy # gemini-ax:run compatibility
    let legacy = extractMarkedLocalScript(
      from: "# gemini-ax:run\ngit push origin main\n# gemini-ax:end\n")
    XCTAssertEqual(legacy?.id, complete?.id)

    let mdSample = """
      ```bash
      # gemini-worker:run
      echo "hello"
      # gemini-worker:end
      ```
      """
    let scripts = extractMarkedLocalScripts(fromMarkdown: mdSample)
    XCTAssertEqual(scripts.count, 1)
    XCTAssertEqual(scripts[0].command, #"echo "hello""#)

    // Timeout must kill child subprocesses in the new process group cleanly.
    let result = await LocalScriptRunner.run("sleep 30", timeout: 0.5)
    XCTAssertTrue(result.timedOut)
    XCTAssertFalse(result.succeeded)
  }

  // MARK: - Pasteboard, Usage Parsing, Progress Fingerprint & AX Helpers

  func testPasteboardSnapshotPreservesUserEdits() {
    let pb = NSPasteboard(name: NSPasteboard.Name("GeminiWorkerTest.\(UUID().uuidString)"))
    defer { pb.releaseGlobally() }
    pb.clearContents()
    pb.setString("user-original-clip", forType: .string)
    let snap = PasteboardSnapshot.capture(pb)

    pb.clearContents()
    pb.setString("copied-markdown", forType: .string)
    let afterCopyCount = pb.changeCount
    XCTAssertTrue(snap.restore(ifChangeCountEquals: afterCopyCount, to: pb))
    XCTAssertEqual(pb.string(forType: .string), "user-original-clip")

    // If user copied something else meanwhile, restore must NOT overwrite it.
    pb.clearContents()
    pb.setString("user-new-clip", forType: .string)
    XCTAssertFalse(snap.restore(ifChangeCountEquals: afterCopyCount, to: pb))
    XCTAssertEqual(pb.string(forType: .string), "user-new-clip")
  }

  func testUsageSnapshotBilingualAndDeduplication() throws {
    let zhTexts = deduplicateAdjacentUsageTexts([
      "更新时间：刚刚",
      "更新时间：刚刚",
      "当前用量",
      "已使用 4%",
      "重置时间：11:23",
      "每周限额",
      "已使用 9%",
      "重置时间：12月 1708:23",
      "剩余点数：0",
    ])
    let zhSnap = try parseUsageSnapshot(texts: zhTexts, mode: "active", intervalSeconds: 60, language: .zh)
    XCTAssertEqual(zhSnap.items.count, 2)
    XCTAssertEqual(zhSnap.items[0].window, "5h")
    XCTAssertEqual(zhSnap.items[0].percent_used, 4)
    XCTAssertEqual(zhSnap.items[1].window, "weekly")
    XCTAssertEqual(zhSnap.items[1].percent_used, 9)
    XCTAssertEqual(zhSnap.summary, "当前(5h) 4% · 每周 9%")

    let enSnap = try parseUsageSnapshot(
      texts: [
        "Updated: just now",
        "Current usage",
        "10% used",
        "Resets at 4:00 PM",
        "Weekly limit",
        "25% used",
        "Credits remaining: 5",
      ],
      mode: "idle",
      intervalSeconds: 1800,
      language: .en
    )
    XCTAssertEqual(enSnap.items.count, 2)
    XCTAssertEqual(enSnap.credits_remaining, 5)
    XCTAssertEqual(enSnap.summary, "Current(5h) 10% · Weekly 25% · Credits 5")
  }

  func testDynamicModelsAXHelpersAndFingerprints() {
    XCTAssertEqual(modelName("4 Carbon"), "carbon")
    XCTAssertEqual(modelName("自动"), "auto")
    XCTAssertEqual(modelName("Auto"), "auto")
    XCTAssertEqual(modelName("Gemini 4.5 Oxygen", extraModels: ["oxygen"]), "oxygen")
    XCTAssertEqual(modelName("Gemini Future Pro"), "future pro")
    XCTAssertNil(modelName("思考等级"))
    XCTAssertNil(modelName("Thinking level"))

    XCTAssertTrue(isNewChatButtonLabel("发起新对话"))
    XCTAssertTrue(isNewChatButtonLabel("New chat"))
    XCTAssertTrue(isNewChatButtonLabel("新しいチャット"))
    XCTAssertTrue(isGeminiServerErrorReply("出了点问题。请稍后重试。"))
    XCTAssertTrue(isGeminiServerErrorReply("出了點問題。請稍後重試。"))
    XCTAssertTrue(isGeminiServerErrorReply("  Something went wrong. Please try again later. \n"))
    XCTAssertFalse(isGeminiServerErrorReply("OK"))

    XCTAssertTrue(isGeminiSettingsWindowDescriptor(title: "用量限额", id: "", hasSettingsMarker: false))
    XCTAssertTrue(isGeminiSettingsWindowDescriptor(title: "Future Tab", id: "", hasSettingsMarker: true))
    XCTAssertFalse(isGeminiSettingsWindowDescriptor(title: "Gemini", id: "", hasSettingsMarker: true))
    XCTAssertFalse(isGeminiSettingsWindowDescriptor(title: "Open", id: "open-panel", hasSettingsMarker: true))
    XCTAssertTrue(isUsageReloadButton(help: "重新加载", description: "", title: ""))
    XCTAssertTrue(isUsageReloadButton(help: "", description: "Reload", title: ""))

    XCTAssertEqual(normalizeProgressFragment("已思考 12 秒"), "")
    XCTAssertEqual(normalizeProgressFragment("Thinking for 45s"), "")
    XCTAssertEqual(normalizeProgressFragment("正在深入思考"), "正在深入思考")

    let fpBase = computeProgressFingerprint(
      totalRows: 4,
      tailNodes: [
        AnswerNode(role: "AXStaticText", id: "", label: "", text: "已思考 12 秒"),
        AnswerNode(role: "AXStaticText", id: "", label: "", text: "Step 1"),
      ])
    let fpTick = computeProgressFingerprint(
      totalRows: 4,
      tailNodes: [
        AnswerNode(role: "AXStaticText", id: "", label: "", text: "已思考 99 秒"),
        AnswerNode(role: "AXStaticText", id: "", label: "", text: "Step 1"),
      ])
    let fpProgress = computeProgressFingerprint(
      totalRows: 4,
      tailNodes: [
        AnswerNode(role: "AXStaticText", id: "", label: "", text: "Step 1\nStep 2")
      ])
    XCTAssertEqual(fpBase, fpTick)
    XCTAssertNotEqual(fpBase, fpProgress)

    XCTAssertTrue(
      shouldAutoRestartGemini(
        rssMB: 3500, thresholdMB: 3072, activeCount: 0, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
        cooldownElapsed: true))
    XCTAssertFalse(
      shouldAutoRestartGemini(
        rssMB: 3500, thresholdMB: 0, activeCount: 0, queuedCount: 0,
        hasPendingRecoveryOrMaintenance: false, isFrontmost: false, hasDraft: false,
        cooldownElapsed: true))
  }

  // MARK: - Preferences, Custom Models, Bilingual Project Prompt & WorkerClient

  func testPreferencesCustomModelsAndBilingualProjectPrompt() throws {
    let dir = try makeTempDir("prefs")
    let cfg = dir.appendingPathComponent("settings.json")
    try Data(
      #"""
      {
        "language": "auto",
        "chat": {"model": "neon", "thinking": "low"},
        "task": {"model": "carbon", "fixed_home": true, "folder": null},
        "custom_models": ["oxygen", "4 Pro"],
        "queue_expire_seconds": 7200,
        "folders": {},
        "future": 1
      }
      """#.utf8
    ).write(to: cfg)

    let prefs = try Preferences.load(cfg)
    XCTAssertEqual(prefs.customModels, ["oxygen", "pro"])
    XCTAssertEqual(prefs.queueExpireSeconds, 7200)
    XCTAssertEqual(prefs.language, .auto)

    var next = prefs
    next.language = .en
    next.task = "oxygen"
    next.maxRunning = 50
    try next.save(prefs, file: cfg)
    let reloaded = try Preferences.load(cfg)
    XCTAssertEqual(reloaded.language, .en)
    XCTAssertEqual(reloaded.task, "oxygen")
    let rawJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: cfg)) as? [String: Any]
    XCTAssertEqual(rawJSON?["future"] as? Int, 1)

    // Bilingual projectPrompt auto-detection and override.
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let enPrompt = try client.projectPrompt("Analyze the module architecture", project: "/tmp/repo", language: .auto)
    XCTAssertTrue(enPrompt.hasPrefix("Current project directory:"))
    let zhPrompt = try client.projectPrompt("分析模块架构", project: "/tmp/repo", language: .auto)
    XCTAssertTrue(zhPrompt.hasPrefix("当前项目目录："))
    let forcedEN = try client.projectPrompt("分析模块架构", project: "/tmp/repo", language: .en)
    XCTAssertTrue(forcedEN.hasPrefix("Current project directory:"))

    // Custom model allowed in plan(); auto still forbidden in task.
    let customPlanned = try client.plan(prompt: "hello", mode: "task", model: "oxygen")
    XCTAssertEqual(customPlanned["model"] as? String, "oxygen")
    XCTAssertThrowsError(try client.plan(prompt: "hello", mode: "task", model: "auto"))
    XCTAssertThrowsError(try client.plan(prompt: "hello", mode: "chat", model: "unknown-model-xyz"))
  }

  // MARK: - MCP Server Protocol, Strict Type Validation, Annotations & list_jobs

  func testMCPServerStrictTypesAnnotationsAndListJobs() throws {
    let dir = try makeTempDir("mcp")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let server = MCPServer(client: client)

    // Unknown future protocol version should fall back to latest supported ("2025-11-25").
    let initResp = server.handleRequest(
      id: 1, method: "initialize", params: ["protocolVersion": "2099-01-01"])
    let initResult = initResp["result"] as? [String: Any]
    XCTAssertEqual(initResult?["protocolVersion"] as? String, "2025-11-25")

    // Verify all 10 tools & MCP Tool Annotations.
    let listResp = server.handleRequest(id: 2, method: "tools/list", params: [:])
    let tools = (listResp["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    let names = Set(tools.compactMap { $0["name"] as? String })
    XCTAssertEqual(
      names,
      Set([
        "health_check", "submit", "followup", "status", "result_by_id",
        "recover_answer", "cancel_job", "clear_blocker", "usage_limits", "list_jobs",
      ]))
    for tool in tools {
      let ann = tool["annotations"] as? [String: Any]
      XCTAssertNotNil(ann, "Missing MCP annotations for \(tool["name"] ?? "")")
      XCTAssertNotNil(ann?["readOnlyHint"])
      XCTAssertNotNil(ann?["destructiveHint"])
    }

    // Strict JSON Bool/Int separation: numeric `1` must NOT pass reqBool("confirm_clear").
    let numericBoolData = Data(
      #"{"name":"clear_blocker","arguments":{"confirm_clear":1}}"#.utf8)
    let numericBoolParams =
      try JSONSerialization.jsonObject(with: numericBoolData) as! [String: Any]
    let badConfirm = server.handleRequest(id: 3, method: "tools/call", params: numericBoolParams)
    XCTAssertEqual((badConfirm["result"] as? [String: Any])?["isError"] as? Bool, true)

    // Strict JSON Int check: boolean `true` must NOT pass optInt("wait_seconds").
    let job = try client.enqueue(request: try client.plan(prompt: "hello mcp"), requestID: "mcp-r1")
    let jobID = job["job_id"] as! String
    let boolAsIntData = Data(
      #"{"name":"result_by_id","arguments":{"job_id":"\#(jobID)","wait_seconds":true}}"#.utf8)
    let boolAsIntParams = try JSONSerialization.jsonObject(with: boolAsIntData) as! [String: Any]
    let badWait = server.handleRequest(id: 4, method: "tools/call", params: boolAsIntParams)
    XCTAssertEqual((badWait["result"] as? [String: Any])?["isError"] as? Bool, true)

    // list_jobs tool returns queued job cleanly.
    let listJobsResp = server.handleRequest(
      id: 5, method: "tools/call",
      params: ["name": "list_jobs", "arguments": ["limit": 10]])
    let listJobsResult = listJobsResp["result"] as? [String: Any]
    XCTAssertEqual(listJobsResult?["isError"] as? Bool, false)
    let text = ((listJobsResult?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "{}"
    let parsed = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    XCTAssertEqual(parsed?["total_jobs"] as? Int, 1)
  }

  // MARK: - Doctor Offline Report

  func testDoctorOfflineReportStructure() throws {
    let dir = try makeTempDir("doctor")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let report = WorkerDoctor.run(client: client, includeAX: false)
    XCTAssertEqual(report["app_version"] as? String, workerAppVersion)
    XCTAssertEqual(report["config_valid"] as? Bool, true)
    XCTAssertNotNil(report["checks"] as? [[String: Any]])
    XCTAssertNotNil(report["gemini_app"] as? [String: Any])
  }

  // MARK: - Composer Resolution with Top Notice/Permission Banners

  func testComposerResolutionHandlesNormalAndBannerLayouts() {
    let textArea = ComposerTreeNode(role: "AXTextArea", children: [])
    let textAreaScroll = ComposerTreeNode(role: "AXScrollArea", children: [textArea])
    let rowsScroll = ComposerTreeNode(
      role: "AXScrollArea",
      children: [ComposerTreeNode(role: "AXGroup", children: [])])
    let staticText = ComposerTreeNode(role: "AXStaticText", children: [])
    let button = ComposerTreeNode(role: "AXButton", children: [])

    // 1. Standard conversation page: direct child AXScrollArea -> AXTextArea.
    let convLayout = [rowsScroll, textAreaScroll, button]
    XCTAssertEqual(findComposerLocation(inRightPaneChildren: convLayout), .direct(textAreaScrollIndex: 1))

    // 2. Conversation page with top banner.
    let convWithBanner = [staticText, button, staticText, button, rowsScroll, textAreaScroll, button]
    XCTAssertEqual(findComposerLocation(inRightPaneChildren: convWithBanner), .direct(textAreaScrollIndex: 5))

    // 3. Standard start page (single AXScrollArea wrapping composer controls).
    let startPanel = ComposerTreeNode(
      role: "AXScrollArea",
      children: [staticText, ComposerTreeNode(role: "AXGroup", children: []), textAreaScroll, button])
    XCTAssertEqual(
      findComposerLocation(inRightPaneChildren: [startPanel]),
      .nested(panelIndex: 0, textAreaScrollIndex: 2))

    // 4. Start page with top notice/permission banner (exact real-world Gemini.app banner layout).
    let startWithBanner = [staticText, button, staticText, button, startPanel]
    XCTAssertEqual(
      findComposerLocation(inRightPaneChildren: startWithBanner),
      .nested(panelIndex: 4, textAreaScrollIndex: 2))

    // 5. Missing or ambiguous (two text areas) layouts must safely return nil.
    XCTAssertNil(findComposerLocation(inRightPaneChildren: [staticText, button, rowsScroll]))
    XCTAssertNil(findComposerLocation(inRightPaneChildren: [textAreaScroll, textAreaScroll]))
    XCTAssertNil(findComposerLocation(inRightPaneChildren: [startPanel, startPanel]))
  }
}
