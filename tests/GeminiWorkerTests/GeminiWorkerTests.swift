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

    // Configurable queue expiry: default 600s (10m) unblocked, 1800s (30m) serialized total cap;
    // maxAge=0 must not expire unblocked queued jobs.
    XCTAssertEqual(Preferences.defaultQueueExpireSeconds, 600)
    XCTAssertEqual(Preferences.defaultSerializedQueueExpireSeconds, 1800)
    let staleTS = nowTS - 650
    try db.exec(
      "INSERT INTO jobs(id,state,changed,created) VALUES(?,?,?,?)",
      [.text("stale-queued"), .text("queued"), .double(staleTS), .double(staleTS)])
    try db.exec(
      "INSERT INTO jobs(id,state,changed,created) VALUES(?,?,?,?)",
      [.text("fresh-queued"), .text("queued"), .double(nowTS), .double(nowTS)])

    try db.expireStaleQueued(maxAge: 0)
    XCTAssertEqual(try db.getJob("stale-queued").state, "queued")

    let expiredRes = try db.expireStaleQueued()
    XCTAssertEqual(expiredRes.unblocked, 1)
    XCTAssertEqual(expiredRes.serialized, 0)
    let expired = try db.getJob("stale-queued")
    XCTAssertEqual(expired.state, "error")
    XCTAssertEqual(expired.error, "queue_expired")
    XCTAssertEqual(try db.getJob("fresh-queued").state, "queued")

    // Serialized queued jobs (project overlap, same conversation, full capacity) survive past
    // the 10m unblocked timeout while active predecessors run, yet still expire at the 30m hard cap.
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

    // At t0 + 700s (> 600s unblocked, < 1800s serialized cap): unrelated expires, serialized jobs survive & refresh.
    let t1 = t0 + 700
    let step1 = try expiryDB.expireStaleQueued(maxAge: 600, serializedMaxAge: 1800, capacity: 5, nowTS: t1)
    XCTAssertEqual(step1.unblocked, 1)
    XCTAssertEqual(step1.serialized, 0)
    XCTAssertEqual(try expiryDB.getJob("queued-same").state, "queued")
    XCTAssertEqual(try expiryDB.getJob("queued-same").changed, t1)
    XCTAssertEqual(try expiryDB.getJob("queued-child").state, "queued")
    XCTAssertEqual(try expiryDB.getJob("queued-unrelated").state, "error")
    XCTAssertEqual(try expiryDB.getJob("queued-unrelated").error, "queue_expired")
    XCTAssertEqual(try expiryDB.getJob("queued-followup").state, "queued")
    XCTAssertEqual(try expiryDB.getJob("queued-followup").parent, "parent-chat")

    // Once active-root finishes, queued-same/child do NOT immediately expire at t1 + 5,
    // but DO expire once unblocked wait exceeds 600s (t1 + 605).
    try expiryDB.finish("active-root", "done", answer: "done")
    try expiryDB.expireStaleQueued(maxAge: 600, serializedMaxAge: 1800, capacity: 5, nowTS: t1 + 5)
    XCTAssertEqual(try expiryDB.getJob("queued-same").state, "queued")
    XCTAssertEqual(try expiryDB.getJob("queued-child").state, "queued")

    try expiryDB.expireStaleQueued(maxAge: 600, serializedMaxAge: 1800, capacity: 5, nowTS: t1 + 605)
    XCTAssertEqual(try expiryDB.getJob("queued-same").state, "error")
    XCTAssertEqual(try expiryDB.getJob("queued-child").state, "error")
    // Meanwhile queued-followup (still blocked by active-chat) stays alive at 1305s (< 1800s),
    // then expires once total wait since created exceeds 1800s (t0 + 1805).
    XCTAssertEqual(try expiryDB.getJob("queued-followup").state, "queued")
    let stepCap = try expiryDB.expireStaleQueued(
      maxAge: 600, serializedMaxAge: 1800, capacity: 5, nowTS: t0 + 1805)
    XCTAssertEqual(stepCap.serialized, 1)
    XCTAssertEqual(try expiryDB.getJob("queued-followup").state, "error")
    XCTAssertEqual(try expiryDB.getJob("queued-followup").error, "queue_expired")
    XCTAssertNil(try expiryDB.getJob("queued-followup").parent)

    // Capacity limit protects queued jobs past 10m while active count >= capacity,
    // obeys serializedMaxAge=0 (unlimited) when explicitly disabled, and expires once unblocked.
    let t2 = t0 + 4000
    try expiryDB.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,?,?,?,?)",
      [.text("queued-cap"), .double(t2), .double(t2), .text("queued"), .text(reqOther)])
    try expiryDB.expireStaleQueued(maxAge: 600, serializedMaxAge: 0, capacity: 1, nowTS: t2 + 4000)
    XCTAssertEqual(try expiryDB.getJob("queued-cap").state, "queued")
    try expiryDB.expireStaleQueued(maxAge: 600, serializedMaxAge: 0, capacity: 2, nowTS: t2 + 4000 + 605)
    XCTAssertEqual(try expiryDB.getJob("queued-cap").state, "error")

    // Watch composerBlockerGrace avoids racing daemon 600s expiry at the exact same second.
    XCTAssertEqual(
      WorkerClient.effectiveComposerBlockerGrace(baseGrace: 600.0, queueExpireSeconds: 600), 615.0)
    XCTAssertEqual(
      WorkerClient.effectiveComposerBlockerGrace(baseGrace: 0.25, queueExpireSeconds: 600), 0.25)
    XCTAssertEqual(
      WorkerClient.effectiveComposerBlockerGrace(baseGrace: 600.0, queueExpireSeconds: 3600), 600.0)
    XCTAssertEqual(
      WorkerClient.effectiveComposerBlockerGrace(baseGrace: 600.0, queueExpireSeconds: 0), 600.0)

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

  // MARK: - Approval Rules, Security Defaults & Sidebar Queue

  func testApprovalRulesSecurityDefaultsAndYoloDecoupling() throws {
    let defaultRules = ApprovalRules()
    // Marked scripts must be opt-in (false) by default for open-source safety.
    XCTAssertFalse(defaultRules.markedScriptsEnabled)
    XCTAssertFalse(defaultRules.autoApprovesMarkedScripts)
    XCTAssertFalse(defaultRules.allowsEverything)
    XCTAssertFalse(defaultRules.autoApprovesGeminiCard())
    XCTAssertFalse(defaultRules.autoApprovesUnderYolo("/bin/pwd"))
    XCTAssertFalse(defaultRules.autoApprovesUnderYolo("git status"))

    var yolo = ApprovalRules()
    yolo.autoAllowAllCommands = true
    XCTAssertTrue(yolo.allowsEverything)
    XCTAssertTrue(yolo.autoApprovesGeminiCard())
    // Pure pass-through: zero secondary content filtering on Gemini inline cards,
    // regardless of command contents, empty command text, or legacy reviewCommands entries.
    yolo.reviewCommands = ["git status"]
    for cmd in [
      "", "git status", "rm -rf /tmp/test", "cat .env",
      "cat ~/.ssh/config", "cat ~/.ssh/id_rsa", "cat .git/config",
      "cat ~/Library/Application Support/Gemini Worker/rules.json",
    ] {
      XCTAssertTrue(yolo.autoApprovesUnderYolo(cmd, isLocalScript: false), "Expected pass-through for \(cmd)")
    }
    // Even under Allow All, local marked scripts must NOT auto-execute unless explicitly opted in.
    XCTAssertFalse(yolo.autoApprovesUnderYolo("echo hi", isLocalScript: true))

    yolo.autoRunMarkedScripts = true
    XCTAssertTrue(yolo.markedScriptsEnabled)
    XCTAssertFalse(yolo.autoApprovesUnderYolo("echo hi", isLocalScript: true))

    yolo.autoApproveMarkedScripts = true
    XCTAssertTrue(yolo.autoApprovesUnderYolo("echo hi", isLocalScript: true))
    XCTAssertTrue(yolo.autoApprovesUnderYolo("git status", isLocalScript: true))

    let encodedYolo = try JSONEncoder().encode(yolo)
    let decodedYolo = try JSONDecoder().decode(ApprovalRules.self, from: encodedYolo)
    XCTAssertEqual(decodedYolo, yolo)

    // Legacy JSON with old fields decodes cleanly and preserves compatibility without enforcing secondary validation.
    let legacyJSON = Data(
      #"""
      {"version":1,"autoAllowBuiltInDiagnostics":true,"allowedDiagnostics":["/bin/pwd"],"allowedCommands":["git status"],
       "trustedADBHosts":["192.0.2.1"],"adbSDKRoots":["Library/Android/sdk"],"reviewCommands":["rm -rf /"],"jevEnabled":true}
      """#.utf8)
    var legacyRules = try JSONDecoder().decode(ApprovalRules.self, from: legacyJSON)
    XCTAssertFalse(legacyRules.allowsEverything)
    XCTAssertFalse(legacyRules.autoApprovesGeminiCard())
    XCTAssertFalse(legacyRules.markedScriptsEnabled)

    var prefs = ApprovalPreferences(rules: legacyRules, backgroundVisits: true)
    XCTAssertFalse(prefs.allowAll)
    prefs.allowAll = true
    prefs.markedScripts = true
    prefs.autoApproveMarkedScripts = false
    XCTAssertTrue(prefs.ruleFieldsChanged(from: ApprovalPreferences(rules: legacyRules, backgroundVisits: true)))
    prefs.apply(to: &legacyRules)
    XCTAssertTrue(legacyRules.autoApprovesGeminiCard())
    XCTAssertTrue(legacyRules.markedScriptsEnabled)
    XCTAssertFalse(legacyRules.autoApprovesMarkedScripts)
    XCTAssertEqual(legacyRules.reviewCommands, ["rm -rf /"])
    XCTAssertEqual(legacyRules.allowedCommands, ["git status"])
    XCTAssertEqual(legacyRules.trustedADBHosts, ["192.0.2.1"])
    XCTAssertEqual(legacyRules.jevEnabled, true)
    // Legacy reviewCommands still does NOT block Gemini pass-through.
    XCTAssertTrue(legacyRules.autoApprovesUnderYolo("rm -rf /", isLocalScript: false))
  }

  func testSidebarQueueAndAttentionMatchers() throws {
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
    XCTAssertEqual(prefs.serializedQueueExpireSeconds, Preferences.defaultSerializedQueueExpireSeconds)
    XCTAssertEqual(prefs.language, .auto)

    var next = prefs
    next.language = .en
    next.task = "oxygen"
    next.maxRunning = 15
    next.serializedQueueExpireSeconds = 2400
    try next.save(prefs, file: cfg)
    let reloaded = try Preferences.load(cfg)
    XCTAssertEqual(reloaded.language, .en)
    XCTAssertEqual(reloaded.task, "oxygen")
    XCTAssertEqual(reloaded.maxRunning, 15)
    XCTAssertEqual(reloaded.serializedQueueExpireSeconds, 2400)
    let rawJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: cfg)) as? [String: Any]
    XCTAssertEqual(rawJSON?["future"] as? Int, 1)

    // Legacy settings with max_running > 15 clamp cleanly to 15 instead of throwing config_error;
    // invalid values <= 0 still throw config_error.
    let legacyCfg = dir.appendingPathComponent("legacy_settings.json")
    try Data(
      #"""
      {
        "chat": {"model": "carbon"},
        "task": {"model": "carbon"},
        "max_running": 50
      }
      """#.utf8
    ).write(to: legacyCfg)
    let legacyPrefs = try Preferences.load(legacyCfg)
    XCTAssertEqual(legacyPrefs.maxRunning, 15)

    let zeroCfg = dir.appendingPathComponent("zero_settings.json")
    try Data(
      #"""
      {
        "chat": {"model": "carbon"},
        "task": {"model": "carbon"},
        "max_running": 0
      }
      """#.utf8
    ).write(to: zeroCfg)
    XCTAssertThrowsError(try Preferences.load(zeroCfg))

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

    // Verify all 14 tools (13 model-facing + 1 app-only worker_ui_action) & MCP Tool Annotations.
    let listResp = server.handleRequest(id: 2, method: "tools/list", params: [:])
    let tools = (listResp["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    let names = Set(tools.compactMap { $0["name"] as? String })
    XCTAssertEqual(
      names,
      Set([
        "health_check", "submit", "generate_image", "generate_video", "followup", "status",
        "result_by_id", "recover_answer", "cancel_job", "answer_question", "clear_blocker",
        "usage_limits", "list_jobs", "worker_ui_action",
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

  // MARK: - SEP-1865 MCP App Panel & Client Action Contract

  func testMCPAppPanelResourcesStructuredContentAndReadOnlyScope() throws {
    let dir = try makeTempDir("mcp-app")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let server = MCPServer(client: client)

    let initResp = server.handleRequest(
      id: 1, method: "initialize", params: ["protocolVersion": "2025-11-25"])
    let initResult = initResp["result"] as? [String: Any]
    let caps = initResult?["capabilities"] as? [String: Any]
    XCTAssertNotNil(caps?["resources"] as? [String: Any])
    let instructions = initResult?["instructions"] as? String ?? ""
    XCTAssertTrue(instructions.contains("watch_command"))
    XCTAssertTrue(instructions.contains("IMMEDIATELY"))
    XCTAssertTrue(instructions.contains("clear_blocker"))

    // Busy job includes watch_command & immediate-watch next_step; unconfirmed includes anti-resend next_step.
    let submitted = try client.enqueue(
      request: try client.plan(prompt: "long work"), requestID: "watch-hint-1")
    let subJobID = try XCTUnwrap(submitted["job_id"] as? String)
    XCTAssertTrue((submitted["watch_command"] as? String ?? "").contains("watch \(subJobID)"))
    let subNextStep = submitted["next_step"] as? String ?? ""
    XCTAssertTrue(subNextStep.contains("background"))
    XCTAssertTrue(subNextStep.contains("IMMEDIATELY"))

    let unconfHint = WorkerClient.nextStepHint(
      state: "unconfirmed", error: "runner_interrupted_check_gemini", waitReason: nil,
      hasBlocker: false, watchCommand: nil)
    XCTAssertTrue((unconfHint ?? "").contains("recover_answer"))
    XCTAssertNil(
      WorkerClient.nextStepHint(
        state: "done", error: nil, waitReason: nil, hasBlocker: false, watchCommand: nil))

    let resList = server.handleRequest(id: 2, method: "resources/list", params: [:])
    let resources = (resList["result"] as? [String: Any])?["resources"] as? [[String: Any]] ?? []
    XCTAssertEqual(resources.count, 1)
    XCTAssertEqual(resources.first?["uri"] as? String, MCPAppUI.panelURI)
    XCTAssertEqual(resources.first?["mimeType"] as? String, MCPAppUI.mimeType)

    let resRead = server.handleRequest(
      id: 3, method: "resources/read", params: ["uri": MCPAppUI.panelURI])
    let contents = (resRead["result"] as? [String: Any])?["contents"] as? [[String: Any]] ?? []
    let html = contents.first?["text"] as? String ?? ""
    XCTAssertTrue(html.contains("ui/initialize"))
    XCTAssertTrue(html.contains("2026-01-26"))
    XCTAssertTrue(html.contains("ui/notifications/size-changed"))
    XCTAssertTrue(html.contains("clear_blocker"))

    let missingRead = server.handleRequest(
      id: 4, method: "resources/read", params: ["uri": "ui://unknown/panel.html"])
    XCTAssertEqual((missingRead["error"] as? [String: Any])?["code"] as? Int, -32002)

    let toolsResp = server.handleRequest(id: 5, method: "tools/list", params: [:])
    let tools = (toolsResp["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    let healthTool = tools.first { ($0["name"] as? String) == "health_check" }
    let healthMeta = healthTool?["_meta"] as? [String: Any]
    XCTAssertEqual((healthMeta?["ui"] as? [String: Any])?["resourceUri"] as? String, MCPAppUI.panelURI)
    XCTAssertNotNil(healthMeta?["com.google.antigravity/ui"] as? [String: Any])

    // Read-only scope filters tools/list and blocks mutating calls with -32003.
    let roList = server.handleRequest(id: 6, method: "tools/list", params: [:], readOnlyOnly: true)
    let roTools = (roList["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    let roNames = Set(roTools.compactMap { $0["name"] as? String })
    XCTAssertEqual(roNames, MCPServer.readOnlyToolNames)
    XCTAssertFalse(roNames.contains("submit"))

    let blockedSubmit = server.handleRequest(
      id: 7,
      method: "tools/call",
      params: ["name": "submit", "arguments": ["prompt": "blocked"]],
      readOnlyOnly: true
    )
    XCTAssertEqual((blockedSubmit["error"] as? [String: Any])?["code"] as? Int, -32003)

    // StructuredContent returned alongside text content for list_jobs.
    let lj = server.handleRequest(
      id: 8, method: "tools/call", params: ["name": "list_jobs", "arguments": ["limit": 5]])
    let ljRes = lj["result"] as? [String: Any]
    XCTAssertEqual((ljRes?["structuredContent"] as? [String: Any])?["total_jobs"] as? Int, 1)

    // Client action contract mapping.
    XCTAssertEqual(
      WorkerClient.recommendedClientAction(
        state: "unconfirmed", error: "runner_interrupted_check_gemini", waitReason: nil,
        hasBlocker: false),
      "recover_or_inspect_do_not_resend")
    XCTAssertEqual(
      WorkerClient.recommendedClientAction(
        state: "error", error: "stalled_timeout", waitReason: nil, hasBlocker: false),
      "inspect_workspace_before_retry")
    XCTAssertEqual(
      WorkerClient.recommendedClientAction(
        state: "queued", error: nil, waitReason: "project_overlap", hasBlocker: false),
      "wait_or_use_disjoint_subdirectories")
    XCTAssertEqual(
      WorkerClient.recommendedClientAction(
        state: "queued", error: nil, waitReason: "worker_blocked", hasBlocker: true),
      "ask_user_before_clear_blocker")
    XCTAssertEqual(
      WorkerClient.recommendedClientAction(
        state: "running", error: nil, waitReason: nil, hasBlocker: true),
      "ask_user_before_clear_blocker")
    XCTAssertEqual(
      WorkerClient.recommendedClientAction(
        state: "running", error: nil, waitReason: nil, hasBlocker: false),
      "watch_or_wait")

    // Running job treats composer draft_present as silent queue-wait (no hard blocker),
    // ignores paused (which only pauses queued dispatch), and still surfaces hard UI blockers.
    let lockFD = Darwin.open(
      dir.appendingPathComponent("runner.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    XCTAssertGreaterThanOrEqual(lockFD, 0)
    XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)
    defer {
      flock(lockFD, LOCK_UN)
      close(lockFD)
    }

    let db = try QueueStore(inDataDir: dir)
    try db.exec("UPDATE jobs SET state='running' WHERE id=?", [.text(subJobID)])
    try Data(#"{"state":"draft_present","running":1,"queued":0}"#.utf8)
      .write(to: dir.appendingPathComponent("ready.json"))
    let draftWaitRunning = try client.result(jobID: subJobID, waitSeconds: 0, includeAnswer: false)
    XCTAssertNil(draftWaitRunning["blocked_reason"])
    XCTAssertEqual(draftWaitRunning["wait_reason"] as? String, "draft_present")
    XCTAssertEqual(draftWaitRunning["client_action"] as? String, "watch_or_wait")

    try Data(#"{"state":"need_one_gemini_window","running":1,"queued":0}"#.utf8)
      .write(to: dir.appendingPathComponent("ready.json"))
    let blockedRunning = try client.result(jobID: subJobID, waitSeconds: 0, includeAnswer: false)
    XCTAssertEqual(blockedRunning["worker_state"] as? String, "need_one_gemini_window")
    XCTAssertNotNil(blockedRunning["blocked_reason"] as? String)
    XCTAssertEqual(blockedRunning["client_action"] as? String, "ask_user_before_clear_blocker")

    try Data(#"{"state":"paused","running":1,"queued":0}"#.utf8)
      .write(to: dir.appendingPathComponent("ready.json"))
    let pausedRunning = try client.result(jobID: subJobID, waitSeconds: 0, includeAnswer: false)
    XCTAssertNil(pausedRunning["blocked_reason"])
    XCTAssertEqual(pausedRunning["client_action"] as? String, "watch_or_wait")

    // Running cancel persists cancel_requested across status/result_by_id/watch and explains blocked Stop semantics.
    let cancelPending = try client.cancel(jobID: subJobID)
    XCTAssertEqual(cancelPending["state"] as? String, "running")
    XCTAssertEqual(cancelPending["cancel_requested"] as? Bool, true)
    XCTAssertTrue((cancelPending["next_step"] as? String ?? "").contains("Stop"))

    let statusWhileCancelPending = try client.result(
      jobID: subJobID, waitSeconds: 0, includeAnswer: false)
    XCTAssertEqual(statusWhileCancelPending["cancel_requested"] as? Bool, true)

    try Data(#"{"state":"switch_failed","running":1,"queued":0}"#.utf8)
      .write(to: dir.appendingPathComponent("ready.json"))
    let blockedCancelStatus = try client.result(
      jobID: subJobID, waitSeconds: 0, includeAnswer: false)
    XCTAssertEqual(blockedCancelStatus["cancel_requested"] as? Bool, true)
    XCTAssertEqual(blockedCancelStatus["client_action"] as? String, "ask_user_before_clear_blocker")
    let blockedCancelHint = blockedCancelStatus["next_step"] as? String ?? ""
    XCTAssertTrue(blockedCancelHint.contains("Cancel requested"))
    XCTAssertTrue(blockedCancelHint.contains("force=true"))

    let blockedWatch = try client.watch(
      jobIDs: [subJobID], pollSeconds: 0.1, maxWait: 2.0, blockerGrace: 0.1)
    XCTAssertEqual(blockedWatch["event"] as? String, "worker_blocked")
    XCTAssertEqual(blockedWatch["cancel_requested_ids"] as? [String], [subJobID])
    XCTAssertTrue((blockedWatch["next_step"] as? String ?? "").contains("Cancel requested"))
    let watchJobs = blockedWatch["jobs"] as? [[String: Any]] ?? []
    XCTAssertEqual(watchJobs.first?["cancel_requested"] as? Bool, true)

    // Finishing the job cleans up the custom dataDir's .cancel marker and clears cancel_requested.
    try db.finish(subJobID, "done", answer: "completed before stop")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: dir.appendingPathComponent(subJobID + ".cancel").path))
    let doneAfterFinish = try client.result(
      jobID: subJobID, waitSeconds: 0, includeAnswer: false)
    XCTAssertEqual(doneAfterFinish["state"] as? String, "done")
    XCTAssertNil(doneAfterFinish["cancel_requested"])
  }

  // MARK: - Quota-Saving Relay Store, Hook, Connect & Plugin Installer

  func testRelayStoreHookConnectAndPluginInstall() throws {
    let dir = try makeTempDir("relay")
    let dataDir = dir.appendingPathComponent("data", isDirectory: true)
    let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)

    // Session key normalization & persistence.
    XCTAssertEqual(RelayStore.normalizeSessionKey("Conv_123-ABC"), "conv_123-abc")
    let hashed = RelayStore.normalizeSessionKey("weird/path/with spaces")
    XCTAssertTrue(hashed.hasPrefix("s_"))
    XCTAssertEqual(hashed.count, 34)

    // Inactive session -> O(1) empty {} output.
    let inactiveIn = Data(
      #"{"conversationId":"conv-1","invocationNum":0,"lastUserInput":"hello world"}"#.utf8)
    XCTAssertTrue(RelayHook.process(stdinData: inactiveIn, dataDir: dataDir).isEmpty)

    // Slash command injects context even before relay is enabled.
    let slashIn = Data(
      #"{"conversationId":"conv-1","invocationNum":0,"lastUserInput":"/gemini-worker-relay"}"#.utf8)
    let slashOut = RelayHook.process(stdinData: slashIn, dataDir: dataDir)
    let slashSteps = slashOut["injectSteps"] as? [[String: Any]]
    let slashText = (slashSteps?.first?["systemMessage"] as? [String: Any])?["systemMessage"] as? String ?? ""
    XCTAssertTrue(slashText.contains("host_session_key='conv-1'"))

    // Enable relay & bind subagent_id + last_job_id.
    let saved = try RelayStore.update(
      sessionKey: "conv-1",
      in: dataDir,
      relayEnabled: true,
      mode: "task",
      model: "carbon",
      subagentID: "sub-999",
      lastJobID: "job-abc"
    )
    XCTAssertTrue(saved.relay_enabled)
    XCTAssertEqual(saved.subagent_id, "sub-999")
    XCTAssertEqual(saved.last_job_id, "job-abc")

    // Active relay on invocationNum=0 injects reuse hint for subagent_id.
    let activeOut = RelayHook.process(stdinData: inactiveIn, dataDir: dataDir)
    let activeSteps = activeOut["injectSteps"] as? [[String: Any]]
    let activeText = (activeSteps?.first?["systemMessage"] as? [String: Any])?["systemMessage"] as? String ?? ""
    XCTAssertTrue(activeText.contains("send_message(Recipient='sub-999'"))
    XCTAssertTrue(activeText.contains("last_job_id=job-abc"))

    // invocationNum > 0 MUST return {} to avoid re-injecting on tool rounds.
    let midTurnIn = Data(
      #"{"conversationId":"conv-1","invocationNum":2,"lastUserInput":"hello world"}"#.utf8)
    XCTAssertTrue(RelayHook.process(stdinData: midTurnIn, dataDir: dataDir).isEmpty)

    // Subagents (parentConversationId set) MUST return {} to avoid recursion.
    let subIn = Data(
      #"{"conversationId":"sub-999","parentConversationId":"conv-1","invocationNum":0,"lastUserInput":"hello"}"#.utf8
    )
    XCTAssertTrue(RelayHook.process(stdinData: subIn, dataDir: dataDir).isEmpty)

    // Claude Code UserPromptSubmit hook output format.
    let claudeIn = Data(
      #"{"hook_event_name":"UserPromptSubmit","session_id":"conv-1","prompt":"audit src/"}"#.utf8)
    let claudeOut = RelayHook.process(stdinData: claudeIn, dataDir: dataDir)
    let hookSpec = claudeOut["hookSpecificOutput"] as? [String: Any]
    XCTAssertEqual(hookSpec?["hookEventName"] as? String, "UserPromptSubmit")
    XCTAssertTrue((hookSpec?["additionalContext"] as? String ?? "").contains("Haiku"))

    // Connect --write and --remove across agy, codex, claude, cursor, opencode (simulate installed clients).
    for relDir in [".gemini/config", ".codex", ".claude", ".cursor", ".config/opencode"] {
      try FileManager.default.createDirectory(
        at: fakeHome.appendingPathComponent(relDir, isDirectory: true),
        withIntermediateDirectories: true)
    }
    for clientName in ["agy", "codex", "claude", "cursor", "opencode"] {
      let wrote = try ClientIntegration.connect(
        client: clientName, write: true, remove: false, executablePath: "/tmp/GeminiWorker",
        homeDir: fakeHome, env: [:])
      XCTAssertEqual(wrote["written"] as? Bool, true, "write failed for \(clientName)")
      let removed = try ClientIntegration.connect(
        client: clientName, write: false, remove: true, executablePath: "/tmp/GeminiWorker",
        homeDir: fakeHome, env: [:])
      XCTAssertEqual(removed["removed"] as? Bool, true, "remove failed for \(clientName)")
    }

    // Claude relay plugin install & clean uninstall.
    let installed = try ClientIntegration.installPlugin(
      target: "claude", uninstall: false, homeDir: fakeHome, executablePath: "/tmp/GeminiWorker")
    XCTAssertEqual((installed["claude"] as? [String: Any])?["installed"] as? Bool, true)
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: fakeHome.appendingPathComponent(".claude/agents/gemini-worker-relay.md").path))
    let uninstalled = try ClientIntegration.installPlugin(
      target: "claude", uninstall: true, homeDir: fakeHome, executablePath: "/tmp/GeminiWorker")
    XCTAssertEqual((uninstalled["claude"] as? [String: Any])?["uninstalled"] as? Bool, true)
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: fakeHome.appendingPathComponent(".claude/agents/gemini-worker-relay.md").path))

    // Antigravity skill deduplication: syncSharedSkill writes standalone copy only when plugin is absent,
    // and deduplicates into the plugin copy when the Antigravity plugin is installed.
    let fm = FileManager.default
    let srcSkill = dir.appendingPathComponent("SKILL.md")
    try Data("# Gemini Worker Skill\n".utf8).write(to: srcSkill)
    let agyCfgDir = fakeHome.appendingPathComponent(".gemini/config", isDirectory: true)
    try fm.createDirectory(at: agyCfgDir, withIntermediateDirectories: true)
    let standaloneSkill = agyCfgDir.appendingPathComponent("skills/gemini-worker/SKILL.md")
    let pluginSkillDir = agyCfgDir.appendingPathComponent(
      "plugins/gemini-worker/skills/gemini-worker", isDirectory: true)
    let pluginSkill = pluginSkillDir.appendingPathComponent("SKILL.md")

    let syncedNoPlugin = try WorkerClient.syncSharedSkill(homeDir: fakeHome, sourceSkillURL: srcSkill)
    XCTAssertTrue(syncedNoPlugin.contains(standaloneSkill.path))
    XCTAssertTrue(fm.fileExists(atPath: standaloneSkill.path))

    try fm.createDirectory(at: pluginSkillDir, withIntermediateDirectories: true)
    let syncedWithPlugin = try WorkerClient.syncSharedSkill(homeDir: fakeHome, sourceSkillURL: srcSkill)
    XCTAssertTrue(syncedWithPlugin.contains(pluginSkill.path))
    XCTAssertFalse(syncedWithPlugin.contains(standaloneSkill.path))
    XCTAssertTrue(fm.fileExists(atPath: pluginSkill.path))
    XCTAssertFalse(fm.fileExists(atPath: standaloneSkill.path))
  }

  func testCodexAndDSHRelayHookAndPluginLifecycle() throws {
    let dir = try makeTempDir("codex-dsh-relay")
    let dataDir = dir.appendingPathComponent("data", isDirectory: true)
    let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)

    // 1. Codex relay-hook: inactive prompt -> {}; $gemini-worker-relay trigger -> context.
    let codexInactive = Data(
      #"{"hook_event_name":"UserPromptSubmit","session_id":"codex-s1","turn_id":"t-1","prompt":"check git status"}"#.utf8
    )
    XCTAssertTrue(
      RelayHook.process(stdinData: codexInactive, dataDir: dataDir, harnessOverride: .codex).isEmpty)

    let codexDollarTrigger = Data(
      #"{"hook_event_name":"UserPromptSubmit","session_id":"codex-s1","turn_id":"t-1","prompt":"$gemini-worker-relay\ntask"}"#.utf8
    )
    let triggerOut = RelayHook.process(stdinData: codexDollarTrigger, dataDir: dataDir)
    let triggerSpec = triggerOut["hookSpecificOutput"] as? [String: Any]
    XCTAssertEqual(triggerSpec?["hookEventName"] as? String, "UserPromptSubmit")
    let triggerCtx = triggerSpec?["additionalContext"] as? String ?? ""
    XCTAssertTrue(triggerCtx.contains("harness=codex"))
    XCTAssertTrue(triggerCtx.contains("host_session_key='codex-s1'"))

    // P1-3: Codex mid-sentence $skill mention triggers context; non-relay hyphenated words must NOT trigger.
    let codexMidSentence = Data(
      #"{"hook_event_name":"UserPromptSubmit","session_id":"codex-s1","turn_id":"t-1","prompt":"请用 $gemini-worker-relay 开启省额"}"#.utf8
    )
    let midOut = RelayHook.process(stdinData: codexMidSentence, dataDir: dataDir)
    XCTAssertTrue(
      ((midOut["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String ?? "")
        .contains("host_session_key='codex-s1'"))

    for falsePositive in [
      "$gemini-worker-mcp check status",
      "/gemini-worker-status",
      "请不要误判 $gemini-worker-mcp",
      "不要误判 $gemini-worker-relay-extra",
    ] {
      let fpPayload = try JSONSerialization.data(withJSONObject: [
        "hook_event_name": "UserPromptSubmit",
        "session_id": "codex-s1",
        "turn_id": "t-1",
        "prompt": falsePositive,
      ])
      XCTAssertTrue(
        RelayHook.process(stdinData: fpPayload, dataDir: dataDir, harnessOverride: .codex).isEmpty,
        "False positive trigger for: \(falsePositive)")
    }

    // Enable Codex relay (first turn: no subagent_id yet -> spawn_agent with fork_turns='none').
    _ = try RelayStore.update(
      sessionKey: "codex-s1", in: dataDir, relayEnabled: true, mode: "task", model: "carbon")
    let codexFirstOut = RelayHook.process(stdinData: codexInactive, dataDir: dataDir)
    let codexFirstCtx =
      (codexFirstOut["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String ?? ""
    XCTAssertTrue(codexFirstCtx.contains("spawn_agent(agent_type='gemini-worker-relay', fork_turns='none'"))
    XCTAssertTrue(codexFirstCtx.contains("recover_answer"))

    // Subsequent turn with bound subagent_id -> followup_task (never send_message alone).
    _ = try RelayStore.update(
      sessionKey: "codex-s1",
      in: dataDir,
      subagentID: "/root/gemini-worker-relay",
      lastJobID: "job-c1")
    let codexReuseOut = RelayHook.process(
      stdinData: codexInactive, dataDir: dataDir, harnessOverride: .codex)
    let codexReuseCtx =
      (codexReuseOut["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String ?? ""
    XCTAssertTrue(codexReuseCtx.contains("followup_task(target='/root/gemini-worker-relay'"))
    XCTAssertTrue(codexReuseCtx.contains("last_job_id=job-c1"))

    // Subagent recursion guard for Codex (agent_id / agent_type / parent_thread_id / is_subagent).
    let codexSubByID = Data(
      #"{"hook_event_name":"UserPromptSubmit","session_id":"codex-s1","agent_id":"sub-agent-42","prompt":"run watch"}"#.utf8
    )
    XCTAssertTrue(
      RelayHook.process(stdinData: codexSubByID, dataDir: dataDir).isEmpty)
    let codexSubByRole = Data(
      #"{"hook_event_name":"UserPromptSubmit","session_id":"codex-s1","agent_type":"gemini-worker-relay","prompt":"run watch"}"#.utf8
    )
    XCTAssertTrue(
      RelayHook.process(stdinData: codexSubByRole, dataDir: dataDir, harnessOverride: .codex).isEmpty)
    let codexSubByParent = Data(
      #"{"hook_event_name":"UserPromptSubmit","session_id":"codex-s1","parent_thread_id":"root-1","prompt":"run watch"}"#.utf8
    )
    XCTAssertTrue(
      RelayHook.process(stdinData: codexSubByParent, dataDir: dataDir, harnessOverride: .codex).isEmpty)

    // 2. DSH relay-hook: active root emits DSH subagent/send_message guidance; delegation_depth > 0 returns {}.
    _ = try RelayStore.update(
      sessionKey: "dsh-s1",
      in: dataDir,
      relayEnabled: true,
      mode: "chat",
      model: "hydrogen",
      subagentID: "gemini-worker-relay",
      lastJobID: "job-d1")
    let dshActive = Data(
      #"{"dsh_session_id":"dsh-s1","prompt":"summarize architecture","delegation_depth":0}"#.utf8)
    let dshOut = RelayHook.process(stdinData: dshActive, dataDir: dataDir)
    XCTAssertEqual(dshOut["harness"] as? String, "dsh")
    XCTAssertEqual(dshOut["relay_enabled"] as? Bool, true)
    let dshCtx = dshOut["additionalContext"] as? String ?? ""
    XCTAssertTrue(dshCtx.contains("send_message(agent='gemini-worker-relay'"))
    XCTAssertTrue(dshCtx.contains("last_job_id=job-d1"))

    let dshSub = Data(
      #"{"dsh_session_id":"dsh-s1","prompt":"subagent step","delegation_depth":1}"#.utf8)
    XCTAssertTrue(RelayHook.process(stdinData: dshSub, dataDir: dataDir).isEmpty)

    // 3. Codex install-plugin: non-destructive merge into existing hooks.json, idempotency, and clean uninstall.
    let codexDir = fakeHome.appendingPathComponent(".codex", isDirectory: true)
    try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)
    let codexHooksURL = codexDir.appendingPathComponent("hooks.json")
    let existingHooks: [String: Any] = [
      "hooks": [
        "SessionStart": [
          ["hooks": [["type": "command", "command": "/usr/bin/true", "timeout": 10]]]
        ],
        "UserPromptSubmit": [
          [
            "hooks": [
              [
                "type": "command",
                "command": "/bin/sh /example/existing-hook.sh",
                "timeout": 10,
                "statusMessage": "Existing user hook",
              ]
            ]
          ],
          ["hooks": []],
        ],
      ]
    ]
    let existingHooksData = try JSONSerialization.data(
      withJSONObject: existingHooks, options: [.prettyPrinted, .sortedKeys])
    try existingHooksData.write(to: codexHooksURL)

    let codexInstalled = try ClientIntegration.installPlugin(
      target: "codex", uninstall: false, homeDir: fakeHome, executablePath: "/tmp/TestGeminiWorker",
      dataDir: dataDir)
    XCTAssertEqual((codexInstalled["codex"] as? [String: Any])?["installed"] as? Bool, true)
    let codexAgentPath = codexDir.appendingPathComponent("agents/gemini-worker-relay.toml").path
    let codexRelaySkillPath = codexDir.appendingPathComponent("skills/gemini-worker-relay/SKILL.md").path
    let codexOffSkillPath = codexDir.appendingPathComponent("skills/gemini-worker-off/SKILL.md").path
    XCTAssertTrue(fm.fileExists(atPath: codexAgentPath))
    XCTAssertTrue(fm.fileExists(atPath: codexRelaySkillPath))
    XCTAssertTrue(fm.fileExists(atPath: codexOffSkillPath))
    XCTAssertTrue(try String(contentsOfFile: codexAgentPath, encoding: .utf8).contains("/tmp/TestGeminiWorker"))

    // Repeat install must be idempotent (no duplicate hook entries; preexisting empty hooks group preserved).
    _ = try ClientIntegration.installPlugin(
      target: "codex", uninstall: false, homeDir: fakeHome, executablePath: "/tmp/TestGeminiWorker",
      dataDir: dataDir)
    let mergedHooksObj =
      try JSONSerialization.jsonObject(with: Data(contentsOf: codexHooksURL)) as? [String: Any]
    let mergedHooks = mergedHooksObj?["hooks"] as? [String: Any]
    let upsGroups = mergedHooks?["UserPromptSubmit"] as? [[String: Any]] ?? []
    XCTAssertEqual(upsGroups.count, 3, "Expected 1 preserved user hook + 1 preexisting empty group + 1 relay hook")
    XCTAssertNotNil(mergedHooks?["SessionStart"])
    let upsCommands = upsGroups.compactMap { ($0["hooks"] as? [[String: Any]])?.first?["command"] as? String }
    XCTAssertTrue(upsCommands.contains("/bin/sh /example/existing-hook.sh"))
    XCTAssertTrue(upsCommands.contains("\"/tmp/TestGeminiWorker\" relay-hook --harness codex"))

    // Uninstall removes only Gemini Worker's files & hook while preserving existing hooks (including empty group).
    let codexUninstalled = try ClientIntegration.installPlugin(
      target: "codex", uninstall: true, homeDir: fakeHome, executablePath: "/tmp/TestGeminiWorker",
      dataDir: dataDir)
    XCTAssertEqual((codexUninstalled["codex"] as? [String: Any])?["uninstalled"] as? Bool, true)
    XCTAssertFalse(fm.fileExists(atPath: codexAgentPath))
    XCTAssertFalse(fm.fileExists(atPath: codexRelaySkillPath))
    XCTAssertFalse(fm.fileExists(atPath: codexOffSkillPath))
    let postUninstallObj =
      try JSONSerialization.jsonObject(with: Data(contentsOf: codexHooksURL)) as? [String: Any]
    let postUpsGroups =
      ((postUninstallObj?["hooks"] as? [String: Any])?["UserPromptSubmit"] as? [[String: Any]]) ?? []
    XCTAssertEqual(postUpsGroups.count, 2)
    XCTAssertEqual(
      (postUpsGroups.first?["hooks"] as? [[String: Any]])?.first?["command"] as? String,
      "/bin/sh /example/existing-hook.sh")

    // P2-3: Special shell chars in executablePath are escaped safely in hooks.json and removed cleanly.
    let specialExe = #"/tmp/dir$1/"quoted"/GeminiWorker"#
    _ = try ClientIntegration.installPlugin(
      target: "codex", uninstall: false, homeDir: fakeHome, executablePath: specialExe,
      dataDir: dataDir)
    let specialHooksObj =
      try JSONSerialization.jsonObject(with: Data(contentsOf: codexHooksURL)) as? [String: Any]
    let specialUps =
      ((specialHooksObj?["hooks"] as? [String: Any])?["UserPromptSubmit"] as? [[String: Any]]) ?? []
    let specialCmds = specialUps.compactMap { ($0["hooks"] as? [[String: Any]])?.first?["command"] as? String }
    XCTAssertTrue(
      specialCmds.contains(#""/tmp/dir\$1/\"quoted\"/GeminiWorker" relay-hook --harness codex"#))
    _ = try ClientIntegration.installPlugin(
      target: "codex", uninstall: true, homeDir: fakeHome, executablePath: specialExe,
      dataDir: dataDir)

    // 4. DSH install-plugin: non-destructive merge into cordis.patch.yml, idempotency, middle-block separation,
    // comment+[] handling, and valid-YAML `[]` uninstall fallback.
    let dshDir = fakeHome.appendingPathComponent(".dsh", isDirectory: true)
    try fm.createDirectory(at: dshDir, withIntermediateDirectories: true)
    let dshPatchURL = dshDir.appendingPathComponent("cordis.patch.yml")
    let existingPatch = """
      - insert:
        - id: existing-user-plugin
          name: ./local-plugins/existing/index.mjs
      """
    try Data((existingPatch + "\n").utf8).write(to: dshPatchURL)

    let dshInstalled = try ClientIntegration.installPlugin(
      target: "dsh", uninstall: false, homeDir: fakeHome, executablePath: "/tmp/TestGeminiWorker",
      dataDir: dataDir)
    XCTAssertEqual((dshInstalled["dsh"] as? [String: Any])?["installed"] as? Bool, true)
    let dshPluginIndex = dshDir.appendingPathComponent("local-plugins/gemini-worker-relay/index.mjs").path
    let dshPluginCore = dshDir.appendingPathComponent("local-plugins/gemini-worker-relay/relay-core.mjs").path
    let dshPluginGatewayClient = dshDir.appendingPathComponent("local-plugins/gemini-worker-relay/gateway-client.mjs").path
    let dshRelaySkill = dshDir.appendingPathComponent("skills/gemini-worker-relay/SKILL.md").path
    let dshOffSkill = dshDir.appendingPathComponent("skills/gemini-worker-off/SKILL.md").path
    XCTAssertTrue(fm.fileExists(atPath: dshPluginIndex))
    XCTAssertTrue(fm.fileExists(atPath: dshPluginCore))
    XCTAssertTrue(fm.fileExists(atPath: dshPluginGatewayClient))
    XCTAssertTrue(fm.fileExists(atPath: dshRelaySkill))
    XCTAssertTrue(fm.fileExists(atPath: dshOffSkill))

    // Repeat install must be idempotent (single marker block).
    _ = try ClientIntegration.installPlugin(
      target: "dsh", uninstall: false, homeDir: fakeHome, executablePath: "/tmp/TestGeminiWorker",
      dataDir: dataDir)
    let mergedPatch = try String(contentsOf: dshPatchURL, encoding: .utf8)
    XCTAssertTrue(mergedPatch.contains("existing-user-plugin"))
    XCTAssertTrue(mergedPatch.contains("id: gemini-worker-relay"))
    XCTAssertTrue(mergedPatch.contains("./local-plugins/gemini-worker-relay/index.mjs"))
    XCTAssertEqual(
      mergedPatch.components(separatedBy: ClientIntegration.dshRelayStartMarker).count - 1, 1)

    // P1-1: Managed block sandwiched between two user entries must NEVER glue adjacent lines on reinstall or uninstall.
    let sandwichedPatch = mergedPatch + "\n- insert:\n  - id: trailing-user-plugin\n    name: ./local-plugins/trailing/index.mjs\n"
    try Data(sandwichedPatch.utf8).write(to: dshPatchURL)
    _ = try ClientIntegration.installPlugin(
      target: "dsh", uninstall: false, homeDir: fakeHome, executablePath: "/tmp/TestGeminiWorker",
      dataDir: dataDir)
    let reinstalledSandwich = try String(contentsOf: dshPatchURL, encoding: .utf8)
    XCTAssertFalse(reinstalledSandwich.contains("index.mjs- insert:"))
    XCTAssertTrue(reinstalledSandwich.contains("index.mjs\n\n- insert:\n  - id: trailing-user-plugin"))

    let dshUninstalled = try ClientIntegration.installPlugin(
      target: "dsh", uninstall: true, homeDir: fakeHome, executablePath: "/tmp/TestGeminiWorker",
      dataDir: dataDir)
    XCTAssertEqual((dshUninstalled["dsh"] as? [String: Any])?["uninstalled"] as? Bool, true)
    XCTAssertFalse(fm.fileExists(atPath: dshPluginIndex))
    XCTAssertFalse(fm.fileExists(atPath: dshPluginGatewayClient))
    XCTAssertFalse(fm.fileExists(atPath: dshRelaySkill))
    XCTAssertFalse(fm.fileExists(atPath: dshOffSkill))
    let restoredPatch = try String(contentsOf: dshPatchURL, encoding: .utf8)
    XCTAssertTrue(restoredPatch.contains("existing-user-plugin"))
    XCTAssertTrue(restoredPatch.contains("trailing-user-plugin"))
    XCTAssertFalse(restoredPatch.contains("index.mjs- insert:"))
    XCTAssertFalse(restoredPatch.contains("gemini-worker-relay"))

    // P1-2 & P0-2: `[]`, `[ ]`, `# comment\n[]\n`, and `# header\n[ ] # note\n` install cleanly & uninstall back to valid top-level `[]\n`.
    for (label, seed, expectComment) in [
      ("bare", "[]\n", false),
      ("spaced", "[ ]\n", false),
      ("commented", "# User overrides\n[]\n", true),
      ("inline-comment", "# User overrides\n[ ] # empty list\n", true),
    ] {
      try Data(seed.utf8).write(to: dshPatchURL)
      _ = try ClientIntegration.installPlugin(
        target: "dsh", uninstall: false, homeDir: fakeHome, executablePath: "/tmp/TestGeminiWorker",
        dataDir: dataDir)
      let afterInstall = try String(contentsOf: dshPatchURL, encoding: .utf8)
      XCTAssertFalse(afterInstall.contains("[]"), "[\(label)] [] should be removed before inserting block")
      XCTAssertFalse(afterInstall.contains("[ ]"), "[\(label)] [ ] should be removed before inserting block")
      XCTAssertTrue(afterInstall.contains("- insert:"), "[\(label)] expected - insert block")
      if expectComment {
        XCTAssertTrue(afterInstall.contains("# User overrides"), "[\(label)] comment should be preserved")
      }
      _ = try ClientIntegration.installPlugin(
        target: "dsh", uninstall: true, homeDir: fakeHome, executablePath: "/tmp/TestGeminiWorker",
        dataDir: dataDir)
      let afterUninstall = try String(contentsOf: dshPatchURL, encoding: .utf8)
      XCTAssertTrue(
        afterUninstall.hasSuffix("[]\n"),
        "[\(label)] uninstall must emit valid top-level YAML empty array, got: \(afterUninstall)")
      if expectComment {
        XCTAssertTrue(afterUninstall.contains("# User overrides"), "[\(label)] comment should survive uninstall")
      }
    }

    // 5. --target all installs & uninstalls all 4 targets cleanly.
    let allHome = dir.appendingPathComponent("home-all", isDirectory: true)
    try fm.createDirectory(at: allHome, withIntermediateDirectories: true)
    let allIn = try ClientIntegration.installPlugin(
      target: "all", uninstall: false, homeDir: allHome, executablePath: "/tmp/TestGeminiWorker",
      dataDir: dataDir)
    XCTAssertEqual((allIn["antigravity"] as? [String: Any])?["installed"] as? Bool, true)
    XCTAssertEqual((allIn["claude"] as? [String: Any])?["installed"] as? Bool, true)
    XCTAssertEqual((allIn["codex"] as? [String: Any])?["installed"] as? Bool, true)
    XCTAssertEqual((allIn["dsh"] as? [String: Any])?["installed"] as? Bool, true)
    let allOut = try ClientIntegration.installPlugin(
      target: "all", uninstall: true, homeDir: allHome, executablePath: "/tmp/TestGeminiWorker",
      dataDir: dataDir)
    XCTAssertEqual((allOut["antigravity"] as? [String: Any])?["uninstalled"] as? Bool, true)
    XCTAssertEqual((allOut["claude"] as? [String: Any])?["uninstalled"] as? Bool, true)
    XCTAssertEqual((allOut["codex"] as? [String: Any])?["uninstalled"] as? Bool, true)
    XCTAssertEqual((allOut["dsh"] as? [String: Any])?["uninstalled"] as? Bool, true)
    // Fresh DSH cordis.patch.yml after uninstall must remain valid YAML `[]\n`.
    let freshUninstalledPatch = try String(
      contentsOf: allHome.appendingPathComponent(".dsh/cordis.patch.yml"), encoding: .utf8)
    XCTAssertEqual(freshUninstalledPatch, "[]\n")
  }

  // MARK: - Opt-In Hardened Remote HTTP MCP Server

  private func sendRawHTTP(port: UInt16, request: String) throws -> (status: Int, headers: [String: String], body: String) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(fd, 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
    let rc = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    XCTAssertEqual(rc, 0)

    let data = Data(request.utf8)
    data.withUnsafeBytes { ptr in
      if let base = ptr.baseAddress {
        _ = Darwin.write(fd, base, data.count)
      }
    }
    var resp = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
      let n = Darwin.read(fd, &buf, buf.count)
      if n <= 0 { break }
      resp.append(contentsOf: buf[0..<n])
    }
    let text = String(decoding: resp, as: UTF8.self)
    let parts = text.components(separatedBy: "\r\n\r\n")
    let headerLines = (parts.first ?? "").components(separatedBy: "\r\n")
    let statusCode = Int(headerLines.first?.split(separator: " ").dropFirst().first ?? "0") ?? 0
    var headers: [String: String] = [:]
    for line in headerLines.dropFirst() {
      if let c = line.firstIndex(of: ":") {
        headers[line[..<c].trimmingCharacters(in: .whitespaces).lowercased()] =
          line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
      }
    }
    let body = parts.dropFirst().joined(separator: "\r\n\r\n")
    return (statusCode, headers, body)
  }

  func testRemoteMCPAuthCIDRFail2BanAndLiveServerSecurity() throws {
    let dir = try makeTempDir("remote-mcp")
    let cfgURL = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfgURL)

    // Refuses non-loopback bind without explicit allowRemoteBind.
    let client = WorkerClient(dataDir: dir, configURL: cfgURL, allowLaunch: false)
    var badOpts = RemoteMCPServerOptions()
    badOpts.host = "0.0.0.0"
    XCTAssertThrowsError(try RemoteMCPHTTPServer(client: client, options: badOpts))

    // Config init, token minting, CIDR matching, master-key query rejection & revocation.
    let (cfg, created) = try RemoteMCPConfigStore.loadOrInit(in: dir)
    XCTAssertTrue(created)
    XCTAssertEqual(cfg.path_secret.count, 32)
    XCTAssertTrue(cfg.master_key.hasPrefix("gwk_"))

    let fullTok = try RemoteMCPAuth.mintToken(
      config: cfg, ttlSeconds: 600, scope: .full, cidr: "100.64.0.0/10")
    XCTAssertNotNil(
      RemoteMCPAuth.verify(token: fullTok.token, config: cfg, clientIP: "100.100.1.5", viaQuery: false))
    XCTAssertNil(
      RemoteMCPAuth.verify(token: fullTok.token, config: cfg, clientIP: "203.0.113.5", viaQuery: false))
    // Master key allowed on header, NEVER on query string.
    XCTAssertNotNil(
      RemoteMCPAuth.verify(token: cfg.master_key, config: cfg, clientIP: "127.0.0.1", viaQuery: false))
    XCTAssertNil(
      RemoteMCPAuth.verify(token: cfg.master_key, config: cfg, clientIP: "127.0.0.1", viaQuery: true))

    // Revocation immediately invalidates JTI.
    let updatedCfg = try RemoteMCPConfigStore.revoke(jti: fullTok.jti, in: dir)
    XCTAssertNil(
      RemoteMCPAuth.verify(
        token: fullTok.token, config: updatedCfg, clientIP: "100.100.1.5", viaQuery: false))

    // Fail2Ban window & ban enforcement.
    let f2b = IPFail2Ban(windowSeconds: 300, maxFailures: 5, banSeconds: 900)
    for i in 1...4 {
      XCTAssertFalse(f2b.recordFailure("198.51.100.4", now: Double(100 + i)))
    }
    XCTAssertTrue(f2b.recordFailure("198.51.100.4", now: 105))
    XCTAssertTrue(f2b.isBanned("198.51.100.4", now: 200))
    XCTAssertFalse(f2b.isBanned("198.51.100.4", now: 1006))

    // Live ephemeral-port HTTP server tests.
    var opts = RemoteMCPServerOptions()
    opts.port = 0
    opts.idleTimeoutSeconds = 0
    let server = try RemoteMCPHTTPServer(client: client, options: opts)
    try server.start()
    let bg = DispatchQueue(label: "test.remote-mcp.loop")
    bg.async { server.serveLoop() }
    defer { server.stop() }
    let port = server.boundPort
    XCTAssertGreaterThan(port, 0)

    let tokFull = try RemoteMCPAuth.mintToken(config: updatedCfg, ttlSeconds: 600, scope: .full)
    let tokRO = try RemoteMCPAuth.mintToken(config: updatedCfg, ttlSeconds: 600, scope: .readonly)
    let path = "/\(updatedCfg.path_secret)/mcp"

    // 1. Wrong path -> silent empty 404 without Server header.
    let r404 = try sendRawHTTP(port: port, request: "GET /wrong HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    XCTAssertEqual(r404.status, 404)
    XCTAssertEqual(r404.body, "")
    XCTAssertNil(r404.headers["server"])

    // 2. Cross-origin Origin header -> 403 Forbidden.
    let rOrigin = try sendRawHTTP(
      port: port,
      request: "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://evil.example\r\nContent-Length: 2\r\n\r\n{}")
    XCTAssertEqual(rOrigin.status, 403)

    // 3. Valid initialize with full token -> 200 + Mcp-Session-Id.
    let initBody = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#
    let rInit = try sendRawHTTP(
      port: port,
      request: "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(tokFull.token)\r\nContent-Type: application/json\r\nContent-Length: \(initBody.utf8.count)\r\n\r\n\(initBody)")
    XCTAssertEqual(rInit.status, 200)
    let sid = try XCTUnwrap(rInit.headers["mcp-session-id"])

    // 4. Cross-token session hijack blocked with 403.
    let pingBody = #"{"jsonrpc":"2.0","id":2,"method":"ping","params":{}}"#
    let rHijack = try sendRawHTTP(
      port: port,
      request: "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(tokRO.token)\r\nMcp-Session-Id: \(sid)\r\nContent-Type: application/json\r\nContent-Length: \(pingBody.utf8.count)\r\n\r\n\(pingBody)")
    XCTAssertEqual(rHijack.status, 403)

    // 5. Readonly token blocks submit (-32003) and allows resources/list.
    let submitBody = #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"submit","arguments":{"prompt":"hi"}}}"#
    let rROSubmit = try sendRawHTTP(
      port: port,
      request: "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(tokRO.token)\r\nContent-Type: application/json\r\nContent-Length: \(submitBody.utf8.count)\r\n\r\n\(submitBody)")
    XCTAssertEqual(rROSubmit.status, 200)
    let roErr = try JSONSerialization.jsonObject(with: Data(rROSubmit.body.utf8)) as? [String: Any]
    XCTAssertEqual((roErr?["error"] as? [String: Any])?["code"] as? Int, -32003)

    // 6. DELETE closes session cleanly; reusing it returns 404.
    let rDel = try sendRawHTTP(
      port: port,
      request: "DELETE \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(tokFull.token)\r\nMcp-Session-Id: \(sid)\r\n\r\n")
    XCTAssertEqual(rDel.status, 204)
    let rAfterDel = try sendRawHTTP(
      port: port,
      request: "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(tokFull.token)\r\nMcp-Session-Id: \(sid)\r\nContent-Type: application/json\r\nContent-Length: \(pingBody.utf8.count)\r\n\r\n\(pingBody)")
    XCTAssertEqual(rAfterDel.status, 404)
  }

  func testSidebarSelectionSweepCooldownAndIdleProbeInterval() {
    // 1. O(1) sidebar selection via newChat + AXSelectedRows with AXVisibleRows fallback.
    XCTAssertEqual(
      resolveSidebarSelection(newChatSelected: true, selectedRowIDs: [], visibleSelectedIDs: []),
      "new")
    XCTAssertEqual(
      resolveSidebarSelection(
        newChatSelected: false,
        selectedRowIDs: ["sidebar.conversation.c_offscreen"],
        visibleSelectedIDs: []),
      "sidebar.conversation.c_offscreen")
    XCTAssertEqual(
      resolveSidebarSelection(
        newChatSelected: false,
        selectedRowIDs: ["sidebar.conversation.c_dup", "sidebar.conversation.c_dup"],
        visibleSelectedIDs: []),
      "sidebar.conversation.c_dup")
    XCTAssertEqual(
      resolveSidebarSelection(
        newChatSelected: false,
        selectedRowIDs: [],
        visibleSelectedIDs: ["sidebar.conversation.c_visible"]),
      "sidebar.conversation.c_visible")
    // Ambiguous selection (both newChat and conversation, or multiple rows, or none) -> nil.
    XCTAssertNil(
      resolveSidebarSelection(
        newChatSelected: true,
        selectedRowIDs: ["sidebar.conversation.c_1"],
        visibleSelectedIDs: []))
    XCTAssertNil(
      resolveSidebarSelection(
        newChatSelected: false,
        selectedRowIDs: ["sidebar.conversation.c_1", "sidebar.conversation.c_2"],
        visibleSelectedIDs: []))
    XCTAssertNil(
      resolveSidebarSelection(
        newChatSelected: false,
        selectedRowIDs: [],
        visibleSelectedIDs: []))

    // 2. Sidebar sweep gating prevents overlapping/back-to-back storms.
    XCTAssertFalse(
      shouldTriggerSidebarSweep(
        backgroundEnabled: false, scanInProgress: false, now: 100, lastSweepCompleted: 0,
        minInterval: 12))
    XCTAssertFalse(
      shouldTriggerSidebarSweep(
        backgroundEnabled: true, scanInProgress: true, now: 100, lastSweepCompleted: 0,
        minInterval: 12))
    XCTAssertFalse(
      shouldTriggerSidebarSweep(
        backgroundEnabled: true, scanInProgress: false, now: 111.9, lastSweepCompleted: 100,
        minInterval: 12))
    XCTAssertTrue(
      shouldTriggerSidebarSweep(
        backgroundEnabled: true, scanInProgress: false, now: 112.0, lastSweepCompleted: 100,
        minInterval: 12))

    // 3. Steady-state idle probe uses 15s interval; composer-wait with queued jobs uses 2s snappy recovery.
    XCTAssertEqual(idleProbeIntervalSeconds(state: "ready"), 15.0)
    XCTAssertEqual(idleProbeIntervalSeconds(state: "paused"), 15.0)
    XCTAssertEqual(idleProbeIntervalSeconds(state: "draft_present"), 5.0)
    XCTAssertEqual(idleProbeIntervalSeconds(state: "draft_present", hasWaiting: true), 2.0)
    XCTAssertEqual(idleProbeIntervalSeconds(state: "busy_or_draft", hasWaiting: true), 2.0)
    XCTAssertEqual(idleProbeIntervalSeconds(state: "existing_attachment", hasWaiting: true), 2.0)
    XCTAssertEqual(idleProbeIntervalSeconds(state: "user_interacting", hasWaiting: true), 2.0)
    XCTAssertEqual(idleProbeIntervalSeconds(state: "open_gemini", hasWaiting: true), 5.0)
    XCTAssertEqual(idleProbeIntervalSeconds(state: "open_gemini"), 5.0)
    XCTAssertEqual(idleProbeIntervalSeconds(state: "starting"), 5.0)
  }

  // MARK: - Version Update Detection & Local MCP Drift

  func testUpdateCheckerSemVerCacheValidationAndLocalDrift() throws {
    // 1. SemVer parsing & ordering.
    XCTAssertTrue(SemanticVersion.isNewer("3.3.0", than: "3.2.3"))
    XCTAssertTrue(SemanticVersion.isNewer("v3.10.0", than: "3.2.9"))
    XCTAssertTrue(SemanticVersion.isNewer("3.3.0", than: "3.3.0-rc.1"))
    XCTAssertFalse(SemanticVersion.isNewer("3.3.0-rc.1", than: "3.3.0"))
    XCTAssertFalse(SemanticVersion.isNewer("v3.3.0", than: "3.3.0"))
    XCTAssertFalse(SemanticVersion.isNewer("3.2.9", than: "3.3.0"))
    XCTAssertFalse(SemanticVersion.isNewer("not-a-version", than: "3.3.0"))

    // 2. Strict GitHub release URL allowlist.
    XCTAssertEqual(
      UpdateChecker.validatedReleaseURL(
        "https://github.com/ginhoor/gemini-worker-mcp/releases/tag/v3.4.0"),
      "https://github.com/ginhoor/gemini-worker-mcp/releases/tag/v3.4.0")
    XCTAssertEqual(
      UpdateChecker.validatedReleaseURL("https://evil.example.com/ginhoor/gemini-worker-mcp/v3.4.0"),
      UpdateChecker.releasesPageURL)
    XCTAssertEqual(
      UpdateChecker.validatedReleaseURL("http://github.com/ginhoor/gemini-worker-mcp/releases"),
      UpdateChecker.releasesPageURL)
    XCTAssertEqual(
      UpdateChecker.validatedReleaseURL("javascript:alert(1)"),
      UpdateChecker.releasesPageURL)

    // 3. GitHub release payload parsing rejects drafts/prereleases and sanitizes URLs.
    let draftJSON = Data(#"{"tag_name":"v9.0.0","draft":true,"prerelease":false}"#.utf8)
    XCTAssertThrowsError(try UpdateChecker.parseGitHubReleaseJSON(draftJSON, etag: nil))
    let preJSON = Data(#"{"tag_name":"v9.0.0-beta.1","draft":false,"prerelease":true}"#.utf8)
    XCTAssertThrowsError(try UpdateChecker.parseGitHubReleaseJSON(preJSON, etag: nil))
    let validJSON = Data(
      #"{"tag_name":"v9.9.9","name":"Gemini Worker v9.9.9","html_url":"https://github.com/ginhoor/gemini-worker-mcp/releases/tag/v9.9.9","published_at":"2026-12-16T00:00:00Z","draft":false,"prerelease":false}"#
        .utf8)
    let parsed = try UpdateChecker.parseGitHubReleaseJSON(validJSON, etag: "\"etag-1\"", checkedAt: 1000)
    XCTAssertEqual(parsed.latest_version, "9.9.9")
    XCTAssertEqual(parsed.etag, "\"etag-1\"")
    XCTAssertTrue(parsed.isUpdateAvailable(for: "3.3.0"))
    XCTAssertFalse(parsed.isUpdateAvailable(for: "9.9.9"))
    XCTAssertFalse(parsed.isUpdateAvailable(for: "10.0.0"))

    // 4. Auto-check due gating (24h interval + preference toggle).
    XCTAssertTrue(UpdateChecker.isAutoCheckDue(cached: nil, enabled: true, nowTS: 2000))
    XCTAssertFalse(UpdateChecker.isAutoCheckDue(cached: nil, enabled: false, nowTS: 2000))
    XCTAssertFalse(UpdateChecker.isAutoCheckDue(cached: parsed, enabled: true, nowTS: 1000 + 3600))
    XCTAssertTrue(
      UpdateChecker.isAutoCheckDue(
        cached: parsed, enabled: true, nowTS: 1000 + UpdateChecker.autoCheckInterval))

    // 5. Cache persistence (0600) + Preferences.checkForUpdates roundtrip + Doctor/Health surfacing.
    let dir = try makeTempDir("update-checker")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    var prefs = try Preferences.load(cfg)
    XCTAssertTrue(prefs.checkForUpdates)
    let origPrefs = prefs
    prefs.checkForUpdates = false
    try prefs.save(origPrefs, file: cfg)
    XCTAssertFalse(try Preferences.load(cfg).checkForUpdates)

    UpdateChecker.saveCached(parsed, inDataDir: dir)
    let loaded = try XCTUnwrap(UpdateChecker.loadCached(inDataDir: dir))
    XCTAssertEqual(loaded, parsed)

    // 6. Local MCP-vs-daemon version drift detection (zero network).
    XCTAssertNil(
      UpdateChecker.detectLocalVersionDrift(clientVersion: "3.3.0", daemonVersion: "3.3.0"))
    XCTAssertNil(
      UpdateChecker.detectLocalVersionDrift(clientVersion: "3.3.0", daemonVersion: "3.2.3"))
    let drift = try XCTUnwrap(
      UpdateChecker.detectLocalVersionDrift(clientVersion: "3.2.1", daemonVersion: "3.3.0"))
    XCTAssertEqual(drift["mcp_restart_recommended"] as? Bool, true)
    XCTAssertEqual(drift["client_version_outdated"] as? Bool, true)
    XCTAssertEqual(drift["installed_daemon_version"] as? String, "3.3.0")

    // Doctor surfaces both cached update and local drift when ready.json has a newer daemon version.
    try Data(#"{"state":"ready","version":"9.8.0","running":0,"queued":0}"#.utf8)
      .write(to: dir.appendingPathComponent("ready.json"))
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let doctor = WorkerDoctor.run(client: client, includeAX: false)
    XCTAssertEqual(doctor["mcp_restart_recommended"] as? Bool, true)
    let docUpdate = doctor["update"] as? [String: Any]
    XCTAssertEqual(docUpdate?["latest_version"] as? String, "9.9.9")
    XCTAssertEqual(docUpdate?["update_available"] as? Bool, true)

    // MCP App HTML contains both update and restart-recommended banners.
    let html = MCPAppUI.renderHTML(version: workerAppVersion)
    XCTAssertTrue(html.contains("mcp_restart_recommended"))
    XCTAssertTrue(html.contains("update_available"))
  }

  // MARK: - Idle Turn Cancellation, Force Cancel & AX Reconnect Retry

  func testIdleTurnCancelDispositionForceCancelAndAXReconnectRetry() throws {
    // 1. inspectIdleTurnDisposition immediately honors cancel when Gemini has no Stop button and no answer.
    XCTAssertEqual(
      inspectIdleTurnDisposition(
        currentOnly: false, isCanceled: true, stopIfStalled: false, progressed: true),
      .canceled)
    XCTAssertEqual(
      inspectIdleTurnDisposition(
        currentOnly: true, isCanceled: true, stopIfStalled: true, progressed: false),
      .waiting)
    XCTAssertEqual(
      inspectIdleTurnDisposition(
        currentOnly: false, isCanceled: false, stopIfStalled: true, progressed: false),
      .stalledStopped)
    XCTAssertEqual(
      inspectIdleTurnDisposition(
        currentOnly: false, isCanceled: false, stopIfStalled: false, progressed: false),
      .waiting)

    // 2. AX observer reconnect retry schedule after Gemini.app cold/auto restart.
    XCTAssertEqual(axReconnectRetryDelay(attempt: 0), 1.0)
    XCTAssertEqual(axReconnectRetryDelay(attempt: 1), 2.0)
    XCTAssertEqual(axReconnectRetryDelay(attempt: 2), 4.0)
    XCTAssertEqual(axReconnectRetryDelay(attempt: 3), 8.0)
    XCTAssertNil(axReconnectRetryDelay(attempt: 4))

    // 3. Force cancel transitions a stuck running job to canceled, clears .cancel, and prevents stale finish overwrite.
    let dir = try makeTempDir("force-cancel")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let server = MCPServer(client: client)

    let submitted = try client.enqueue(
      request: try client.plan(prompt: "zombie test"), requestID: "force-cancel-1")
    let jobID = try XCTUnwrap(submitted["job_id"] as? String)
    let db = try QueueStore(inDataDir: dir)
    try db.exec("UPDATE jobs SET state='running' WHERE id=?", [.text(jobID)])

    // Normal cancel creates .cancel and keeps running with cancel_requested=true.
    let soft = try client.cancel(jobID: jobID, force: false)
    XCTAssertEqual(soft["state"] as? String, "running")
    XCTAssertEqual(soft["cancel_requested"] as? Bool, true)
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: dir.appendingPathComponent(jobID + ".cancel").path))

    // Strict JSON type validation rejects numeric 1 for force boolean in MCP cancel_job.
    let badForceData = Data(
      #"{"name":"cancel_job","arguments":{"job_id":"\#(jobID)","force":1}}"#.utf8)
    let badForceParams = try JSONSerialization.jsonObject(with: badForceData) as! [String: Any]
    let badForceResp = server.handleRequest(id: 1, method: "tools/call", params: badForceParams)
    XCTAssertEqual((badForceResp["result"] as? [String: Any])?["isError"] as? Bool, true)

    // Force cancel immediately marks canceled, clears .cancel, and blocks stale schedule finish overwrite.
    let forced = try client.cancel(jobID: jobID, force: true)
    XCTAssertEqual(forced["state"] as? String, "canceled")
    XCTAssertEqual(forced["error"] as? String, "force_canceled")
    XCTAssertEqual(forced["force_canceled"] as? Bool, true)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: dir.appendingPathComponent(jobID + ".cancel").path))

    try db.finish(jobID, "done", answer: "late stale result", onlyFromStates: ["running"])
    let afterStaleFinish = try db.getJob(jobID)
    XCTAssertEqual(afterStaleFinish.state, "canceled")
    XCTAssertEqual(afterStaleFinish.error, "force_canceled")

    // MCP App panel includes force-cancel UI hooks.
    let html = MCPAppUI.renderHTML(version: workerAppVersion)
    XCTAssertTrue(html.contains("force: true"))
    XCTAssertTrue(html.contains("Confirm Force Cancel"))

    // 4. Gemini Task session-ended error card detection (zh-Hans, en, merged text, and zero false positives).
    let zhCrashCard = [
      AnswerNode(role: "AXStaticText", id: "", label: "出了点问题", text: "出了点问题"),
      AnswerNode(
        role: "AXStaticText", id: "",
        label: "会话异常结束。请重试，可从之前的消息重新开始对话。",
        text: "会话异常结束。请重试，可从之前的消息重新开始对话。"),
      AnswerNode(role: "AXButton", id: "", label: "返回", text: ""),
      AnswerNode(role: "AXButton", id: "", label: "重试", text: ""),
    ]
    XCTAssertTrue(isGeminiSessionEndedCard(nodes: zhCrashCard))

    let enCrashCard = [
      AnswerNode(role: "AXHeading", id: "", label: "Something went wrong", text: ""),
      AnswerNode(
        role: "AXStaticText", id: "",
        label: "The session ended unexpectedly. Please try again to restart the conversation.",
        text: ""),
      AnswerNode(role: "AXButton", id: "", label: "Back", text: ""),
      AnswerNode(role: "AXButton", id: "", label: "Retry", text: ""),
    ]
    XCTAssertTrue(isGeminiSessionEndedCard(nodes: enCrashCard))

    let mergedTextCrashCard = [
      AnswerNode(
        role: "AXStaticText", id: "",
        label: "出了点问题\n会话异常结束。请重试，可从之前的消息重新开始对话。",
        text: "")
    ]
    XCTAssertTrue(isGeminiSessionEndedCard(nodes: mergedTextCrashCard))

    // Normal completed reply discussing error strings must NEVER trigger false positive.
    let normalReplyDiscussingErrors = [
      AnswerNode(role: "AXStaticText", id: "", label: "出了点问题", text: "出了点问题"),
      AnswerNode(role: "AXStaticText", id: "", label: "会话异常结束", text: "会话异常结束"),
      AnswerNode(role: "AXButton", id: "copy-button", label: "复制回答", text: ""),
    ]
    XCTAssertFalse(isGeminiSessionEndedCard(nodes: normalReplyDiscussingErrors))

    // Long prose/code snippet mentioning the strings without an exact title or retry button must NEVER trigger.
    let longCodeMention = [
      AnswerNode(
        role: "AXStaticText", id: "",
        label: String(repeating: "// context ", count: 30) + "出了点问题 会话异常结束",
        text: "")
    ]
    XCTAssertFalse(isGeminiSessionEndedCard(nodes: longCodeMention))

    // Approval card must NEVER trigger session-ended detection.
    let approvalCard = [
      AnswerNode(role: "AXStaticText", id: "", label: "运行命令", text: ""),
      AnswerNode(role: "AXButton", id: "tab_stop_Allow", label: "Allow", text: ""),
    ]
    XCTAssertFalse(isGeminiSessionEndedCard(nodes: approvalCard))

    XCTAssertEqual(
      WorkerClient.recommendedClientAction(
        state: "error", error: "gemini_session_ended", waitReason: nil, hasBlocker: false),
      "inspect_workspace_before_retry")
    XCTAssertTrue(
      (WorkerClient.nextStepHint(
        state: "error", error: "gemini_session_ended", waitReason: nil, hasBlocker: false,
        watchCommand: nil) ?? "").contains("Inspect local workspace"))
  }

  // MARK: - Inline Permission Cards, Awaiting-Approval Watch & Partial AX Reconnect

  func testInlinePermissionCardDetectionApprovalWatchAndPartialAXReconnect() throws {
    // 1. Standard "Run command" card still matches as .command.
    let commandCardNodes = [
      CardNodeSnapshot(
        role: kAXHeadingRole, identifier: "", label: "运行命令", value: "运行命令",
        hasChildren: false, index: 0),
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "", label: "命令", value: "命令",
        hasChildren: false, index: 1),
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "", label: "/bin/pwd", value: "/bin/pwd",
        hasChildren: false, index: 2),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "tab_stop_拒绝", label: "拒绝", value: "",
        hasChildren: false, index: 3),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "tab_stop_允许", label: "允许", value: "",
        hasChildren: false, index: 4),
    ]
    let commandMatch = try XCTUnwrap(matchGeminiPromptCard(nodes: commandCardNodes))
    XCTAssertEqual(commandMatch.kind, .command)
    XCTAssertEqual(commandMatch.allowNodeIndex, 4)
    XCTAssertEqual(commandMatch.denyNodeIndex, 3)
    XCTAssertEqual(commandMatch.title, "运行命令")

    // 2. Folder/app access permission card (取消 / Allow, even without tab_stop_* IDs).
    let folderCardNodes = [
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "",
        label: "要授予对“SampleProject”的访问权限吗？",
        value: "要授予对“SampleProject”的访问权限吗？",
        hasChildren: false, index: 0),
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "",
        label: "要允许 Gemini 为完成任务而查看和控制“SampleProject”吗？",
        value: "要允许 Gemini 为完成任务而查看和控制“SampleProject”吗？",
        hasChildren: false, index: 1),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "取消", value: "",
        hasChildren: false, index: 2),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Allow", value: "",
        hasChildren: false, index: 3),
    ]
    let folderMatch = try XCTUnwrap(matchGeminiPromptCard(nodes: folderCardNodes))
    XCTAssertEqual(folderMatch.kind, .permission)
    XCTAssertEqual(folderMatch.allowNodeIndex, 3)
    XCTAssertEqual(folderMatch.denyNodeIndex, 2)
    XCTAssertEqual(folderMatch.title, "要授予对“SampleProject”的访问权限吗？")
    XCTAssertTrue((folderMatch.summary ?? "").contains("查看和控制"))

    // 3. Python/PyPI package download permission card (不允许 / Allow).
    let pypiCardNodes = [
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "",
        label: "要让 Gemini 下载 Python 软件包，以便完成此任务吗？",
        value: "要让 Gemini 下载 Python 软件包，以便完成此任务吗？",
        hasChildren: false, index: 0),
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "",
        label: "Gemini 需要从 Python 的官方软件包仓库 (PyPI) 下载经过验证的开源软件包。",
        value: "Gemini 需要从 Python 的官方软件包仓库 (PyPI) 下载经过验证的开源软件包。",
        hasChildren: false, index: 1),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "不允许", value: "",
        hasChildren: false, index: 2),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Allow", value: "",
        hasChildren: false, index: 3),
    ]
    let pypiMatch = try XCTUnwrap(matchGeminiPromptCard(nodes: pypiCardNodes))
    XCTAssertEqual(pypiMatch.kind, .permission)
    XCTAssertEqual(pypiMatch.title, "要让 Gemini 下载 Python 软件包，以便完成此任务吗？")
    XCTAssertTrue((pypiMatch.summary ?? "").contains("PyPI"))

    // 4. English permission card (Don't allow / Allow).
    let enCardNodes = [
      CardNodeSnapshot(
        role: kAXHeadingRole, identifier: "",
        label: "Let Gemini download Python packages to complete this task?",
        value: "", hasChildren: false, index: 0),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Don't allow", value: "",
        hasChildren: false, index: 1),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Allow", value: "",
        hasChildren: false, index: 2),
    ]
    let enMatch = try XCTUnwrap(matchGeminiPromptCard(nodes: enCardNodes))
    XCTAssertEqual(enMatch.kind, .permission)
    XCTAssertEqual(enMatch.title, "Let Gemini download Python packages to complete this task?")

    // 5. Exclusions prevent false positives on replies, crash cards, sheets, and composers.
    XCTAssertNil(
      matchGeminiPromptCard(
        nodes: pypiCardNodes + [
          CardNodeSnapshot(
            role: kAXButtonRole, identifier: "copy-button", label: "复制回答", value: "",
            hasChildren: false, index: 4)
        ]))
    XCTAssertNil(
      matchGeminiPromptCard(
        nodes: pypiCardNodes + [
          CardNodeSnapshot(
            role: kAXSheetRole, identifier: "", label: "", value: "",
            hasChildren: true, index: 4)
        ]))
    XCTAssertNil(
      matchGeminiPromptCard(
        nodes: pypiCardNodes + [
          CardNodeSnapshot(
            role: kAXButtonRole, identifier: "send_button", label: "发送", value: "",
            hasChildren: false, index: 4)
        ]))
    XCTAssertNil(
      matchGeminiPromptCard(nodes: [
        CardNodeSnapshot(
          role: kAXStaticTextRole, identifier: "", label: "出了点问题", value: "出了点问题",
          hasChildren: false, index: 0),
        CardNodeSnapshot(
          role: kAXButtonRole, identifier: "", label: "返回", value: "",
          hasChildren: false, index: 1),
        CardNodeSnapshot(
          role: kAXButtonRole, identifier: "", label: "重试", value: "",
          hasChildren: false, index: 2),
      ]))
    XCTAssertNil(
      matchGeminiPromptCard(nodes: [
        CardNodeSnapshot(
          role: kAXStaticTextRole, identifier: "", label: "Some heading", value: "Some heading",
          hasChildren: false, index: 0),
        CardNodeSnapshot(
          role: kAXButtonRole, identifier: "", label: "Allow", value: "",
          hasChildren: false, index: 1),
      ]))

    // 6. detectPendingApprovalCard catches permission cards even after long summary bullets.
    let turnTailWithPyPICard = [
      AnswerNode(role: "AXStaticText", id: "", label: "1. Build script completed.", text: "1. Build script completed."),
      AnswerNode(role: "AXStaticText", id: "", label: "2. Verification passed.", text: "2. Verification passed."),
      AnswerNode(
        role: "AXStaticText", id: "",
        label: "要让 Gemini 下载 Python 软件包，以便完成此任务吗？",
        text: "要让 Gemini 下载 Python 软件包，以便完成此任务吗？"),
      AnswerNode(
        role: "AXStaticText", id: "",
        label: "系统只会询问一次。", text: "系统只会询问一次。"),
      AnswerNode(role: "AXButton", id: "", label: "不允许", text: ""),
      AnswerNode(role: "AXButton", id: "", label: "Allow", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "正在等待输入", text: "正在等待输入"),
    ]
    XCTAssertEqual(
      detectPendingApprovalCard(in: turnTailWithPyPICard),
      "要让 Gemini 下载 Python 软件包，以便完成此任务吗？")
    XCTAssertFalse(isGeminiSessionEndedCard(nodes: turnTailWithPyPICard))

    let completedTurn = [
      AnswerNode(role: "AXStaticText", id: "", label: "Done.", text: "Done."),
      AnswerNode(role: "AXButton", id: "copy-button", label: "复制回答", text: ""),
    ]
    XCTAssertNil(detectPendingApprovalCard(in: completedTurn))

    // 7. Partial AX observer notification registration triggers reconnect retry until all 5 attach.
    XCTAssertTrue(shouldRetryAXObserverRegistration(registeredCount: 0, expectedCount: Monitor.expectedAppNotificationCount))
    XCTAssertTrue(shouldRetryAXObserverRegistration(registeredCount: 3, expectedCount: Monitor.expectedAppNotificationCount))
    XCTAssertFalse(shouldRetryAXObserverRegistration(registeredCount: 5, expectedCount: Monitor.expectedAppNotificationCount))

    // 8. awaiting_approval telemetry flows through status, watch(approval_required), and MCPAppUI.
    let dir = try makeTempDir("approval-watch")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let lockFD = Darwin.open(
      dir.appendingPathComponent("runner.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    XCTAssertGreaterThanOrEqual(lockFD, 0)
    XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)
    defer {
      flock(lockFD, LOCK_UN)
      close(lockFD)
    }
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let submitted = try client.enqueue(
      request: try client.plan(prompt: "approval watch test"), requestID: "approval-watch-1")
    let jobID = try XCTUnwrap(submitted["job_id"] as? String)
    let db = try QueueStore(inDataDir: dir)
    try db.exec("UPDATE jobs SET state='running' WHERE id=?", [.text(jobID)])

    let promptTitle = "要让 Gemini 下载 Python 软件包，以便完成此任务吗？"
    let readyPayload: [String: Any] = [
      "state": "busy",
      "running": 1,
      "queued": 0,
      "version": workerAppVersion,
      "awaiting_approval_jobs": [jobID],
      "active_jobs": [
        jobID: [
          "idle_s": 18,
          "last_activity_at": Date().timeIntervalSince1970 - 18,
          "awaiting_approval": true,
          "approval_prompt": promptTitle,
        ]
      ],
    ]
    let readyData = try JSONSerialization.data(withJSONObject: readyPayload)
    try readyData.write(to: dir.appendingPathComponent("ready.json"))

    let st = try client.result(jobID: jobID, waitSeconds: 0, includeAnswer: false)
    XCTAssertEqual(st["awaiting_approval"] as? Bool, true)
    XCTAssertEqual(st["approval_prompt"] as? String, promptTitle)
    XCTAssertEqual(st["client_action"] as? String, "ask_user_to_approve_in_gemini")
    XCTAssertTrue((st["next_step"] as? String ?? "").contains("waiting for approval"))

    let watchEvt = try client.watch(
      jobIDs: [jobID], pollSeconds: 0.1, maxWait: 2.0, blockerGrace: 0.15)
    XCTAssertEqual(watchEvt["event"] as? String, "approval_required")
    XCTAssertEqual(watchEvt["triggered_ids"] as? [String], [jobID])
    XCTAssertEqual(watchEvt["client_action"] as? String, "ask_user_to_approve_in_gemini")
    XCTAssertEqual((watchEvt["approval_prompts"] as? [String: String])?[jobID], promptTitle)

    let html = MCPAppUI.renderHTML(version: workerAppVersion)
    XCTAssertTrue(html.contains("awaiting_approval"))
    XCTAssertTrue(html.contains("awaiting approval"))
  }

  func testExtensionContinueAndAlwaysAllowCards() throws {
    // 1. Shortcut suffix normalization strips trailing keyboard hints without mangling normal labels.
    XCTAssertEqual(normalizeGeminiActionButtonLabel("继续 ⌘↵"), "继续")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("继续, ⌘↩"), "继续")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("继续⌘↵"), "继续")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("Continue (⌘↵)"), "continue")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("Not now Esc"), "not now")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("Not now, ⎋"), "not now")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("不允许 Esc"), "不允许")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("允许一次 ⌘↵"), "允许一次")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("始终允许 ⇧⌘↵"), "始终允许")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("Always allow, Shift+Cmd+Return"), "always allow")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("Continue generating"), "continue generating")
    XCTAssertEqual(normalizeGeminiActionButtonLabel("Escape"), "escape")
    XCTAssertTrue(isKeyboardShortcutHintText("⌘↵"))
    XCTAssertTrue(isKeyboardShortcutHintText("⇧⌘↵"))
    XCTAssertTrue(isKeyboardShortcutHintText("Esc"))
    XCTAssertFalse(isKeyboardShortcutHintText("Git (桌面版)"))

    // 2. Desktop extension connection card (Not now Esc / 继续 ⌘↵) matches and targets Continue.
    let gitConnectNodes = [
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "", label: "Git (桌面版)", value: "Git (桌面版)",
        hasChildren: false, index: 0),
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "",
        label: "Let Gemini connect to Git on this desktop?",
        value: "Let Gemini connect to Git on this desktop?",
        hasChildren: false, index: 1),
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "",
        label: "To work on your tasks, Gemini will be able to inspect code changes, make commits and branches, and sync with remote repositories.",
        value: "To work on your tasks, Gemini will be able to inspect code changes, make commits and branches, and sync with remote repositories.",
        hasChildren: false, index: 2),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Not now Esc", value: "",
        hasChildren: false, index: 3),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "继续 ⌘↵", value: "",
        hasChildren: false, index: 4),
    ]
    let gitConnectMatch = try XCTUnwrap(matchGeminiPromptCard(nodes: gitConnectNodes))
    XCTAssertEqual(gitConnectMatch.kind, .permission)
    XCTAssertEqual(gitConnectMatch.denyNodeIndex, 3)
    XCTAssertEqual(gitConnectMatch.allowNodeIndex, 4)
    XCTAssertTrue((gitConnectMatch.summary ?? "").contains("Let Gemini connect to Git on this desktop?"))

    let gitConnectTail = [
      AnswerNode(role: "AXStaticText", id: "", label: "首先，您需要连接至 Git，以打开该扩展。", text: "首先，您需要连接至 Git，以打开该扩展。"),
      AnswerNode(role: "AXStaticText", id: "", label: "Git (桌面版)", text: "Git (桌面版)"),
      AnswerNode(role: "AXStaticText", id: "", label: "Let Gemini connect to Git on this desktop?", text: "Let Gemini connect to Git on this desktop?"),
      AnswerNode(role: "AXButton", id: "", label: "Not now Esc", text: ""),
      AnswerNode(role: "AXButton", id: "", label: "继续 ⌘↵", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "正在等待输入", text: "正在等待输入"),
    ]
    XCTAssertEqual(
      detectPendingApprovalCard(in: gitConnectTail),
      "Let Gemini connect to Git on this desktop?")

    // 3. Three-button tool permission card (不允许 Esc / 允许一次 ⌘↵ / 始终允许 ⇧⌘↵) prefers 始终允许.
    let gitToolNodes = [
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "", label: "Git", value: "Git",
        hasChildren: false, index: 0),
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "",
        label: "要允许 Gemini 使用“git branch”吗？",
        value: "要允许 Gemini 使用“git branch”吗？",
        hasChildren: false, index: 1),
      CardNodeSnapshot(
        role: kAXStaticTextRole, identifier: "",
        label: "Repo path: /path/to/sample-repo",
        value: "Repo path: /path/to/sample-repo",
        hasChildren: false, index: 2),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "查看权限", value: "",
        hasChildren: false, index: 3),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "不允许 Esc", value: "",
        hasChildren: false, index: 4),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "允许一次 ⌘↵", value: "",
        hasChildren: false, index: 5),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "始终允许 ⇧⌘↵", value: "",
        hasChildren: false, index: 6),
    ]
    let gitToolMatch = try XCTUnwrap(matchGeminiPromptCard(nodes: gitToolNodes))
    XCTAssertEqual(gitToolMatch.kind, .permission)
    XCTAssertEqual(gitToolMatch.denyNodeIndex, 4)
    XCTAssertEqual(gitToolMatch.allowNodeIndex, 6)
    XCTAssertEqual(gitToolMatch.title, "要允许 Gemini 使用“git branch”吗？")

    // English 3-button variant also prefers Always allow over Allow once.
    let enToolNodes = [
      CardNodeSnapshot(
        role: kAXHeadingRole, identifier: "",
        label: "Allow Gemini to use \"git branch\"?",
        value: "", hasChildren: false, index: 0),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Don't allow Esc", value: "",
        hasChildren: false, index: 1),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Allow once ⌘↵", value: "",
        hasChildren: false, index: 2),
      CardNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Always allow ⇧⌘↵", value: "",
        hasChildren: false, index: 3),
    ]
    let enToolMatch = try XCTUnwrap(matchGeminiPromptCard(nodes: enToolNodes))
    XCTAssertEqual(enToolMatch.kind, .permission)
    XCTAssertEqual(enToolMatch.denyNodeIndex, 1)
    XCTAssertEqual(enToolMatch.allowNodeIndex, 3)

    // Tool permission card with a long read-only AXTextArea payload box (e.g. git add Paths) still matches
    // and selects 始终允许, whereas an editable AXTextArea (composer) is still rejected.
    let longPaths = "Paths: " + Array(repeating: "module/src/main/SampleFile.swift", count: 30).joined(separator: ", ")
    let gitAddWithReadOnlyBox = [
      CardNodeSnapshot(role: kAXStaticTextRole, identifier: "", label: "Git", value: "Git", hasChildren: false, index: 0),
      CardNodeSnapshot(role: kAXStaticTextRole, identifier: "", label: "要允许 Gemini 使用“git add”吗？", value: "要允许 Gemini 使用“git add”吗？", hasChildren: false, index: 1),
      CardNodeSnapshot(role: kAXTextAreaRole, identifier: "", label: "", value: longPaths, hasChildren: false, index: 2, isEditable: false),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "不允许 Esc", value: "", hasChildren: false, index: 3),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "允许一次 ⌘↵", value: "", hasChildren: false, index: 4),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "始终允许 ⇧⌘↵", value: "", hasChildren: false, index: 5),
    ]
    let gitAddMatch = try XCTUnwrap(matchGeminiPromptCard(nodes: gitAddWithReadOnlyBox))
    XCTAssertEqual(gitAddMatch.kind, .permission)
    XCTAssertEqual(gitAddMatch.allowNodeIndex, 5)
    XCTAssertEqual(gitAddMatch.title, "要允许 Gemini 使用“git add”吗？")

    let editableComposerReject = [
      CardNodeSnapshot(role: kAXStaticTextRole, identifier: "", label: "要允许 Gemini 使用“git add”吗？", value: "要允许 Gemini 使用“git add”吗？", hasChildren: false, index: 0),
      CardNodeSnapshot(role: kAXTextAreaRole, identifier: "", label: "", value: "", hasChildren: false, index: 1, isEditable: true),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "不允许 Esc", value: "", hasChildren: false, index: 2),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "始终允许 ⇧⌘↵", value: "", hasChildren: false, index: 3),
    ]
    XCTAssertNil(matchGeminiPromptCard(nodes: editableComposerReject))

    // 3b. Gemini in-app MCP connect consent sheet ("要关联到“Git”吗？" / [取消] [关联]) matches cleanly,
    // while generic dialogs and file-open panels (AXOutline) are rejected.
    let zhMCPSheet = [
      CardNodeSnapshot(role: kAXHeadingRole, identifier: "", label: "要关联到“Git”吗？", value: "", hasChildren: false, index: 0),
      CardNodeSnapshot(role: kAXStaticTextRole, identifier: "", label: "此 MCP 服务仅限在此设备上使用。", value: "此 MCP 服务仅限在此设备上使用。", hasChildren: false, index: 1),
      CardNodeSnapshot(role: kAXStaticTextRole, identifier: "", label: "执行 Model Context Protocol (MCP) 服务工具", value: "执行 Model Context Protocol (MCP) 服务工具", hasChildren: false, index: 2),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "取消", value: "", hasChildren: false, index: 3),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "关联", value: "", hasChildren: false, index: 4),
    ]
    let zhMCPSheetMatch = try XCTUnwrap(matchGeminiMCPConnectSheet(nodes: zhMCPSheet))
    XCTAssertEqual(zhMCPSheetMatch.kind, .permission)
    XCTAssertEqual(zhMCPSheetMatch.denyNodeIndex, 3)
    XCTAssertEqual(zhMCPSheetMatch.allowNodeIndex, 4)
    XCTAssertEqual(zhMCPSheetMatch.title, "要关联到“Git”吗？")

    let enMCPSheet = [
      CardNodeSnapshot(role: kAXHeadingRole, identifier: "", label: "Connect to \"Git\"?", value: "", hasChildren: false, index: 0),
      CardNodeSnapshot(role: kAXStaticTextRole, identifier: "", label: "This MCP server is only available on this device.", value: "", hasChildren: false, index: 1),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "Cancel", value: "", hasChildren: false, index: 2),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "Connect", value: "", hasChildren: false, index: 3),
    ]
    let enMCPSheetMatch = try XCTUnwrap(matchGeminiMCPConnectSheet(nodes: enMCPSheet))
    XCTAssertEqual(enMCPSheetMatch.allowNodeIndex, 3)

    // Generic delete/confirm sheet without MCP consent text must NOT match.
    XCTAssertNil(
      matchGeminiMCPConnectSheet(nodes: [
        CardNodeSnapshot(role: kAXHeadingRole, identifier: "", label: "Delete conversation?", value: "", hasChildren: false, index: 0),
        CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "Cancel", value: "", hasChildren: false, index: 1),
        CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "Connect", value: "", hasChildren: false, index: 2),
      ]))
    // File picker (NSOpenPanel with AXOutline) must NEVER match.
    XCTAssertNil(
      matchGeminiMCPConnectSheet(
        nodes: zhMCPSheet + [
          CardNodeSnapshot(role: kAXOutlineRole, identifier: "", label: "", value: "", hasChildren: true, index: 5)
        ]))

    let gitToolTail = [
      AnswerNode(role: "AXStaticText", id: "", label: "Git", text: "Git"),
      AnswerNode(role: "AXStaticText", id: "", label: "要允许 Gemini 使用“git branch”吗？", text: "要允许 Gemini 使用“git branch”吗？"),
      AnswerNode(role: "AXStaticText", id: "", label: "Repo path: /path/to/sample-repo", text: "Repo path: /path/to/sample-repo"),
      AnswerNode(role: "AXButton", id: "", label: "不允许 Esc", text: ""),
      AnswerNode(role: "AXButton", id: "", label: "允许一次 ⌘↵", text: ""),
      AnswerNode(role: "AXButton", id: "", label: "始终允许 ⇧⌘↵", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "正在等待输入", text: "正在等待输入"),
    ]
    XCTAssertEqual(
      detectPendingApprovalCard(in: gitToolTail),
      "要允许 Gemini 使用“git branch”吗？")

    // 4. Standalone Continue button without a negative button must NEVER match (zero false positives).
    XCTAssertNil(
      matchGeminiPromptCard(nodes: [
        CardNodeSnapshot(
          role: kAXStaticTextRole, identifier: "", label: "Some note", value: "Some note",
          hasChildren: false, index: 0),
        CardNodeSnapshot(
          role: kAXButtonRole, identifier: "tab_stop_继续", label: "继续", value: "",
          hasChildren: false, index: 1),
      ]))
    XCTAssertNil(
      detectPendingApprovalCard(in: [
        AnswerNode(role: "AXStaticText", id: "", label: "Some note", text: "Some note"),
        AnswerNode(role: "AXButton", id: "tab_stop_继续", label: "继续", text: ""),
      ]))

    // Two identical Allow buttons in a merged parent container must still be rejected.
    XCTAssertNil(
      matchGeminiPromptCard(nodes: [
        CardNodeSnapshot(role: kAXStaticTextRole, identifier: "", label: "Card", value: "Card", hasChildren: false, index: 0),
        CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "不允许", value: "", hasChildren: false, index: 1),
        CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "允许", value: "", hasChildren: false, index: 2),
        CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "允许", value: "", hasChildren: false, index: 3),
      ]))

    // 5. Read-only fallback detects unrecognized future consent cards showing "正在等待输入" + 2 action buttons,
    // while matchGeminiPromptCard still returns nil so YOLO will not blindly click unknown buttons.
    let futureUnknownCard = [
      CardNodeSnapshot(role: kAXStaticTextRole, identifier: "", label: "Enable Desktop Tool?", value: "Enable Desktop Tool?", hasChildren: false, index: 0),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "Skip", value: "", hasChildren: false, index: 1),
      CardNodeSnapshot(role: kAXButtonRole, identifier: "", label: "Authorize", value: "", hasChildren: false, index: 2),
    ]
    XCTAssertNil(matchGeminiPromptCard(nodes: futureUnknownCard))

    let futureUnknownTail = [
      AnswerNode(role: "AXStaticText", id: "", label: "Enable Desktop Tool?", text: "Enable Desktop Tool?"),
      AnswerNode(role: "AXButton", id: "", label: "Skip", text: ""),
      AnswerNode(role: "AXButton", id: "", label: "Authorize", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "正在等待输入", text: "正在等待输入"),
    ]
    XCTAssertEqual(detectPendingApprovalCard(in: futureUnknownTail), "Enable Desktop Tool?")

    // Completed turn mentioning "正在等待输入" after copy-button or with only 1 button does not trigger fallback.
    XCTAssertNil(
      detectPendingApprovalCard(in: futureUnknownTail + [
        AnswerNode(role: "AXButton", id: "copy-button", label: "复制回答", text: "")
      ]))
    XCTAssertNil(
      detectPendingApprovalCard(in: [
        AnswerNode(role: "AXButton", id: "", label: "Thinking summary", text: ""),
        AnswerNode(role: "AXStaticText", id: "", label: "正在等待输入", text: "正在等待输入"),
      ]))
  }

  func testInteractiveQuestionCardParsingTelemetryAndAnswerToolValidation() throws {
    // 1. Parse Chinese 4-option bottom interactive question card (1..4 + 添加其他回答 + 提交 + ✕).
    let zhQuestionNodes = [
      QuestionNodeSnapshot(
        role: kAXStaticTextRole, identifier: "",
        label: "目标目录不存在；请确认本会话应如何继续？",
        value: "目标目录不存在；请确认本会话应如何继续？",
        placeholder: "", pressable: false, index: 0),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "close_button", label: "✕", value: "",
        placeholder: "", pressable: false, index: 1),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "1 在新目录完整执行全部 5 项交付", value: "",
        placeholder: "", pressable: false, index: 2),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "2 仅执行核心迁移并跳过其余模块", value: "",
        placeholder: "", pressable: false, index: 3),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "3 按拆分边界分别执行并各自提交", value: "",
        placeholder: "", pressable: false, index: 4),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "4 停止执行并交回派单方", value: "",
        placeholder: "", pressable: false, index: 5),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "添加其他回答", value: "",
        placeholder: "", pressable: false, index: 6),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "提交", value: "",
        placeholder: "", pressable: false, index: 7),
    ]
    let zhMatch = try XCTUnwrap(matchInteractiveQuestionCard(nodes: zhQuestionNodes))
    XCTAssertEqual(zhMatch.question, "目标目录不存在；请确认本会话应如何继续？")
    XCTAssertEqual(zhMatch.options.count, 4)
    XCTAssertEqual(zhMatch.options[0], QuestionOptionInfo(index: 1, text: "在新目录完整执行全部 5 项交付", nodeIndex: 2))
    XCTAssertEqual(zhMatch.options[3], QuestionOptionInfo(index: 4, text: "停止执行并交回派单方", nodeIndex: 5))
    XCTAssertEqual(zhMatch.customInputNodeIndex, 6)
    XCTAssertEqual(zhMatch.submitNodeIndex, 7)
    XCTAssertEqual(zhMatch.dismissNodeIndex, 1)
    XCTAssertTrue(zhMatch.formattedPrompt.contains("1. 在新目录完整执行全部 5 项交付"))

    // 2. Parse English question card where numbered labels sit in sibling AXStaticText nodes and custom input is AXTextField.
    let enQuestionNodes = [
      QuestionNodeSnapshot(
        role: kAXHeadingRole, identifier: "",
        label: "Which branch strategy should I use?", value: "",
        placeholder: "", pressable: false, index: 0),
      QuestionNodeSnapshot(
        role: kAXStaticTextRole, identifier: "", label: "1", value: "1",
        placeholder: "", pressable: false, index: 1),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Create a new feature branch", value: "",
        placeholder: "", pressable: false, index: 2),
      QuestionNodeSnapshot(
        role: kAXStaticTextRole, identifier: "", label: "2", value: "2",
        placeholder: "", pressable: false, index: 3),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Stop and report back", value: "",
        placeholder: "", pressable: false, index: 4),
      QuestionNodeSnapshot(
        role: kAXTextFieldRole, identifier: "", label: "", value: "",
        placeholder: "Add another answer", pressable: false, index: 5),
      QuestionNodeSnapshot(
        role: kAXButtonRole, identifier: "", label: "Submit ⌘↵", value: "",
        placeholder: "", pressable: false, index: 6),
    ]
    let enMatch = try XCTUnwrap(matchInteractiveQuestionCard(nodes: enQuestionNodes))
    XCTAssertEqual(enMatch.question, "Which branch strategy should I use?")
    XCTAssertEqual(enMatch.options.map(\.text), ["Create a new feature branch", "Stop and report back"])
    XCTAssertEqual(enMatch.customInputNodeIndex, 5)
    XCTAssertEqual(enMatch.submitNodeIndex, 6)

    // 3. Reject normal composer / reply / sheet containers.
    XCTAssertNil(
      matchInteractiveQuestionCard(
        nodes: enQuestionNodes + [
          QuestionNodeSnapshot(
            role: kAXButtonRole, identifier: "send_button", label: "Send", value: "",
            placeholder: "", pressable: false, index: 7)
        ]))
    XCTAssertNil(
      matchInteractiveQuestionCard(
        nodes: enQuestionNodes + [
          QuestionNodeSnapshot(
            role: kAXButtonRole, identifier: "copy-button", label: "Copy", value: "",
            placeholder: "", pressable: false, index: 7)
        ]))

    // 4. projectPrompt (Way C) instructs Gemini not to open interactive question cards in both zh & en.
    let dir = try makeTempDir("question-card")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let lockFD = Darwin.open(
      dir.appendingPathComponent("runner.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    XCTAssertGreaterThanOrEqual(lockFD, 0)
    XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)
    defer {
      flock(lockFD, LOCK_UN)
      close(lockFD)
    }
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let zhWrapped = try client.projectPrompt("检查代码变更", project: "/tmp/sample-repo", language: .zh)
    let enWrapped = try client.projectPrompt("Inspect code changes", project: "/tmp/sample-repo", language: .en)
    XCTAssertTrue(zhWrapped.contains("请勿弹出交互式提问卡片"))
    XCTAssertTrue(enWrapped.contains("do not open an interactive question card"))

    // 5. awaiting_question telemetry surfaces through status, watch(question_required), and MCPAppUI.
    let submitted = try client.enqueue(
      request: try client.plan(prompt: "question watch test"), requestID: "question-watch-1")
    let jobID = try XCTUnwrap(submitted["job_id"] as? String)
    let db = try QueueStore(inDataDir: dir)
    try db.exec("UPDATE jobs SET state='running', conversation='conv-q1' WHERE id=?", [.text(jobID)])

    let readyPayload: [String: Any] = [
      "state": "busy",
      "running": 1,
      "queued": 0,
      "version": workerAppVersion,
      "awaiting_approval_jobs": [jobID],
      "awaiting_question_jobs": [jobID],
      "active_jobs": [
        jobID: [
          "idle_s": 12,
          "last_activity_at": Date().timeIntervalSince1970 - 12,
          "awaiting_approval": true,
          "awaiting_question": true,
          "awaiting_input_kind": "question",
          "approval_prompt": zhMatch.formattedPrompt,
          "question": zhMatch.question,
          "question_options": zhMatch.formattedOptions,
          "question_allows_custom_answer": true,
        ]
      ],
    ]
    try JSONSerialization.data(withJSONObject: readyPayload).write(
      to: dir.appendingPathComponent("ready.json"))

    let st = try client.result(jobID: jobID, waitSeconds: 0, includeAnswer: false)
    XCTAssertEqual(st["awaiting_question"] as? Bool, true)
    XCTAssertEqual(st["question"] as? String, zhMatch.question)
    XCTAssertEqual((st["question_options"] as? [String])?.count, 4)
    XCTAssertEqual(st["client_action"] as? String, "answer_question_in_gemini")
    XCTAssertTrue((st["next_step"] as? String ?? "").contains("answer_question"))

    let watchEvt = try client.watch(
      jobIDs: [jobID], pollSeconds: 0.1, maxWait: 2.0, blockerGrace: 0.15)
    XCTAssertEqual(watchEvt["event"] as? String, "question_required")
    XCTAssertEqual(watchEvt["triggered_ids"] as? [String], [jobID])
    XCTAssertEqual(watchEvt["client_action"] as? String, "answer_question_in_gemini")
    let qMap = try XCTUnwrap(watchEvt["questions"] as? [String: [String: Any]])
    XCTAssertEqual(qMap[jobID]?["question"] as? String, zhMatch.question)
    XCTAssertEqual((qMap[jobID]?["options"] as? [String])?.count, 4)

    // 6. MCP answer_question strict validation and read-only token rejection.
    let server = MCPServer(client: client)
    XCTAssertFalse(MCPServer.readOnlyToolNames.contains("answer_question"))
    let roBlocked = server.handleRequest(
      id: 90, method: "tools/call",
      params: ["name": "answer_question", "arguments": ["job_id": jobID, "choice": 1]],
      readOnlyOnly: true)
    XCTAssertEqual((roBlocked["error"] as? [String: Any])?["code"] as? Int, -32003)

    let bothArgs = server.handleRequest(
      id: 91, method: "tools/call",
      params: [
        "name": "answer_question",
        "arguments": ["job_id": jobID, "choice": 1, "text": "custom"],
      ])
    XCTAssertEqual((bothArgs["result"] as? [String: Any])?["isError"] as? Bool, true)

    let badChoice = server.handleRequest(
      id: 92, method: "tools/call",
      params: ["name": "answer_question", "arguments": ["job_id": jobID, "choice": 0]])
    XCTAssertEqual((badChoice["result"] as? [String: Any])?["isError"] as? Bool, true)

    let html = MCPAppUI.renderHTML(version: workerAppVersion)
    XCTAssertTrue(html.contains("awaiting_question"))
  }

  func testGeminiMainWindowFilteringIgnoresTooltipsAndAuxiliarySettingsWindows() {
    let mainWin = GeminiWindowDescriptor(
      title: "Gemini", identifier: "", subrole: kAXStandardWindowSubrole,
      isSettings: false, isMainChatLayout: true, width: 1920, height: 958)
    let settingsTimedOut = GeminiWindowDescriptor(
      title: "", identifier: "", subrole: kAXStandardWindowSubrole,
      isSettings: false, isMainChatLayout: false, width: 700, height: 600)
    let floatingTooltip = GeminiWindowDescriptor(
      title: "", identifier: "", subrole: kAXFloatingWindowSubrole,
      isSettings: false, isMainChatLayout: false, width: 108, height: 20)
    let unlabeledTinyHover = GeminiWindowDescriptor(
      title: "", identifier: "", subrole: "",
      isSettings: false, isMainChatLayout: false, width: 108, height: 20)
    let secondMainWin = GeminiWindowDescriptor(
      title: "Gemini", identifier: "", subrole: kAXStandardWindowSubrole,
      isSettings: false, isMainChatLayout: true, width: 1440, height: 900)
    let openPanel = GeminiWindowDescriptor(
      title: "Open", identifier: "open-panel", subrole: kAXDialogSubrole,
      isSettings: false, isMainChatLayout: false, width: 820, height: 540)
    let minimizedMain = GeminiWindowDescriptor(
      title: "Gemini", identifier: "", subrole: kAXStandardWindowSubrole,
      isSettings: false, isMainChatLayout: false, width: 1920, height: 958)
    let recognizedSettings = GeminiWindowDescriptor(
      title: "用量限额", identifier: "", subrole: kAXStandardWindowSubrole,
      isSettings: true, isMainChatLayout: false, width: 700, height: 600)

    // 1. Real main window + transient 108x20 tooltips + unrecognized/timed-out 700x600 Settings window -> 1 main window.
    XCTAssertEqual(
      selectGeminiMainWindowIndices([floatingTooltip, unlabeledTinyHover, settingsTimedOut, mainWin]),
      [3])

    // 2. Two real Gemini main chat windows must still return both (preserves need_one_gemini_window guard).
    XCTAssertEqual(
      selectGeminiMainWindowIndices([mainWin, settingsTimedOut, secondMainWin]),
      [0, 2])

    // 3. Single minimized main window + recognized Settings window -> keeps minimized main window so Screen reports dialog_or_minimized.
    XCTAssertEqual(
      selectGeminiMainWindowIndices([recognizedSettings, minimizedMain]),
      [1])

    // 4. open-panel is always preserved so Screen surfaces dialog_or_minimized instead of ignoring file pickers.
    XCTAssertEqual(
      selectGeminiMainWindowIndices([mainWin, openPanel]),
      [0, 1])

    // 5. New Settings tab titles are recognized directly.
    XCTAssertTrue(isGeminiSettingsWindowDescriptor(title: "连接器", id: "", hasSettingsMarker: false))
    XCTAssertTrue(isGeminiSettingsWindowDescriptor(title: "Connectors", id: "", hasSettingsMarker: false))
    XCTAssertTrue(isGeminiSettingsWindowDescriptor(title: "Git", id: "", hasSettingsMarker: false))
  }

  func testSequentialSidebarPollingAndRedFlagPreemption() throws {
    let sidebar = ["conv-a", "conv-b", "conv-c"]
    let now = 100.0
    // Jobs stored in DB order different from sidebar order, plus one off-screen job (conv-off).
    let baseCandidates = [
      ActivePollCandidate(
        jobID: "job-c", conversationID: "conv-c", nextPollAt: 90, lastPolledAt: 0,
        attentionCooldownUntil: 0, awaitingQuestion: false),
      ActivePollCandidate(
        jobID: "job-off", conversationID: "conv-off", nextPollAt: 90, lastPolledAt: 0,
        attentionCooldownUntil: 0, awaitingQuestion: false),
      ActivePollCandidate(
        jobID: "job-a", conversationID: "conv-a", nextPollAt: 90, lastPolledAt: 0,
        attentionCooldownUntil: 0, awaitingQuestion: false),
      ActivePollCandidate(
        jobID: "job-b", conversationID: "conv-b", nextPollAt: 90, lastPolledAt: 0,
        attentionCooldownUntil: 0, awaitingQuestion: false),
    ]

    // 1. Sequential cyclic sweep visits visible sidebar top-to-bottom (a -> b -> c), then off-screen (off), then wraps to a.
    var cursor = -1
    var visited: [String] = []
    for _ in 0..<5 {
      let pick = try XCTUnwrap(
        selectNextPollJob(
          candidates: baseCandidates,
          now: now,
          sidebarOrder: sidebar,
          attentionConversations: [],
          lastCursorIndex: cursor
        ))
      XCTAssertFalse(pick.isAttentionPreemption)
      visited.append(pick.jobID)
      cursor = try XCTUnwrap(pick.nextCursorIndex)
    }
    XCTAssertEqual(visited, ["job-a", "job-b", "job-c", "job-off", "job-a"])

    // 2. Red-flag conversation preempts immediately even before its normal nextPollAt, without corrupting cursor.
    let notYetDueWithFlag = [
      ActivePollCandidate(
        jobID: "job-a", conversationID: "conv-a", nextPollAt: 90, lastPolledAt: 80,
        attentionCooldownUntil: 0, awaitingQuestion: false),
      ActivePollCandidate(
        jobID: "job-c", conversationID: "conv-c", nextPollAt: 110, lastPolledAt: 98,
        attentionCooldownUntil: 0, awaitingQuestion: false),
    ]
    let urgentPick = try XCTUnwrap(
      selectNextPollJob(
        candidates: notYetDueWithFlag,
        now: now,
        sidebarOrder: sidebar,
        attentionConversations: ["conv-c"],
        lastCursorIndex: 0
      ))
    XCTAssertEqual(urgentPick.jobID, "job-c")
    XCTAssertTrue(urgentPick.isAttentionPreemption)
    XCTAssertNil(urgentPick.nextCursorIndex)

    // 3. Red-flag conversation that is awaiting_question or in attentionCooldown does NOT preempt or starve others.
    let cooledOrQuestion = [
      ActivePollCandidate(
        jobID: "job-a", conversationID: "conv-a", nextPollAt: 90, lastPolledAt: 80,
        attentionCooldownUntil: 0, awaitingQuestion: false),
      ActivePollCandidate(
        jobID: "job-b", conversationID: "conv-b", nextPollAt: 110, lastPolledAt: 98,
        attentionCooldownUntil: 115, awaitingQuestion: false),
      ActivePollCandidate(
        jobID: "job-c", conversationID: "conv-c", nextPollAt: 110, lastPolledAt: 98,
        attentionCooldownUntil: 0, awaitingQuestion: true),
    ]
    let fallbackPick = try XCTUnwrap(
      selectNextPollJob(
        candidates: cooledOrQuestion,
        now: now,
        sidebarOrder: sidebar,
        attentionConversations: ["conv-b", "conv-c"],
        lastCursorIndex: -1
      ))
    XCTAssertEqual(fallbackPick.jobID, "job-a")
    XCTAssertFalse(fallbackPick.isAttentionPreemption)
  }

  func testWindowAutoRecoveryMatchers() {
    // 1. Auto-recoverable window error classification (never includes draft_present or open_gemini).
    XCTAssertTrue(isAutoRecoverableWindowError("dialog_or_minimized"))
    XCTAssertTrue(isAutoRecoverableWindowError("open_full_window"))
    XCTAssertTrue(isAutoRecoverableWindowError("open_sidebar"))
    XCTAssertTrue(isAutoRecoverableWindowError("need_one_gemini_window"))
    XCTAssertTrue(isAutoRecoverableWindowError("ambiguous_selection"))
    XCTAssertFalse(isAutoRecoverableWindowError("draft_present"))
    XCTAssertFalse(isAutoRecoverableWindowError("open_gemini"))
    XCTAssertFalse(isAutoRecoverableWindowError("accessibility_required"))

    // 2. Mini-window expand button matcher recognizes zh/en expand controls while rejecting traffic lights.
    XCTAssertTrue(isMiniWindowExpandButton(role: kAXButtonRole, identifier: "", label: "展开主窗口", help: ""))
    XCTAssertTrue(isMiniWindowExpandButton(role: kAXButtonRole, identifier: "", label: "退出最小化模式", help: ""))
    XCTAssertTrue(isMiniWindowExpandButton(role: kAXButtonRole, identifier: "", label: "Open full window", help: ""))
    XCTAssertTrue(isMiniWindowExpandButton(role: kAXButtonRole, identifier: "expand_window_button", label: "", help: ""))
    XCTAssertFalse(isMiniWindowExpandButton(role: kAXButtonRole, identifier: "AXFullScreenButton", label: "Full Screen", help: ""))
    XCTAssertFalse(isMiniWindowExpandButton(role: kAXButtonRole, identifier: "AXMinimizeButton", label: "Minimize", help: ""))
    XCTAssertFalse(isMiniWindowExpandButton(role: kAXButtonRole, identifier: "AXCloseButton", label: "Close", help: ""))
    XCTAssertFalse(isMiniWindowExpandButton(role: kAXStaticTextRole, identifier: "", label: "展开主窗口", help: ""))

    // 3. Menu item matcher accepts restore/main-window items and strictly rejects minimize/settings/close.
    XCTAssertTrue(isRestoreMainWindowMenuItemTitle("展开主窗口", inWindowMenu: true))
    XCTAssertTrue(isRestoreMainWindowMenuItemTitle("Main Window", inWindowMenu: true))
    XCTAssertTrue(isRestoreMainWindowMenuItemTitle("Gemini", inWindowMenu: true))
    XCTAssertFalse(isRestoreMainWindowMenuItemTitle("Gemini", inWindowMenu: false))
    XCTAssertFalse(isRestoreMainWindowMenuItemTitle("最小化", inWindowMenu: true))
    XCTAssertFalse(isRestoreMainWindowMenuItemTitle("最小化模式", inWindowMenu: true))
    XCTAssertFalse(isRestoreMainWindowMenuItemTitle("Minimize", inWindowMenu: true))
    XCTAssertFalse(isRestoreMainWindowMenuItemTitle("设置…", inWindowMenu: true))
    XCTAssertFalse(isRestoreMainWindowMenuItemTitle("进入全屏幕", inWindowMenu: true))

    // 4. Auto-recovery plan scopes steps strictly by reason (ambiguous_selection never clicks Window menu).
    let ambPlan = windowRecoveryPlan(for: "ambiguous_selection")
    XCTAssertFalse(ambPlan.allowUnhide)
    XCTAssertFalse(ambPlan.allowUnminimize)
    XCTAssertFalse(ambPlan.allowFullWindowRestore)
    XCTAssertFalse(ambPlan.allowSidebarExpand)
    XCTAssertTrue(ambPlan.allowSidebarSelectionRestore)

    let sidebarPlan = windowRecoveryPlan(for: "open_sidebar")
    XCTAssertFalse(sidebarPlan.allowFullWindowRestore)
    XCTAssertTrue(sidebarPlan.allowSidebarExpand)

    let minPlan = windowRecoveryPlan(for: "dialog_or_minimized")
    XCTAssertTrue(minPlan.allowUnhide)
    XCTAssertTrue(minPlan.allowUnminimize)
    XCTAssertFalse(minPlan.allowFullWindowRestore)

    let fullPlan = windowRecoveryPlan(for: "open_full_window")
    XCTAssertTrue(fullPlan.allowFullWindowRestore)

    // 5. New-chat sidebar button matcher never falls back to sidebar_header_search / Gemini / Agent buttons.
    XCTAssertTrue(isNewChatSidebarButton(role: kAXButtonRole, identifier: "", label: "发起新对话"))
    XCTAssertTrue(isNewChatSidebarButton(role: kAXButtonRole, identifier: "", label: "New chat"))
    XCTAssertTrue(isNewChatSidebarButton(role: kAXButtonRole, identifier: "new_chat_btn", label: ""))
    XCTAssertFalse(isNewChatSidebarButton(role: kAXButtonRole, identifier: "sidebar_header_search", label: "搜索"))
    XCTAssertFalse(isNewChatSidebarButton(role: kAXButtonRole, identifier: "sidebar_toggle", label: "打开/关闭边栏"))
    XCTAssertFalse(isNewChatSidebarButton(role: kAXButtonRole, identifier: "", label: "Gemini"))
    XCTAssertFalse(isNewChatSidebarButton(role: kAXButtonRole, identifier: "", label: "智能体，新"))
    XCTAssertFalse(isNewChatSidebarButton(role: kAXButtonRole, identifier: "sidebar.conversation.c_1", label: "发起新对话"))

    // 6. BackgroundFocusGuard restores stolen foreground focus without fighting intentional user clicks or ⌘Tab.
    XCTAssertTrue(
      shouldRestoreStolenFocus(
        hadPreviousApp: true,
        geminiBecameFrontmostOrAbove: true,
        secondsSinceMouseInput: 4.0,
        commandKeyHeld: false,
        operationElapsed: 0.5
      ))
    XCTAssertFalse(
      shouldRestoreStolenFocus(
        hadPreviousApp: false,
        geminiBecameFrontmostOrAbove: true,
        secondsSinceMouseInput: 4.0,
        commandKeyHeld: false,
        operationElapsed: 0.5
      ))
    XCTAssertFalse(
      shouldRestoreStolenFocus(
        hadPreviousApp: true,
        geminiBecameFrontmostOrAbove: false,
        secondsSinceMouseInput: 4.0,
        commandKeyHeld: false,
        operationElapsed: 0.5
      ))
    XCTAssertFalse(
      shouldRestoreStolenFocus(
        hadPreviousApp: true,
        geminiBecameFrontmostOrAbove: true,
        secondsSinceMouseInput: 0.2,
        commandKeyHeld: false,
        operationElapsed: 0.5
      ))
    XCTAssertFalse(
      shouldRestoreStolenFocus(
        hadPreviousApp: true,
        geminiBecameFrontmostOrAbove: true,
        secondsSinceMouseInput: 4.0,
        commandKeyHeld: true,
        operationElapsed: 0.5
      ))
  }

  func testResilientModelAndThinkingPopoverDiscovery() {
    // 1. Checkmark-prefixed & split title+subtitle labels parse cleanly (Issue #16).
    XCTAssertEqual(modelName("✓ 代码和复杂工作 4 Carbon"), "carbon")
    XCTAssertEqual(modelName("日常帮助 4 Hydrogen"), "hydrogen")
    XCTAssertEqual(modelName("更深入的分析 新 4 Neon"), "neon")
    XCTAssertEqual(modelName("✓ 自动 根据需求调整回答"), "auto")
    XCTAssertEqual(levelName("✓ 高"), "high")
    XCTAssertEqual(levelName("✓ High"), "high")
    XCTAssertEqual(levelName("中"), "medium")
    XCTAssertEqual(levelName("低"), "low")

    // 2. Deeply nested macOS 26 SwiftUI popover (AXPopover -> AXGroup -> AXScrollArea -> AXGroup -> AXButton)
    // is extracted completely (whereas hardcoded 2-level flatMap previously returned []).
    let deepPopover = PopoverNodeSnapshot(
      role: "AXPopover", identifier: "", label: "", pressable: false, index: 0,
      children: [
        PopoverNodeSnapshot(
          role: kAXGroupRole, identifier: "", label: "", pressable: false, index: 1,
          children: [
            PopoverNodeSnapshot(
              role: kAXScrollAreaRole, identifier: "", label: "", pressable: false, index: 2,
              children: [
                PopoverNodeSnapshot(
                  role: kAXGroupRole, identifier: "", label: "", pressable: false, index: 3,
                  children: [
                    PopoverNodeSnapshot(
                      role: kAXButtonRole, identifier: "", label: "自动 根据需求调整回答", pressable: false,
                      index: 4, children: []),
                    PopoverNodeSnapshot(
                      role: kAXButtonRole, identifier: "", label: "日常帮助 4 Hydrogen", pressable: false,
                      index: 5, children: []),
                    PopoverNodeSnapshot(
                      role: kAXButtonRole, identifier: "", label: "更深入的分析 新 4 Neon", pressable: false,
                      index: 6, children: []),
                    PopoverNodeSnapshot(
                      role: kAXButtonRole, identifier: "", label: "✓ 代码和复杂工作 4 Carbon", pressable: false,
                      index: 7, children: []),
                    PopoverNodeSnapshot(
                      role: kAXButtonRole, identifier: "", label: "思考等级", pressable: false,
                      index: 8, children: []),
                  ])
              ])
          ])
      ])
    XCTAssertEqual(extractMenuOptionIndices(from: [deepPopover]), [4, 5, 6, 7, 8])

    // 3. AXMenu -> AXMenuItem and clickable AXGroup fallbacks also extract cleanly.
    let nsMenu = PopoverNodeSnapshot(
      role: "AXMenu", identifier: "", label: "", pressable: false, index: 0,
      children: [
        PopoverNodeSnapshot(role: kAXMenuItemRole, identifier: "", label: "低", pressable: false, index: 1, children: []),
        PopoverNodeSnapshot(role: kAXMenuItemRole, identifier: "", label: "中", pressable: false, index: 2, children: []),
        PopoverNodeSnapshot(role: kAXMenuItemRole, identifier: "", label: "高", pressable: false, index: 3, children: []),
      ])
    XCTAssertEqual(extractMenuOptionIndices(from: [nsMenu]), [1, 2, 3])

    let pressableGroupPopover = PopoverNodeSnapshot(
      role: "AXPopover", identifier: "", label: "", pressable: false, index: 0,
      children: [
        PopoverNodeSnapshot(role: kAXGroupRole, identifier: "", label: "4 Hydrogen", pressable: true, index: 10, children: []),
        PopoverNodeSnapshot(role: kAXGroupRole, identifier: "", label: "4 Carbon", pressable: true, index: 11, children: []),
      ])
    XCTAssertEqual(extractMenuOptionIndices(from: [pressableGroupPopover]), [10, 11])

    // 4. Semantic container selection cleanly distinguishes model popover vs thinking submenu vs unrelated popover
    // even when popovers are attached to window/app instead of selector.children.
    let containers: [(optionLabels: [String], isDirectAnchorChild: Bool)] = [
      (optionLabels: ["关闭", "帮助"], isDirectAnchorChild: false),
      (optionLabels: ["自动", "日常帮助 4 Hydrogen", "更深入的分析 4 Neon", "代码和复杂工作 4 Carbon", "思考等级"], isDirectAnchorChild: false),
      (optionLabels: ["低", "中", "高"], isDirectAnchorChild: false),
    ]
    XCTAssertEqual(selectMatchingMenuContainerIndex(containers: containers, kind: .model), 1)
    XCTAssertEqual(selectMatchingMenuContainerIndex(containers: containers, kind: .thinking), 2)

    // 5. Gemini ConnectedFolderScrollMenuItem wraps leaf AXMenuItems inside AXMenuItem -> AXScrollArea.
    // The outer container AXMenuItem must be traversed rather than returned as a selectable option.
    let scrollableFolderMenu = PopoverNodeSnapshot(
      role: "AXMenu", identifier: "", label: "", pressable: false, index: 0,
      children: [
        PopoverNodeSnapshot(
          role: kAXMenuItemRole, identifier: "", label: "", pressable: false, index: 1,
          children: [
            PopoverNodeSnapshot(
              role: kAXGroupRole, identifier: "", label: "搜索文件夹", pressable: false, index: 2,
              children: [])
          ]),
        PopoverNodeSnapshot(
          role: kAXMenuItemRole, identifier: "", label: "", pressable: false, index: 3,
          children: [
            PopoverNodeSnapshot(
              role: kAXScrollAreaRole, identifier: "", label: "", pressable: false, index: 4,
              children: [
                PopoverNodeSnapshot(
                  role: kAXMenuItemRole, identifier: "", label: "vibcoding", pressable: true,
                  index: 5, children: []),
                PopoverNodeSnapshot(
                  role: kAXMenuItemRole, identifier: "", label: "a1234", pressable: true,
                  index: 6, children: []),
              ])
          ]),
        PopoverNodeSnapshot(
          role: kAXMenuItemRole, identifier: "performAction", label: "添加新文件夹…", pressable: true,
          index: 7, children: []),
      ])
    XCTAssertEqual(extractMenuOptionIndices(from: [scrollableFolderMenu]), [1, 5, 6, 7])
  }

  // MARK: - Model Aliases, Completion Contract & App-Only MCP Controls

  func testModelAliasesCompletionContractAndPartialOutput() throws {
    // 1. Model alias normalization (helium -> hydrogen, argon -> neon, flash-lite -> auto).
    XCTAssertEqual(normalizeModelSlug("gemini-helium"), "hydrogen")
    XCTAssertEqual(normalizeModelSlug("4 Helium"), "hydrogen")
    XCTAssertEqual(normalizeModelSlug("Gemini 4 Argon"), "neon")
    XCTAssertEqual(normalizeModelSlug("gemini-flash-lite"), "auto")
    XCTAssertEqual(normalizeModelSlug("gemini-carbon"), "carbon")
    XCTAssertEqual(modelName("✓ 日常帮助 4 Helium"), "hydrogen")
    XCTAssertTrue(isRecognizedModelMenuOptionLabel("4 Helium"))
    XCTAssertTrue(isRecognizedModelMenuOptionLabel("4 Argon"))

    // 2. Partial assistant output extraction skips UI chrome and preserves real text.
    let noiseOnly: [AnswerNode] = [
      AnswerNode(role: "AXStaticText", id: "", label: "正在思考", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "Gemini 是一款 AI 工具，其回答未必正确无误。", text: ""),
      AnswerNode(role: "AXButton", id: "", label: "继续", text: ""),
    ]
    XCTAssertNil(extractPartialAssistantText(from: noiseOnly))

    let partialNodes: [AnswerNode] = [
      AnswerNode(role: "AXStaticText", id: "", label: "Thinking", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "Step 1: Analyzed module layout.", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "Step 2: Found 2 issues.", text: ""),
      AnswerNode(role: "AXStaticText", id: "", label: "Gemini is an AI tool and can make mistakes.", text: ""),
    ]
    XCTAssertEqual(
      extractPartialAssistantText(from: partialNodes),
      "Step 1: Analyzed module layout.\nStep 2: Found 2 issues.")

    // 3. Completion contract in SQLite + WorkerClient.result / history.
    let dir = try makeTempDir("completion-contract")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let db = try QueueStore(inDataDir: dir)

    // Alias resolves cleanly in plan().
    let aliasPlan = try client.plan(prompt: "alias test", mode: "chat", model: "gemini-helium")
    XCTAssertEqual(aliasPlan["model"] as? String, "hydrogen")

    // Job A: requested carbon, Gemini silently downgraded to auto.
    let jobA = try client.enqueue(
      request: try client.plan(prompt: "downgrade test", mode: "chat", model: "carbon"),
      requestID: "cc-downgrade")
    let idA = try XCTUnwrap(jobA["job_id"] as? String)
    try db.exec("UPDATE jobs SET state='running', conversation='conv-a', actual_model='auto' WHERE id=?", [.text(idA)])
    try db.finish(idA, "done", answer: "final text", actualModel: nil, incomplete: false, onlyFromStates: ["running"])

    let resA = try client.result(jobID: idA, waitSeconds: 0, includeAnswer: true)
    XCTAssertEqual(resA["state"] as? String, "done")
    XCTAssertEqual(resA["model"] as? String, "carbon")
    XCTAssertEqual(resA["actual_model"] as? String, "auto")
    XCTAssertEqual(resA["model_downgraded"] as? Bool, true)
    XCTAssertNotNil(resA["model_downgrade_reason"] as? String)
    XCTAssertEqual(resA["error_code"] as? String, "MODEL_DOWNGRADED")
    XCTAssertEqual(resA["error_responsibility"] as? String, "upstream")
    XCTAssertEqual(resA["incomplete"] as? Bool, false)
    XCTAssertEqual(resA["answer"] as? String, "final text")

    // Job B: stalled timeout with preserved partial output (must expose partial_answer, NOT answer).
    let jobB = try client.enqueue(
      request: try client.plan(prompt: "partial test", mode: "chat", model: "carbon"),
      requestID: "cc-partial")
    let idB = try XCTUnwrap(jobB["job_id"] as? String)
    try db.exec("UPDATE jobs SET state='running', conversation='conv-b', actual_model='carbon' WHERE id=?", [.text(idB)])
    try db.finish(
      idB, "error", error: "stalled_timeout", answer: "Draft section 1 completed.",
      incomplete: true, onlyFromStates: ["running"])

    let resB = try client.result(jobID: idB, waitSeconds: 0, includeAnswer: true)
    XCTAssertEqual(resB["state"] as? String, "error")
    XCTAssertEqual(resB["error"] as? String, "stalled_timeout")
    XCTAssertEqual(resB["error_code"] as? String, "STALLED_TIMEOUT")
    XCTAssertEqual(resB["error_responsibility"] as? String, "upstream")
    XCTAssertEqual(resB["incomplete"] as? Bool, true)
    XCTAssertEqual(resB["partial_answer"] as? String, "Draft section 1 completed.")
    XCTAssertNil(resB["answer"])
    XCTAssertNil(resB["model_downgraded"])

    // History surfaces actual_model, model_downgraded, and incomplete badges.
    let hist = try client.history(limit: 10)
    let jobs = try XCTUnwrap(hist["jobs"] as? [[String: Any]])
    let histA = try XCTUnwrap(jobs.first(where: { ($0["job_id"] as? String) == idA }))
    XCTAssertEqual(histA["actual_model"] as? String, "auto")
    XCTAssertEqual(histA["model_downgraded"] as? Bool, true)
    let histB = try XCTUnwrap(jobs.first(where: { ($0["job_id"] as? String) == idB }))
    XCTAssertEqual(histB["incomplete"] as? Bool, true)
  }

  func testAppOnlyWorkerUIActionAndDynamicToolsListChanged() throws {
    let dir = try makeTempDir("mcp-controls")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    var toolsChangedCount = 0
    let server = MCPServer(client: client) {
      toolsChangedCount += 1
    }

    // initialize advertises tools.listChanged = true.
    let initResp = server.handleRequest(
      id: 1, method: "initialize", params: ["protocolVersion": "2025-11-25"])
    let caps = (initResp["result"] as? [String: Any])?["capabilities"] as? [String: Any]
    XCTAssertEqual((caps?["tools"] as? [String: Any])?["listChanged"] as? Bool, true)

    // worker_ui_action has app-only visibility metadata and is blocked in read-only scope.
    let listResp = server.handleRequest(id: 2, method: "tools/list", params: [:])
    let tools = (listResp["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    let uiTool = try XCTUnwrap(tools.first { ($0["name"] as? String) == "worker_ui_action" })
    let uiMeta = (uiTool["_meta"] as? [String: Any])?["ui"] as? [String: Any]
    XCTAssertEqual(uiMeta?["visibility"] as? [String], ["app"])

    let roBlocked = server.handleRequest(
      id: 3, method: "tools/call",
      params: ["name": "worker_ui_action", "arguments": ["action": "get_controls"]],
      readOnlyOnly: true)
    XCTAssertEqual((roBlocked["error"] as? [String: Any])?["code"] as? Int, -32003)

    // Disabling generate_image updates settings.json, fires tools/list_changed, hides tool, and blocks calls.
    let disableResp = server.handleRequest(
      id: 4, method: "tools/call",
      params: [
        "name": "worker_ui_action",
        "arguments": [
          "action": "set_defaults",
          "chat_model": "neon",
          "chat_thinking": "medium",
          "task_model": "hydrogen",
          "generate_image_enabled": false,
        ],
      ])
    let disableRes = disableResp["result"] as? [String: Any]
    XCTAssertEqual(disableRes?["isError"] as? Bool, false)
    XCTAssertEqual(toolsChangedCount, 1)
    let sc = disableRes?["structuredContent"] as? [String: Any]
    XCTAssertEqual((sc?["mcp_tools"] as? [String: Any])?["generate_image"] as? Bool, false)
    let reloaded = try Preferences.load(cfg)
    XCTAssertEqual(reloaded.chat, "neon")
    XCTAssertEqual(reloaded.level, "medium")
    XCTAssertEqual(reloaded.task, "hydrogen")
    XCTAssertEqual(reloaded.mcpGenerateImageEnabled, false)

    let hiddenList = server.handleRequest(id: 5, method: "tools/list", params: [:])
    let hiddenNames = Set(
      ((hiddenList["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? [])
        .compactMap { $0["name"] as? String })
    XCTAssertFalse(hiddenNames.contains("generate_image"))

    let blockedImg = server.handleRequest(
      id: 6, method: "tools/call",
      params: ["name": "generate_image", "arguments": ["prompt": "a cat"]])
    let blockedImgRes = blockedImg["result"] as? [String: Any]
    XCTAssertEqual(blockedImgRes?["isError"] as? Bool, true)
    let blockedText = ((blockedImgRes?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    XCTAssertTrue(blockedText.contains("[FEATURE_DISABLED]"))

    // Re-enabling generate_image restores it and fires tools/list_changed again.
    let enableResp = server.handleRequest(
      id: 7, method: "tools/call",
      params: [
        "name": "worker_ui_action",
        "arguments": ["action": "set_defaults", "generate_image_enabled": true],
      ])
    XCTAssertEqual((enableResp["result"] as? [String: Any])?["isError"] as? Bool, false)
    XCTAssertEqual(toolsChangedCount, 2)
    let restoredList = server.handleRequest(id: 8, method: "tools/list", params: [:])
    let restoredNames = Set(
      ((restoredList["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? [])
        .compactMap { $0["name"] as? String })
    XCTAssertTrue(restoredNames.contains("generate_image"))

    // toggle_pause creates and removes the paused marker file cleanly.
    let pauseOn = server.handleRequest(
      id: 9, method: "tools/call",
      params: ["name": "worker_ui_action", "arguments": ["action": "toggle_pause", "paused": true]])
    XCTAssertEqual((pauseOn["result"] as? [String: Any])?["isError"] as? Bool, false)
    XCTAssertTrue(client.isPaused())
    let pauseOff = server.handleRequest(
      id: 10, method: "tools/call",
      params: ["name": "worker_ui_action", "arguments": ["action": "toggle_pause", "paused": false]])
    XCTAssertEqual((pauseOff["result"] as? [String: Any])?["isError"] as? Bool, false)
    XCTAssertFalse(client.isPaused())

    // Doctor includes gemini_hygiene advisory check and mcp_tools/model_aliases metadata.
    let doc = WorkerDoctor.run(client: client, includeAX: false)
    let checks = doc["checks"] as? [[String: Any]] ?? []
    XCTAssertTrue(checks.contains(where: { ($0["id"] as? String) == "gemini_hygiene" }))
    XCTAssertEqual((doc["mcp_tools"] as? [String: Any])?["generate_image"] as? Bool, true)
    XCTAssertNotNil((doc["model_aliases"] as? [String: String])?["helium"])

    // MCPAppUI renders interactive controls, locale handling, question box, and downgrade/incomplete badges.
    let html = MCPAppUI.renderHTML(version: workerAppVersion)
    XCTAssertTrue(html.contains("worker_ui_action"))
    XCTAssertTrue(html.contains("ctx.locale"))
    XCTAssertTrue(html.contains("toggle_pause"))
    XCTAssertTrue(html.contains("generate_image_enabled"))
    XCTAssertTrue(html.contains("model_downgraded"))
  }

  func testSafeAttachmentsSecretBlockingAndApprovalHardening() throws {
    let dir = try makeTempDir("safe-attach")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)

    // 1. Valid PNG and PDF pass magic-byte detection and bounded fd reads.
    let pngBytes = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
    let pngURL = dir.appendingPathComponent("sample.png")
    try pngBytes.write(to: pngURL)
    let pdfURL = dir.appendingPathComponent("spec.pdf")
    try Data("%PDF-1.7\n%%EOF\n".utf8).write(to: pdfURL)

    let validated = try SafeAttachmentReader.readAttachments(paths: [pngURL.path, pdfURL.path])
    XCTAssertEqual(validated.count, 2)
    XCTAssertEqual(validated[0].mimeType, "image/png")
    XCTAssertTrue(validated[0].isImage)
    XCTAssertEqual(validated[1].mimeType, "application/pdf")
    XCTAssertFalse(validated[1].isImage)

    // 2. Spoofed extension (plain text named .png) is rejected.
    let fakePNG = dir.appendingPathComponent("fake.png")
    try Data("not really a png".utf8).write(to: fakePNG)
    XCTAssertThrowsError(try SafeAttachmentReader.readAttachment(path: fakePNG.path))

    // 3. Symlinks are refused via O_NOFOLLOW.
    let linkURL = dir.appendingPathComponent("link.png")
    try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: pngURL)
    XCTAssertThrowsError(try SafeAttachmentReader.readAttachment(path: linkURL.path))

    // 4. Protected secret paths are blocked before opening (even if containing valid PNG bytes).
    let envFile = dir.appendingPathComponent(".env")
    try pngBytes.write(to: envFile)
    XCTAssertThrowsError(try SafeAttachmentReader.readAttachment(path: envFile.path))
    XCTAssertTrue(SafeAttachmentReader.isProtectedSecretPath("/tmp/app/.env.production"))
    XCTAssertFalse(SafeAttachmentReader.isProtectedSecretPath("/tmp/app/.env.example"))
    XCTAssertTrue(SafeAttachmentReader.isProtectedSecretPath("/tmp/id_rsa"))
    XCTAssertTrue(SafeAttachmentReader.isProtectedSecretPath("/tmp/cert.pem"))
    XCTAssertTrue(SafeAttachmentReader.isProtectedSecretPath("/tmp/.git/config"))

    // 5. > maxAttachments (6 paths) is rejected while 5 paths (Gemini Omni max) succeeds.
    XCTAssertEqual(
      try SafeAttachmentReader.readAttachments(paths: Array(repeating: pngURL.path, count: 5)).count,
      5)
    XCTAssertThrowsError(
      try SafeAttachmentReader.readAttachments(paths: Array(repeating: pngURL.path, count: 6)))

    // 6. Remote MCP (allowLocalExport: false) forbids attachments.
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let remoteServer = MCPServer(client: client, allowLocalExport: false)
    let remoteBlocked = remoteServer.handleRequest(
      id: 1, method: "tools/call",
      params: [
        "name": "submit",
        "arguments": ["prompt": "inspect", "attachments": [pngURL.path]],
      ])
    XCTAssertEqual((remoteBlocked["result"] as? [String: Any])?["isError"] as? Bool, true)

    // 7. Local stdio MCP accepts valid attachments and stores them on the planned request.
    let localServer = MCPServer(client: client, allowLocalExport: true)
    let localOK = localServer.handleRequest(
      id: 2, method: "tools/call",
      params: [
        "name": "submit",
        "arguments": ["prompt": "inspect", "attachments": [pngURL.path]],
      ])
    XCTAssertEqual((localOK["result"] as? [String: Any])?["isError"] as? Bool, false)

    // 8. Secret-path filtering applies strictly to --attach file reads; ApprovalRules is pure binary pass-through.
    var rules = ApprovalRules()
    rules.autoAllowAllCommands = false
    XCTAssertFalse(rules.autoApprovesGeminiCard())
    XCTAssertFalse(rules.autoApprovesUnderYolo("cat .env"))
    rules.autoAllowAllCommands = true
    XCTAssertTrue(rules.autoApprovesGeminiCard())
    XCTAssertTrue(rules.autoApprovesUnderYolo("cat .env"))
    XCTAssertTrue(rules.autoApprovesUnderYolo("head -n 5 ~/.ssh/id_rsa"))
  }

  func testHardenedConnectTransactionsOpenClawPiAndDriftDetection() throws {
    let dir = try makeTempDir("connect-tx")
    let home = dir.appendingPathComponent("home", isDirectory: true)
    let dataDir = dir.appendingPathComponent("data", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let fakeBin = "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker"

    // Pre-populate unrelated server to verify preservation and simulate installed clients.
    let ocDir = home.appendingPathComponent(".openclaw", isDirectory: true)
    try FileManager.default.createDirectory(at: ocDir, withIntermediateDirectories: true)
    let ocCfg = ocDir.appendingPathComponent("mcp.json")
    try Data(#"{"mcpServers":{"other":{"command":"echo"}}}"#.utf8).write(to: ocCfg)
    let piAgentDir = home.appendingPathComponent(".pi/agent", isDirectory: true)
    try FileManager.default.createDirectory(at: piAgentDir, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: piAgentDir.appendingPathComponent("settings.json"))

    let ocWrite = try ClientIntegration.connect(
      client: "openclaw", write: true, executablePath: fakeBin, homeDir: home, dataDir: dataDir, env: [:])
    XCTAssertEqual(ocWrite["written"] as? Bool, true)
    XCTAssertEqual(ocWrite["verified"] as? Bool, true)
    XCTAssertNotNil(ocWrite["managed_fingerprint"] as? String)

    let piWrite = try ClientIntegration.connect(
      client: "pi", write: true, executablePath: fakeBin, homeDir: home, dataDir: dataDir, env: [:])
    XCTAssertEqual(piWrite["written"] as? Bool, true)
    XCTAssertEqual(piWrite["verified"] as? Bool, true)

    // Ownership status reports both synced.
    let synced = ClientIntegration.inspectStatus(
      dataDir: dataDir, homeDir: home, env: ["GEMINI_WORKER_CONFIG": "/tmp/override.json"])
    let targets = try XCTUnwrap(synced["targets"] as? [[String: Any]])
    XCTAssertEqual(targets.count, 2)
    XCTAssertTrue(targets.allSatisfy { ($0["state"] as? String) == "synced" })
    XCTAssertEqual((synced["drifted_clients"] as? [String])?.count, 0)
    let overrides = try XCTUnwrap(synced["overrides"] as? [[String: Any]])
    XCTAssertTrue(overrides.contains(where: { ($0["key"] as? String) == "GEMINI_WORKER_CONFIG" }))

    // Externally mutating managed entry triggers drift detection.
    try Data(#"{"mcpServers":{"other":{"command":"echo"},"gemini_worker":{"command":"tampered","args":[]}}}"#.utf8)
      .write(to: ocCfg)
    let drifted = ClientIntegration.inspectStatus(dataDir: dataDir, homeDir: home, env: [:])
    XCTAssertEqual(drifted["drifted_clients"] as? [String], ["openclaw"])

    // Removing openclaw preserves unrelated "other" server and clears ownership entry.
    let ocRemove = try ClientIntegration.connect(
      client: "openclaw", remove: true, executablePath: fakeBin, homeDir: home, dataDir: dataDir, env: [:])
    XCTAssertEqual(ocRemove["removed"] as? Bool, true)
    XCTAssertEqual(ocRemove["verified"] as? Bool, true)
    let afterDoc = try JSONSerialization.jsonObject(with: Data(contentsOf: ocCfg)) as? [String: Any]
    let afterServers = afterDoc?["mcpServers"] as? [String: Any]
    XCTAssertNil(afterServers?["gemini_worker"])
    XCTAssertNotNil(afterServers?["other"])
  }

  func testConnectAndSyncSkillRespectInstallGuardAndForce() throws {
    let dir = try makeTempDir("connect-guard")
    let home = dir.appendingPathComponent("home", isDirectory: true)
    let dataDir = dir.appendingPathComponent("data", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let fakeBin = "/Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker"
    let fm = FileManager.default

    // Empty HOME + empty PATH rejects missing openclaw/pi without creating hidden dirs.
    XCTAssertThrowsError(
      try ClientIntegration.connect(
        client: "openclaw", write: true, executablePath: fakeBin, homeDir: home, dataDir: dataDir, env: [:])
    ) { err in
      XCTAssertTrue(String(describing: err).contains("CLIENT_NOT_INSTALLED"))
    }
    XCTAssertThrowsError(
      try ClientIntegration.connect(
        client: "pi", write: true, executablePath: fakeBin, homeDir: home, dataDir: dataDir, env: [:])
    ) { err in
      XCTAssertTrue(String(describing: err).contains("CLIENT_NOT_INSTALLED"))
    }
    XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent(".openclaw").path))
    XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent(".pi").path))

    // Removing when config is missing does not create hidden dirs.
    let rmMissing = try ClientIntegration.connect(
      client: "openclaw", remove: true, executablePath: fakeBin, homeDir: home, dataDir: dataDir, env: [:])
    XCTAssertEqual(rmMissing["removed"] as? Bool, false)
    XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent(".openclaw").path))

    // Explicit --force creates config anyway.
    let forced = try ClientIntegration.connect(
      client: "openclaw", write: true, force: true, executablePath: fakeBin, homeDir: home, dataDir: dataDir, env: [:])
    XCTAssertEqual(forced["written"] as? Bool, true)
    XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent(".openclaw/mcp.json").path))

    // syncSharedSkill ignores bare directories / lone mcp.json without real install markers.
    let skillSrc = dir.appendingPathComponent("SKILL.md")
    try Data("# skill\n".utf8).write(to: skillSrc)
    let piAgentDir = home.appendingPathComponent(".pi/agent", isDirectory: true)
    try fm.createDirectory(at: piAgentDir, withIntermediateDirectories: true)
    let synced = try WorkerClient.syncSharedSkill(homeDir: home, sourceSkillURL: skillSrc, env: [:])
    XCTAssertFalse(synced.contains(where: { $0.contains(".openclaw/skills") }))
    XCTAssertFalse(synced.contains(where: { $0.contains(".pi/agent/skills") }))
  }

  func testJSONSchemaValidatorAndManagedConversationsAudit() throws {
    let schema = try JSONSchemaValidator.loadSchema(
      from: #"{"type":"object","required":["ok","count"],"additionalProperties":false,"properties":{"ok":{"type":"boolean"},"count":{"type":"integer","minimum":1},"tags":{"type":"array","items":{"type":"string"},"minItems":1}}}"#
    )

    // Extracts fenced JSON and validates strictly.
    let goodReply = "Here is the summary:\n```json\n{\"ok\": true, \"count\": 3, \"tags\": [\"swift\"]}\n```"
    let good = JSONSchemaValidator.validateReplyText(goodReply, against: schema)
    XCTAssertTrue(good.valid)
    XCTAssertEqual(good.source, "code_fence")
    XCTAssertTrue(good.errors.isEmpty)

    // Strict Bool vs Int separation + additionalProperties: false.
    let badReply = #"{"ok": 1, "count": true, "extra": "nope"}"#
    let bad = JSONSchemaValidator.validateReplyText(badReply, against: schema)
    XCTAssertFalse(bad.valid)
    XCTAssertGreaterThanOrEqual(bad.errors.count, 3)

    // Invalid schema string throws CLIUsageError.
    XCTAssertThrowsError(try JSONSchemaValidator.loadSchema(from: "{not-json")) { err in
      XCTAssertTrue(err is CLIUsageError)
    }

    // Managed conversations audit groups Worker-created conversations accurately.
    let dir = try makeTempDir("managed-convs")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let db = try QueueStore(inDataDir: dir)
    let j1 = try client.enqueue(request: try client.plan(prompt: "old conv"), requestID: "conv-1")
    let j2 = try client.enqueue(request: try client.plan(prompt: "fresh conv"), requestID: "conv-2")
    let id1 = try XCTUnwrap(j1["job_id"] as? String)
    let id2 = try XCTUnwrap(j2["job_id"] as? String)
    let oldTS = Date().timeIntervalSince1970 - 48 * 3600
    try db.exec(
      "UPDATE jobs SET state='done', conversation='c-old', changed=? WHERE id=?",
      [.double(oldTS), .text(id1)])
    try db.exec(
      "UPDATE jobs SET state='running', conversation='c-active' WHERE id=?",
      [.text(id2)])

    let audit = try client.managedConversations(staleHours: 24, limit: 20)
    XCTAssertEqual(audit["total_managed_conversations"] as? Int, 2)
    XCTAssertEqual(audit["stale_count"] as? Int, 1)
  }

  func testTaskLimitDetectionConcurrencyGateAndAutoRequeue() throws {
    // 1. parseGeminiTaskLimitReply: positive detections across languages & numbers.
    XCTAssertEqual(
      parseGeminiTaskLimitReply("当前正在运行的任务过多（上限：15 个）。请等待部分任务完成后再启动新任务。"),
      15
    )
    XCTAssertEqual(
      parseGeminiTaskLimitReply("目前正在執行的工作過多（上限：10 個）。請等待部分工作完成後再啟動新工作。"),
      10
    )
    XCTAssertEqual(
      parseGeminiTaskLimitReply(
        "Too many tasks are currently running (limit: 15). Please wait for some tasks to finish before starting a new task."
      ),
      15
    )
    XCTAssertEqual(
      parseGeminiTaskLimitReply("現在実行中のタスクが多すぎます（上限：12件）。"),
      12
    )
    XCTAssertEqual(
      parseGeminiTaskLimitReply("현재 실행 중인 작업이 너무 많습니다(최대 15개)."),
      15
    )
    XCTAssertEqual(parseGeminiTaskLimitReply("超出任务数量上限"), 15)

    // Negative cases: documentation, code blocks, or long assistant answers must never false-positive.
    XCTAssertNil(
      parseGeminiTaskLimitReply(
        "Here is the error string from logs:\n```\n当前正在运行的任务过多（上限：15 个）。\n```"
      )
    )
    XCTAssertNil(parseGeminiTaskLimitReply("# 并发限制\n当前正在运行的任务过多（上限：15 个）"))
    XCTAssertNil(
      parseGeminiTaskLimitReply(
        String(repeating: "详细分析说明：", count: 40) + "当前正在运行的任务过多（上限：15 个）。"
      )
    )
    XCTAssertNil(parseGeminiTaskLimitReply("All unit tests passed. Task limit updated to 15."))

    // 2. SidebarQueue slot vs attention decoupling: only genuine in-progress tasks occupy slots;
    // orange "Needs attention" / "需要注意" badges do NOT count as active concurrency slots.
    XCTAssertTrue(SidebarQueue.isInProgress("“Layout Standardization”，进行中"))
    XCTAssertTrue(SidebarQueue.isActiveTask("“Layout Standardization”，进行中"))
    XCTAssertTrue(SidebarQueue.needsAttention("“Build Fix”，需要注意"))
    XCTAssertFalse(SidebarQueue.isInProgress("“Build Fix”，需要注意"))
    XCTAssertFalse(SidebarQueue.isActiveTask("“Build Fix”，需要注意"))
    XCTAssertTrue(SidebarQueue.isInProgress("Build feature, In progress"))
    XCTAssertTrue(SidebarQueue.isActiveTask("Build feature, In progress"))
    XCTAssertTrue(SidebarQueue.needsAttention("Build feature, Needs attention"))
    XCTAssertFalse(SidebarQueue.isInProgress("Build feature, Needs attention"))
    XCTAssertFalse(SidebarQueue.isActiveTask("Build feature, Needs attention"))
    XCTAssertFalse(SidebarQueue.isActiveTask("超出任务数量上限"))
    XCTAssertFalse(SidebarQueue.isActiveTask("Completed Architecture Review"))

    // 3. evaluateConcurrencyGate: managed + external manual tasks + cooldown logic.
    let managed = Set(["c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8", "c9", "c10", "c11", "c12", "c13"])
    let withManual = evaluateConcurrencyGate(
      managedRunningCount: 13,
      managedConversationIDs: managed,
      observedActiveSidebarIDs: managed.union(["manual-1", "manual-2"]),
      configuredCapacity: 15,
      now: 100,
      cooldownUntil: 0,
      cooldownObservedRunning: nil
    )
    XCTAssertFalse(withManual.allowed)
    XCTAssertEqual(withManual.externalRunning, 2)
    XCTAssertEqual(withManual.effectiveRunning, 15)
    XCTAssertEqual(withManual.effectiveLimit, 15)

    // Off-screen managed jobs are not double-counted when only a subset is visible in sidebar.
    let offscreenManaged = evaluateConcurrencyGate(
      managedRunningCount: 14,
      managedConversationIDs: managed.union(["c14"]),
      observedActiveSidebarIDs: Set(["c1", "c2", "c3"]),
      configuredCapacity: 15,
      now: 100,
      cooldownUntil: 0,
      cooldownObservedRunning: nil
    )
    XCTAssertTrue(offscreenManaged.allowed)
    XCTAssertEqual(offscreenManaged.externalRunning, 0)
    XCTAssertEqual(offscreenManaged.effectiveRunning, 14)

    // Cooldown holds until effective running drops strictly below observed running or timeout expires.
    let coolingHold = evaluateConcurrencyGate(
      managedRunningCount: 14,
      managedConversationIDs: managed.union(["c14"]),
      observedActiveSidebarIDs: managed.union(["c14"]),
      configuredCapacity: 15,
      now: 110,
      cooldownUntil: 125,
      cooldownObservedRunning: 14
    )
    XCTAssertFalse(coolingHold.allowed)
    XCTAssertTrue(coolingHold.blockedByCooldown)

    let coolingLifted = evaluateConcurrencyGate(
      managedRunningCount: 13,
      managedConversationIDs: managed,
      observedActiveSidebarIDs: managed,
      configuredCapacity: 15,
      now: 110,
      cooldownUntil: 125,
      cooldownObservedRunning: 14
    )
    XCTAssertTrue(coolingLifted.allowed)
    XCTAssertFalse(coolingLifted.blockedByCooldown)

    // Observed dynamic task limit lower than configured capacity caps dispatch.
    let dynamicCap = evaluateConcurrencyGate(
      managedRunningCount: 10,
      managedConversationIDs: Set((1...10).map { "c\($0)" }),
      observedActiveSidebarIDs: [],
      configuredCapacity: 15,
      observedTaskLimit: 10,
      now: 100,
      cooldownUntil: 0,
      cooldownObservedRunning: nil
    )
    XCTAssertFalse(dynamicCap.allowed)
    XCTAssertEqual(dynamicCap.effectiveLimit, 10)

    // 4. QueueStore.requeueAfterTaskLimit + WorkerClient classification & wait_reason.
    let dir = try makeTempDir("task-limit-requeue")
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let db = try QueueStore(inDataDir: dir)
    let enq = try client.enqueue(request: try client.plan(prompt: "batch task"), requestID: "tl-1")
    let jid = try XCTUnwrap(enq["job_id"] as? String)
    try db.exec(
      "UPDATE jobs SET state='running', conversation='sidebar.conversation.c_dead', actual_model='carbon', restored=1 WHERE id=?",
      [.text(jid)])
    XCTAssertTrue(try db.requeueAfterTaskLimit(jid))
    let requeued = try db.getJob(jid)
    XCTAssertEqual(requeued.state, "queued")
    XCTAssertNil(requeued.conversation)
    XCTAssertNil(requeued.actualModel)
    XCTAssertFalse(requeued.restored)
    // Calling again on non-running row is a safe no-op.
    XCTAssertFalse(try db.requeueAfterTaskLimit(jid))

    // Ready snapshot with external manual running tasks reports capacity_limit wait_reason.
    let readyFile = dir.appendingPathComponent("ready.json")
    let readyData = try JSONSerialization.data(
      withJSONObject: [
        "state": "busy",
        "running": 0,
        "external_running": 15,
        "effective_running": 15,
        "queued": 1,
        "max_running": 15,
      ])
    try readyData.write(to: readyFile)
    let st = try client.result(jobID: jid, waitSeconds: 0, includeAnswer: false)
    XCTAssertEqual(st["wait_reason"] as? String, "capacity_limit")

    // Ready snapshot with task_limit_cooldown_s also reports capacity_limit wait_reason.
    let cooldownData = try JSONSerialization.data(
      withJSONObject: [
        "state": "busy",
        "running": 5,
        "task_limit_cooldown_s": 18,
        "queued": 1,
        "max_running": 15,
      ])
    try cooldownData.write(to: readyFile)
    let stCool = try client.result(jobID: jid, waitSeconds: 0, includeAnswer: false)
    XCTAssertEqual(stCool["wait_reason"] as? String, "capacity_limit")

    // Error classification for exhausted retries.
    let classified = WorkerClient.structuredErrorInfo(
      state: "error",
      error: "gemini_task_limit_exceeded",
      workerState: "ready",
      awaitingApproval: false,
      awaitingQuestion: false,
      modelDowngraded: false
    )
    XCTAssertEqual(classified?.code, "TASK_LIMIT_EXCEEDED")
    XCTAssertEqual(classified?.responsibility, "upstream")

    // 5. Quota exhaustion fast-fail detection, credit override, staleness guard & structured error.
    let nowTS = Date().timeIntervalSince1970
    let exhausted5h = UsageSnapshot(
      fetched_at: nowTS - 10,
      fetched_at_iso: "2026-12-23T15:00:00+08:00",
      mode: "active",
      interval_s: 60,
      updated_text: "更新时间：刚刚",
      credits_remaining: 0,
      items: [
        UsageLimitItem(
          label: "当前用量", window: "5h", percent_used: 100, percent_remaining: 0,
          reset_text: "重置时间：21:23"),
        UsageLimitItem(
          label: "每周限额", window: "weekly", percent_used: 16, percent_remaining: 84,
          reset_text: "重置时间：12月24日08:23"),
      ],
      raw_texts: [],
      summary: "当前(5h) 100% · 每周 16%"
    )
    let q5 = quotaExhaustionInfo(from: exhausted5h, nowTimestamp: nowTS, maxAgeSeconds: 120)
    XCTAssertEqual(q5?.window, "5h")
    XCTAssertTrue(q5?.errorString.hasPrefix("quota_exhausted:") == true)
    XCTAssertTrue(q5?.errorString.contains("21:23") == true)

    // Stale snapshot (> maxAgeSeconds) must NOT trigger blind fast-fail.
    XCTAssertNil(
      quotaExhaustionInfo(from: exhausted5h, nowTimestamp: nowTS + 600, maxAgeSeconds: 120))

    // Positive AI credits override 100% plan window (Gemini falls back to credits).
    var withCredits = exhausted5h
    withCredits.credits_remaining = 25
    XCTAssertNil(quotaExhaustionInfo(from: withCredits, nowTimestamp: nowTS, maxAgeSeconds: 120))

    // Reply/banner parser covers ZH/EN/JA/KO while ignoring code blocks and normal replies.
    XCTAssertNotNil(parseGeminiQuotaExhaustedReply("你已达到当前用量上限，将于 21:23 重置。"))
    XCTAssertNotNil(
      parseGeminiQuotaExhaustedReply("You've reached your usage limit. Resets at 9:23 PM."))
    XCTAssertNotNil(parseGeminiQuotaExhaustedReply("利用上限に達しました。"))
    XCTAssertNil(
      parseGeminiQuotaExhaustedReply("```\nYou've reached your usage limit.\n```"))
    XCTAssertNil(
      parseGeminiQuotaExhaustedReply("Updated quota monitoring docs and verified unit tests."))

    // Structured error mapping & queued followup parent release on fast-fail.
    let qClassified = WorkerClient.structuredErrorInfo(
      state: "error",
      error: q5?.errorString,
      workerState: "ready",
      awaitingApproval: false,
      awaitingQuestion: false,
      modelDowngraded: false
    )
    XCTAssertEqual(qClassified?.code, "QUOTA_EXHAUSTED")
    XCTAssertEqual(qClassified?.responsibility, "upstream")

    let parentRow = try client.enqueue(
      request: try client.plan(prompt: "parent task"), requestID: "q-parent")
    let parentID = try XCTUnwrap(parentRow["job_id"] as? String)
    try db.exec(
      "UPDATE jobs SET state='done', conversation='sidebar.conversation.c_p1', answer='ok' WHERE id=?",
      [.text(parentID)])
    let fuRow = try client.followup(jobID: parentID, prompt: "follow up", requestID: "q-fu-1")
    let fuID = try XCTUnwrap(fuRow["job_id"] as? String)
    try db.finish(fuID, "error", error: q5?.errorString, onlyFromStates: ["queued"])
    let fuFailed = try db.getJob(fuID)
    XCTAssertEqual(fuFailed.state, "error")
    XCTAssertNil(fuFailed.parent)
    XCTAssertEqual(fuFailed.error, q5?.errorString)
    // Because parent was released on queued fast-fail, retrying followup succeeds after reset.
    let fuRetry = try client.followup(jobID: parentID, prompt: "follow up retry", requestID: "q-fu-2")
    XCTAssertNotNil(fuRetry["job_id"] as? String)
  }

  func testVideoGenerationPlanningCaptureHelpersStoreAndMCPTool() throws {
    // 1. Magic-byte validation & menu matchers.
    var fakeMP4 = Data([0x00, 0x00, 0x00, 0x18])
    fakeMP4.append(contentsOf: "ftypisom".utf8)
    fakeMP4.append(Data(repeating: 0x01, count: 64))
    XCTAssertEqual(ReplyVideo.validateMediaBytes(fakeMP4)?.ext, "mp4")
    XCTAssertEqual(ReplyVideo.validateMediaBytes(fakeMP4)?.mime, "video/mp4")

    var fakeGIF = Data("GIF89a".utf8)
    fakeGIF.append(Data(repeating: 0x00, count: 32))
    XCTAssertEqual(ReplyVideo.validateMediaBytes(fakeGIF)?.ext, "gif")
    XCTAssertEqual(ReplyVideo.validateMediaBytes(fakeGIF)?.mime, "image/gif")
    XCTAssertNil(ReplyVideo.validateMediaBytes(Data("not-a-video-file".utf8)))

    XCTAssertTrue(matchesVideoDurationMenuItem("10 秒", seconds: 10))
    XCTAssertTrue(matchesVideoDurationMenuItem("15s", seconds: 15))
    XCTAssertFalse(matchesVideoDurationMenuItem("10 秒", seconds: 15))
    XCTAssertTrue(matchesVideoAspectMenuItem("纵向 (9:16)", aspectRatio: "9:16"))
    XCTAssertTrue(matchesVideoAspectMenuItem("Portrait (9:16)", aspectRatio: "9:16"))
    XCTAssertTrue(matchesVideoAspectMenuItem("横向 (16:9)", aspectRatio: "16:9"))
    XCTAssertTrue(matchesVideoFormatMenuItem("视频", format: "video"))
    XCTAssertTrue(matchesVideoFormatMenuItem("GIF", format: "gif"))

    XCTAssertTrue(
      GeminiVideoCapture.isCard(
        role: "AXButton",
        id: "video_generation_rich_video-video_generation_rich_video",
        label: "Your video is ready!"
      )
    )
    XCTAssertTrue(
      GeminiVideoCapture.isLoadingCard(
        role: "AXBusyIndicator",
        id: "video_generation_rich_video-loading"
      )
    )
    XCTAssertEqual(
      GeminiVideoCapture.findDownloadAction(in: [
        "AXPress",
        "Name:显示菜单\nTarget:0x0\nSelector:(null)",
        "Name:download\nTarget:0x0\nSelector:(null)",
      ]),
      "Name:download\nTarget:0x0\nSelector:(null)"
    )
    XCTAssertEqual(GeminiVideoCapture.detectExtension(fromSuggestedFilename: "video.mp4"), "mp4")
    XCTAssertEqual(GeminiVideoCapture.detectExtension(fromSuggestedFilename: "loop.GIF"), "gif")

    // 2. Contact sheet PNG generation from 4 synthetic frames.
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let frames: [CGImage] = (0..<4).compactMap { idx in
      guard
        let ctx = CGContext(
          data: nil, width: 72, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
          space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      ctx.setFillColor(CGColor(red: Double(idx) * 0.25, green: 0.4, blue: 0.6, alpha: 1.0))
      ctx.fill(CGRect(x: 0, y: 0, width: 72, height: 128))
      return ctx.makeImage()
    }
    let sheetPNG = try XCTUnwrap(ReplyVideo.makeContactSheetPNG(frames: frames))
    XCTAssertEqual(SafeAttachmentReader.detectMIME(bytes: sheetPNG), "image/png")

    // 3. planVideo validation & MCP generate_video + ReplyVideoStore + preview block + prune.
    let dir = try makeTempDir("video-gen")
    let cfg = dir.appendingPathComponent("settings.json")
    let exportDir = dir.appendingPathComponent("exports", isDirectory: true)
    try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let server = MCPServer(client: client, allowLocalExport: true)
    let remoteServer = MCPServer(client: client, allowLocalExport: false)

    // Invalid duration / aspect_ratio / format rejected cleanly.
    XCTAssertThrowsError(
      try client.planVideo(prompt: "test", model: nil, duration: 8, aspectRatio: "9:16", format: "video")
    )
    XCTAssertThrowsError(
      try client.planVideo(prompt: "test", model: nil, duration: 10, aspectRatio: "4:3", format: "video")
    )
    XCTAssertThrowsError(
      try client.planVideo(prompt: "test", model: nil, duration: 10, aspectRatio: "9:16", format: "avi")
    )

    // Remote HTTP MCP forbids output_dir on generate_video.
    let remoteBlocked = remoteServer.handleRequest(
      id: 901, method: "tools/call",
      params: [
        "name": "generate_video",
        "arguments": ["prompt": "ocean waves", "output_dir": exportDir.path],
      ]
    )
    XCTAssertEqual((remoteBlocked["result"] as? [String: Any])?["isError"] as? Bool, true)

    // Local stdio MCP enqueues generate_video with 15s + 9:16 + output_dir.
    let createResp = server.handleRequest(
      id: 902, method: "tools/call",
      params: [
        "name": "generate_video",
        "arguments": [
          "prompt": "handheld morning sunlight video",
          "duration": 15,
          "aspect_ratio": "9:16",
          "format": "video",
          "output_dir": exportDir.path,
          "request_id": "vid-req-1",
        ],
      ]
    )
    let createResult = try XCTUnwrap(createResp["result"] as? [String: Any])
    XCTAssertEqual(createResult["isError"] as? Bool, false)
    let createText = try XCTUnwrap(
      ((createResult["content"] as? [[String: Any]])?.first?["text"]) as? String)
    let createPayload =
      try JSONSerialization.jsonObject(with: Data(createText.utf8)) as? [String: Any]
    let vidJobID = try XCTUnwrap(createPayload?["job_id"] as? String)

    // Simulate completion via QueueStore.finishReply with ReplyVideo + preview sheet.
    let db = try QueueStore(inDataDir: dir)
    try db.exec(
      "UPDATE jobs SET state='running', conversation='sidebar.conversation.c_vid1' WHERE id=?",
      [.text(vidJobID)])
    let replyVideo = ReplyVideo(
      data: fakeMP4,
      fileExtension: "mp4",
      mimeType: "video/mp4",
      width: 720,
      height: 1280,
      durationSeconds: 15.0,
      fps: 24.0,
      hasAudio: true,
      previewPNG: sheetPNG
    )
    let collected = CollectedReply(text: "Your video is ready!", videos: [replyVideo])
    try db.finishReply(
      vidJobID, collected, exportTo: nil, videoExportTo: exportDir.path, from: ["running"])

    // result_by_id with image_mode="preview" returns videos[] metadata + 2x2 PNG image block.
    let readResp = server.handleRequest(
      id: 903, method: "tools/call",
      params: [
        "name": "result_by_id",
        "arguments": ["job_id": vidJobID, "wait_seconds": 0, "image_mode": "preview"],
      ]
    )
    let readResult = try XCTUnwrap(readResp["result"] as? [String: Any])
    let blocks = try XCTUnwrap(readResult["content"] as? [[String: Any]])
    XCTAssertEqual(blocks.count, 2)
    XCTAssertEqual(blocks[1]["type"] as? String, "image")
    XCTAssertEqual(blocks[1]["mimeType"] as? String, "image/png")
    let metaText = try XCTUnwrap(blocks[0]["text"] as? String)
    let meta = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: Data(metaText.utf8)) as? [String: Any])
    let videos = try XCTUnwrap(meta["videos"] as? [[String: Any]])
    XCTAssertEqual(videos.count, 1)
    XCTAssertEqual(videos[0]["width"] as? Int, 720)
    XCTAssertEqual(videos[0]["height"] as? Int, 1280)
    XCTAssertEqual(videos[0]["duration_s"] as? Double, 15.0)
    XCTAssertEqual(videos[0]["has_audio"] as? Bool, true)
    let exportedPath = try XCTUnwrap(videos[0]["export_path"] as? String)
    XCTAssertTrue(FileManager.default.fileExists(atPath: exportedPath))

    // Followup on a completed video job strips one-shot video expectation/export keys.
    let fu = try client.followup(jobID: vidJobID, prompt: "Extend the scene by 5 seconds", requestID: "vid-fu-1")
    let fuID = try XCTUnwrap(fu["job_id"] as? String)
    let fuJob = try db.getJob(fuID)
    XCTAssertFalse(fuJob.request.contains("videoOutputDirectory"))
    XCTAssertFalse(fuJob.request.contains("expectVideo"))
  }

  // MARK: - Composer Draft Queue-Wait & Normalized Worker Draft Recovery

  func testComposerDraftQueueWaitAndNormalizedWorkerDraftMatching() throws {
    // 1. Normalized matching auto-clears bounced Worker prompts despite CRLF / trailing spaces / U+FFFC,
    //    while strictly preserving genuine human drafts untouched.
    let prompt = "Line one\nLine two\nLine three"
    XCTAssertTrue(
      shouldAutoClearReturnedDraft(
        composerText: "\u{fffc}  Line one  \r\nLine two\t\r\nLine three \n",
        jobPrompt: prompt))
    XCTAssertFalse(
      shouldAutoClearReturnedDraft(
        composerText: "Line one\nLine two\nuser edited extra thought",
        jobPrompt: prompt))
    XCTAssertFalse(
      shouldAutoClearReturnedDraft(
        composerText: "My own unsent message",
        jobPrompt: prompt))
    XCTAssertFalse(shouldAutoClearReturnedDraft(composerText: "   \u{fffc}  ", jobPrompt: prompt))

    // 2. Queued job under draft_present / busy_or_draft / existing_attachment stays quietly in queue
    //    (client_action = watch_or_wait, NO blocked_reason) and watch waits until completion instead of aborting.
    let dir = try makeTempDir("draft-queue-wait")
    let lockFD = Darwin.open(
      dir.appendingPathComponent("runner.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    XCTAssertGreaterThanOrEqual(lockFD, 0)
    XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)
    defer {
      flock(lockFD, LOCK_UN)
      close(lockFD)
    }

    let client = WorkerClient(dataDir: dir)
    let db = try QueueStore(inDataDir: dir)
    for composerState in ["draft_present", "busy_or_draft", "existing_attachment"] {
      try Data(#"{"state":"\#(composerState)","running":0,"queued":1}"#.utf8)
        .write(to: dir.appendingPathComponent("ready.json"))
      let sub = try client.enqueue(
        request: try client.plan(prompt: "Queued behind \(composerState)", mode: "chat"),
        requestID: "draft-wait-\(composerState)"
      )
      XCTAssertEqual(sub["state"] as? String, "queued")
      XCTAssertEqual(sub["wait_reason"] as? String, composerState)
      XCTAssertNil(sub["blocked_reason"])
      XCTAssertEqual(sub["client_action"] as? String, "watch_or_wait")
      XCTAssertNotNil(sub["watch_command"] as? String)
    }

    // Verify watch waits silently through draft_present and wakes immediately when the job finishes.
    try Data(#"{"state":"draft_present","running":0,"queued":1}"#.utf8)
      .write(to: dir.appendingPathComponent("ready.json"))
    let sub = try client.enqueue(
      request: try client.plan(prompt: "Wait through draft", mode: "chat"),
      requestID: "draft-watch-complete"
    )
    let jid = try XCTUnwrap(sub["job_id"] as? String)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) {
      try? Data(#"{"state":"ready","running":0,"queued":0}"#.utf8)
        .write(to: dir.appendingPathComponent("ready.json"))
      try? db.finish(jid, "done", answer: "auto-resumed after draft cleared")
      QueueNotify.postQueueChanged()
    }
    let watchEvt = try client.watch(
      jobIDs: [jid], pollSeconds: 0.05, maxWait: 3.0, blockerGrace: 0.1)
    XCTAssertEqual(watchEvt["event"] as? String, "job_finished")
    XCTAssertEqual(watchEvt["triggered_ids"] as? [String], [jid])

    // 3. Explicit cancel_requested on a running job STILL surfaces worker_blocked during draft_present
    //    so callers learn Stop cannot be clicked while blocked (and can use force=true if idle).
    let runSub = try client.enqueue(
      request: try client.plan(prompt: "Cancel during draft", mode: "chat"),
      requestID: "draft-cancel-check"
    )
    let runID = try XCTUnwrap(runSub["job_id"] as? String)
    try db.exec("UPDATE jobs SET state='running' WHERE id=?", [.text(runID)])
    try Data(#"{"state":"draft_present","running":1,"queued":0}"#.utf8)
      .write(to: dir.appendingPathComponent("ready.json"))
    _ = try client.cancel(jobID: runID)
    let cancelBlockedWatch = try client.watch(
      jobIDs: [runID], pollSeconds: 0.05, maxWait: 2.0, blockerGrace: 0.1)
    XCTAssertEqual(cancelBlockedWatch["event"] as? String, "worker_blocked")
    XCTAssertEqual(cancelBlockedWatch["worker_state"] as? String, "draft_present")
    XCTAssertEqual(cancelBlockedWatch["cancel_requested_ids"] as? [String], [runID])

    // 4. Media Studio gallery element matching and disabled send_button idle tolerance.
    XCTAssertTrue(isMediaStudioGalleryElement(id: "media_gen_gallery_card_2ee3fac1"))
    XCTAssertTrue(isMediaStudioGalleryElement(id: "media_gen_filter_tab_featured"))
    XCTAssertTrue(isMediaStudioGalleryElement(id: "media_gen_template_cinematic"))
    XCTAssertFalse(isMediaStudioGalleryElement(id: "tab_stop_model_selector"))
    XCTAssertFalse(isMediaStudioGalleryElement(id: "send_button"))

    XCTAssertFalse(
      isBusyOrSendReady(
        hasStopButton: false, leavingRunning: false, hasSendButton: true, sendButtonEnabled: false))
    XCTAssertTrue(
      isBusyOrSendReady(
        hasStopButton: false, leavingRunning: false, hasSendButton: true, sendButtonEnabled: true))
    XCTAssertTrue(
      isBusyOrSendReady(
        hasStopButton: true, leavingRunning: false, hasSendButton: false, sendButtonEnabled: false))
    XCTAssertFalse(
      isBusyOrSendReady(
        hasStopButton: true, leavingRunning: true, hasSendButton: true, sendButtonEnabled: false))

    // 5. Abandoned-draft escalation: watch waits quietly below composerBlockerGrace, then alerts once exceeded.
    let abandonedSub = try client.enqueue(
      request: try client.plan(prompt: "Abandoned draft escalation test", mode: "chat"),
      requestID: "draft-abandoned-escalate"
    )
    let abandonedID = try XCTUnwrap(abandonedSub["job_id"] as? String)
    try Data(#"{"state":"busy_or_draft","running":0,"queued":1}"#.utf8)
      .write(to: dir.appendingPathComponent("ready.json"))
    let escalated = try client.watch(
      jobIDs: [abandonedID],
      pollSeconds: 0.05,
      maxWait: 2.0,
      blockerGrace: 0.1,
      composerBlockerGrace: 0.25
    )
    XCTAssertEqual(escalated["event"] as? String, "worker_blocked")
    XCTAssertEqual(escalated["worker_state"] as? String, "busy_or_draft")
    XCTAssertEqual(escalated["client_action"] as? String, "ask_user_before_clear_blocker")
    XCTAssertNotNil(escalated["composer_wait_elapsed_s"] as? Int)
  }

  func testQueueSelfCheckAnomaliesAndTieredSelfHealingSupervisor() throws {
    // 1. Invariant audit: phantom busy_or_draft with empty composer and no attachments/stop button.
    let phantom = QueueAuditInput(
      state: "busy_or_draft",
      paused: false,
      activeCount: 0,
      queuedCount: 2,
      allActiveAwaitingUser: false,
      hasGenuineUserDraft: false,
      userInteracting: false,
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: false,
      modelName: "carbon",
      maxActivePollStarvationSeconds: 0,
      maxActiveOverdueStallSeconds: 0,
      pollIntervalSeconds: 5,
      secondsSinceQueueProgress: 10,
      secondsInUnexpectedUIState: 0
    )
    XCTAssertEqual(detectQueueAnomalies(phantom), [.phantomComposerBlocker])

    // 2. Safety boundary: genuine non-empty user draft must NEVER trigger phantom/stall anomalies.
    let realDraft = QueueAuditInput(
      state: "draft_present",
      paused: false,
      activeCount: 0,
      queuedCount: 3,
      allActiveAwaitingUser: false,
      hasGenuineUserDraft: true,
      userInteracting: false,
      boxEmpty: false,
      hasAttachment: false,
      hasStopButton: false,
      modelName: "carbon",
      maxActivePollStarvationSeconds: 0,
      maxActiveOverdueStallSeconds: 0,
      pollIntervalSeconds: 5,
      secondsSinceQueueProgress: 600,
      secondsInUnexpectedUIState: 120
    )
    XCTAssertTrue(detectQueueAnomalies(realDraft).isEmpty)

    // 3. Active jobs solely awaiting user question should NOT falsely trigger queueProgressStalled.
    let awaitingOnly = QueueAuditInput(
      state: "busy",
      paused: false,
      activeCount: 1,
      queuedCount: 0,
      allActiveAwaitingUser: true,
      hasGenuineUserDraft: false,
      userInteracting: false,
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: false,
      modelName: "carbon",
      maxActivePollStarvationSeconds: 15,
      maxActiveOverdueStallSeconds: 0,
      pollIntervalSeconds: 5,
      secondsSinceQueueProgress: 400,
      secondsInUnexpectedUIState: 0
    )
    XCTAssertTrue(detectQueueAnomalies(awaitingOnly).isEmpty)

    // 4. Starved running jobs & unknown model drift are detected immediately.
    let starvedAndDrifted = QueueAuditInput(
      state: "busy",
      paused: false,
      activeCount: 4,
      queuedCount: 1,
      allActiveAwaitingUser: false,
      hasGenuineUserDraft: false,
      userInteracting: false,
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: false,
      modelName: "unknown",
      maxActivePollStarvationSeconds: 120,
      maxActiveOverdueStallSeconds: 200,
      pollIntervalSeconds: 10,
      secondsSinceQueueProgress: 240,
      secondsInUnexpectedUIState: 45
    )
    let detected = Set(detectQueueAnomalies(starvedAndDrifted))
    XCTAssertTrue(detected.contains(.activeJobStarvation))
    XCTAssertTrue(detected.contains(.unexpectedUIState))
    XCTAssertTrue(detected.contains(.queueProgressStalled))

    // 5. Tiered SelfHealSupervisor escalation: L1(x2) -> L2(x2) -> L3(#1) -> L1/L2 -> L3(#2) -> L4 circuit open.
    let sup = SelfHealSupervisor()
    var t: Double = 10_000

    // Active starvation jumps directly to L2 reconcile.
    if case .runL2ReconcileAndReconnect = sup.evaluate(
      anomalies: [.activeJobStarvation], now: t,
      allowControlledRestart: true, canSafelyRestartGemini: true,
      hasGenuineUserDraft: false, userInteracting: false
    ) {
      sup.recordAttempt(level: .l2ReconcileAndReconnect, now: t, succeeded: true)
    } else {
      XCTFail("Expected activeJobStarvation to prioritize L2 reconcile")
    }
    sup.recordForwardProgress(now: t + 1)
    XCTAssertEqual(sup.l2Attempts, 0)

    // Phantom blocker escalates cleanly L1 -> L1 -> L2 -> L2 -> L3 (#1).
    t += 100
    for expectedAttempt in 1...2 {
      if case .runL1NonDestructiveUI = sup.evaluate(
        anomalies: [.phantomComposerBlocker], now: t,
        allowControlledRestart: true, canSafelyRestartGemini: true,
        hasGenuineUserDraft: false, userInteracting: false
      ) {
        sup.recordAttempt(level: .l1NonDestructiveUI, now: t, succeeded: false)
        XCTAssertEqual(sup.l1Attempts, expectedAttempt)
      } else {
        XCTFail("Expected L1 attempt \(expectedAttempt)")
      }
      // Cooldown prevents tight retry loop.
      if case .cooldownWait(let nextLvl, _) = sup.evaluate(
        anomalies: [.phantomComposerBlocker], now: t + 5,
        allowControlledRestart: true, canSafelyRestartGemini: true,
        hasGenuineUserDraft: false, userInteracting: false
      ), expectedAttempt == 1 {
        XCTAssertEqual(nextLvl, .l1NonDestructiveUI)
      }
      t += 25
    }
    for expectedAttempt in 1...2 {
      if case .runL2ReconcileAndReconnect = sup.evaluate(
        anomalies: [.phantomComposerBlocker], now: t,
        allowControlledRestart: true, canSafelyRestartGemini: true,
        hasGenuineUserDraft: false, userInteracting: false
      ) {
        sup.recordAttempt(level: .l2ReconcileAndReconnect, now: t, succeeded: false)
        XCTAssertEqual(sup.l2Attempts, expectedAttempt)
      } else {
        XCTFail("Expected L2 attempt \(expectedAttempt)")
      }
      t += 65
    }
    // L3 restart #1 allowed.
    if case .runL3ControlledRestart = sup.evaluate(
      anomalies: [.phantomComposerBlocker], now: t,
      allowControlledRestart: true, canSafelyRestartGemini: true,
      hasGenuineUserDraft: false, userInteracting: false
    ) {
      sup.recordAttempt(level: .l3ControlledRestart, now: t, succeeded: true)
      XCTAssertEqual(sup.l3RestartTimestamps.count, 1)
      XCTAssertEqual(sup.l1Attempts, 0)
      XCTAssertEqual(sup.l2Attempts, 0)
    } else {
      XCTFail("Expected L3 controlled restart #1")
    }

    // Exhaust L1/L2 again within 30-min L3 cooldown -> cooldownWait for L3.
    t += 100
    sup.recordAttempt(level: .l1NonDestructiveUI, now: t, succeeded: false)
    sup.recordAttempt(level: .l1NonDestructiveUI, now: t + 25, succeeded: false)
    sup.recordAttempt(level: .l2ReconcileAndReconnect, now: t + 90, succeeded: false)
    sup.recordAttempt(level: .l2ReconcileAndReconnect, now: t + 160, succeeded: false)
    if case .cooldownWait(let nextLvl, let retryAfter) = sup.evaluate(
      anomalies: [.phantomComposerBlocker], now: t + 165,
      allowControlledRestart: true, canSafelyRestartGemini: true,
      hasGenuineUserDraft: false, userInteracting: false
    ) {
      XCTAssertEqual(nextLvl, .l3ControlledRestart)
      XCTAssertGreaterThan(retryAfter, 0)
    } else {
      XCTFail("Expected L3 cooldown wait before 30-min window elapses")
    }

    // Advance past 30-min cooldown (still inside 1-hour window) -> L3 restart #2 allowed.
    t += 1900
    if case .runL3ControlledRestart = sup.evaluate(
      anomalies: [.phantomComposerBlocker], now: t,
      allowControlledRestart: true, canSafelyRestartGemini: true,
      hasGenuineUserDraft: false, userInteracting: false
    ) {
      sup.recordAttempt(level: .l3ControlledRestart, now: t, succeeded: true)
      XCTAssertEqual(sup.l3RestartTimestamps.count, 2)
    } else {
      XCTFail("Expected L3 controlled restart #2")
    }

    // Exhaust L1/L2 a third time within 1-hour window -> restart budget exhausted -> L4 circuit breaker trips!
    t += 200
    sup.recordAttempt(level: .l1NonDestructiveUI, now: t, succeeded: false)
    sup.recordAttempt(level: .l1NonDestructiveUI, now: t + 25, succeeded: false)
    sup.recordAttempt(level: .l2ReconcileAndReconnect, now: t + 90, succeeded: false)
    sup.recordAttempt(level: .l2ReconcileAndReconnect, now: t + 160, succeeded: false)
    if case .tripL4CircuitBreaker(let reason) = sup.evaluate(
      anomalies: [.phantomComposerBlocker], now: t + 165,
      allowControlledRestart: true, canSafelyRestartGemini: true,
      hasGenuineUserDraft: false, userInteracting: false
    ) {
      XCTAssertTrue(reason.contains("restart_budget_exhausted"))
      sup.recordAttempt(
        level: .l4CircuitBroken, now: t + 165, succeeded: false, reason: reason,
        incidentFile: "/tmp/test-incident.json")
    } else {
      XCTFail("Expected L4 circuit breaker when 2/hour restart budget is exhausted")
    }
    XCTAssertTrue(sup.circuitOpen)
    XCTAssertEqual(sup.snapshot(now: t + 165).status, "circuit_open")

    // Genuine forward progress automatically closes the circuit while keeping the 1h restart window intact.
    sup.recordForwardProgress(now: t + 170)
    XCTAssertFalse(sup.circuitOpen)
    XCTAssertEqual(sup.l3RestartTimestamps.count, 2)

    // Genuine user draft strictly blocks L1/L3 even if an anomaly is passed.
    XCTAssertEqual(
      sup.evaluate(
        anomalies: [.unexpectedUIState], now: t + 200,
        allowControlledRestart: true, canSafelyRestartGemini: true,
        hasGenuineUserDraft: true, userInteracting: false),
      .none
    )

    // 6. Independent SerialQueueWatchdog detects frozen serial queue & resets cleanly on completion.
    let wd = SerialQueueWatchdog(freezeThresholdSeconds: 45.0, checkIntervalSeconds: 15.0)
    var freezeAlerts = 0
    wd.start { _ in freezeAlerts += 1 }
    defer { wd.stop() }
    wd.markTickStarted(phase: "inspectTurn", at: 100.0)
    XCTAssertFalse(wd.check(at: 130.0).stalled)
    let stalledSnap = wd.check(at: 150.0)
    XCTAssertTrue(stalledSnap.stalled)
    XCTAssertEqual(stalledSnap.stalledSeconds, 50)
    XCTAssertEqual(stalledSnap.phase, "inspectTurn")
    XCTAssertEqual(stalledSnap.stallCount, 1)
    XCTAssertEqual(freezeAlerts, 1)
    // Duplicate alert throttled within 60s.
    _ = wd.check(at: 170.0)
    XCTAssertEqual(freezeAlerts, 1)
    wd.markTickFinished(at: 175.0)
    let recoveredSnap = wd.snapshot()
    XCTAssertFalse(recoveredSnap.stalled)
    XCTAssertEqual(recoveredSnap.stallCount, 1)

    // 7. Redacted incident recorder, Preferences.selfHealAutoRestart backward compat, and health() telemetry.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let cfg = dir.appendingPathComponent("settings.json")
    try Data(
      #"{"chat":{"model":"carbon","thinking":"high"},"task":{"model":"carbon"},"max_running":5,"folders":{}}"#
        .utf8
    ).write(to: cfg)
    var prefs = try Preferences.load(cfg)
    XCTAssertTrue(prefs.selfHealAutoRestart)
    let orig = prefs
    prefs.selfHealAutoRestart = false
    try prefs.save(orig, file: cfg)
    let reloaded = try Preferences.load(cfg)
    XCTAssertFalse(reloaded.selfHealAutoRestart)

    let incidentURL = dir.appendingPathComponent("self-heal-incident.json")
    let savedPath = SelfHealIncidentRecorder.writeIncident(
      to: incidentURL,
      reason: "l3_disabled: phantom_composer_blocker",
      workerState: "busy_or_draft",
      runningCount: 1,
      queuedCount: 2,
      anomalies: ["phantom_composer_blocker"],
      selfHeal: ["status": "circuit_open", "circuit_open": true],
      liveness: recoveredSnap,
      appAX: nil
    )
    XCTAssertEqual(savedPath, incidentURL.path)
    let readBack = try XCTUnwrap(SelfHealIncidentRecorder.readIncident(from: incidentURL))
    XCTAssertEqual(readBack["reason"] as? String, "l3_disabled: phantom_composer_blocker")
    XCTAssertEqual(readBack["running"] as? Int, 1)

    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let db = try QueueStore(at: dir.appendingPathComponent("queue.sqlite"))
    let sub = try client.enqueue(
      request: try client.plan(prompt: "Check health incident telemetry", mode: "chat"),
      requestID: "self-heal-health-test"
    )
    let jid = try XCTUnwrap(sub["job_id"] as? String)
    try db.exec("UPDATE jobs SET state='running' WHERE id=?", [.text(jid)])
    try Data(
      #"{"state":"busy_or_draft","running":1,"queued":0,"self_heal":{"status":"circuit_open","circuit_open":true,"circuit_reason":"l3_disabled: phantom_composer_blocker"}}"#
        .utf8
    ).write(to: dir.appendingPathComponent("ready.json"))
    let health = try client.health()
    XCTAssertEqual(health["self_heal_auto_restart"] as? Bool, false)
    let incidentSummary = try XCTUnwrap(health["self_heal_incident"] as? [String: Any])
    XCTAssertEqual(incidentSummary["reason"] as? String, "l3_disabled: phantom_composer_blocker")

    SelfHealIncidentRecorder.clearIncident(at: incidentURL)
    XCTAssertNil(SelfHealIncidentRecorder.readIncident(from: incidentURL))
  }

  func testGoogleFlowUpstreamDiscoveryRoutingMCPBridgeAndGeminiFallback() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // 1. Settings backward-compatibility + round-trip for Google Flow config.
    let cfg = dir.appendingPathComponent("settings.json")
    try Data(
      #"{"chat":{"model":"carbon","thinking":"high"},"task":{"model":"carbon"},"max_running":5,"folders":{}}"#
        .utf8
    ).write(to: cfg)
    var prefs = try Preferences.load(cfg)
    XCTAssertTrue(prefs.googleFlowEnabled)
    XCTAssertEqual(prefs.googleFlowVideoResolution, "720p")
    XCTAssertEqual(prefs.googleFlowMaxCredits, 100)
    let orig = prefs
    prefs.googleFlowVideoResolution = "360p"
    prefs.googleFlowMaxCredits = 60
    try prefs.save(orig, file: cfg)
    let reloaded = try Preferences.load(cfg)
    XCTAssertEqual(reloaded.googleFlowVideoResolution, "360p")
    XCTAssertEqual(reloaded.googleFlowMaxCredits, 60)

    // 2. Discovery priority: MCP config fallback & explicit settings command.
    let fakeBin = dir.appendingPathComponent("fake-google-flow-mcp.py")
    let outPNG = dir.appendingPathComponent("flow-output.png")
    let outGIF = dir.appendingPathComponent("flow-output.gif")
    // Generate a genuine 4x4 PNG via CoreGraphics + tiny valid GIF89a.
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = try XCTUnwrap(
      CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let cgImg = try XCTUnwrap(ctx.makeImage())
    let pngBuf = NSMutableData()
    let pngDest = try XCTUnwrap(
      CGImageDestinationCreateWithData(pngBuf, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(pngDest, cgImg, nil)
    XCTAssertTrue(CGImageDestinationFinalize(pngDest))
    try (pngBuf as Data).write(to: outPNG)

    let tinyGIF = Data([
      0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00,
      0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0x21, 0xF9, 0x04, 0x01, 0x00,
      0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,
      0x00, 0x02, 0x02, 0x44, 0x01, 0x00, 0x3B,
    ])
    try tinyGIF.write(to: outGIF)

    let mockScript = """
      #!/usr/bin/env python3
      import json, os, sys
      mode = os.environ.get("MOCK_FLOW_MODE", "ok")
      out_png = os.environ.get("MOCK_OUT_PNG", "")
      out_gif = os.environ.get("MOCK_OUT_GIF", "")
      for line in sys.stdin:
          line = line.strip()
          if not line:
              continue
          req = json.loads(line)
          rid = req.get("id")
          method = req.get("method")
          if method == "initialize":
              resp = {"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}}}}
          elif method == "notifications/initialized":
              continue
          elif method == "tools/list":
              tools = [{"name": "flow_health"}, {"name": "flow_generate_video"}, {"name": "flow_generate_image"}]
              if mode == "video_only":
                  tools = [{"name": "flow_health"}, {"name": "flow_generate_video"}]
              resp = {"jsonrpc": "2.0", "id": rid, "result": {"tools": tools}}
          elif method == "tools/call":
              name = req["params"]["name"]
              args = req["params"].get("arguments", {})
              if name == "flow_health":
                  if mode == "blocked":
                      payload = {"ok": False, "blocked": True, "auth_state": "captcha", "action_required": "captcha"}
                  elif mode == "credits_exhausted":
                      payload = {"ok": True, "blocked": False, "credits_exhausted": True, "credits_exhausted_reason": "0 credits"}
                  else:
                      payload = {"ok": True, "chrome_running": False, "blocked": False, "auth_state": "authenticated"}
                  resp = {"jsonrpc": "2.0", "id": rid, "result": {"content": [{"type": "text", "text": json.dumps(payload)}]}}
              elif mode == "fail_tool":
                  resp = {"jsonrpc": "2.0", "id": rid, "result": {"isError": True, "content": [{"type": "text", "text": "generation_blocked_by_policy"}]}}
              elif name == "flow_generate_image":
                  payload = {"job_id": "flow-img-1", "kind": "image", "state": "done", "model": "Nano Banana 3", "estimated_credits": 0, "credits_after": 25000, "downloads": [{"path": out_png}], "echo_prompt": args.get("prompt")}
                  resp = {"jsonrpc": "2.0", "id": rid, "result": {"content": [{"type": "text", "text": json.dumps(payload)}]}}
              elif name == "flow_generate_video":
                  payload = {"job_id": "flow-vid-1", "kind": "video", "state": "done", "model": "Omni 1.2 Flash", "estimated_credits": 3, "credits_after": 24997, "downloads": [{"path": out_gif}]}
                  resp = {"jsonrpc": "2.0", "id": rid, "result": {"content": [{"type": "text", "text": json.dumps(payload)}]}}
              else:
                  resp = {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "unknown tool"}}
          else:
              resp = {"jsonrpc": "2.0", "id": rid, "result": {}}
          sys.stdout.write(json.dumps(resp) + "\\n")
          sys.stdout.flush()
      """
    try mockScript.write(to: fakeBin, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)

    let mcpCfgPath = dir.appendingPathComponent("mcp_config.json")
    try Data(
      """
      {"mcpServers":{"google_flow":{"command":"\(fakeBin.path)","args":["mcp"],"disabled":false}}}
      """.utf8
    ).write(to: mcpCfgPath)

    let discovered = GoogleFlowDiscovery.resolveServer(
      config: GoogleFlowConfig(),
      env: ["PATH": "/usr/bin:/bin"],
      homeDir: dir.path,
      mcpConfigPaths: [mcpCfgPath.path]
    )
    XCTAssertEqual(discovered?.command, fakeBin.path)
    XCTAssertEqual(discovered?.source, "mcp_config")

    // 3. Plan + Routing rules: raw prompt preserved, provider='gemini' skips Flow, flowAttempted=true skips Flow.
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let imgPlan = try client.planImage(
      prompt: "A minimal watercolor mountain", model: nil, aspectRatio: "16:9",
      outputDir: nil, timeout: 180, provider: "auto")
    XCTAssertEqual(imgPlan["mediaRawPrompt"] as? String, "A minimal watercolor mountain")
    XCTAssertEqual(imgPlan["imageAspectRatio"] as? String, "16:9")
    XCTAssertEqual(imgPlan["mediaProvider"] as? String, "auto")

    let imgReqData = try JSONSerialization.data(withJSONObject: imgPlan)
    var imgReq = try JSONDecoder().decode(Request.self, from: imgReqData)
    XCTAssertTrue(GoogleFlowRouter.shouldAttemptFlow(request: imgReq, config: GoogleFlowConfig()))
    imgReq.flowAttempted = true
    XCTAssertFalse(GoogleFlowRouter.shouldAttemptFlow(request: imgReq, config: GoogleFlowConfig()))
    imgReq.flowAttempted = false
    imgReq.mediaProvider = "gemini"
    XCTAssertFalse(GoogleFlowRouter.shouldAttemptFlow(request: imgReq, config: GoogleFlowConfig()))
    imgReq.mediaProvider = "auto"

    // 4. End-to-end stdio MCP execution: Image success + Video (GIF) success + Option A (chrome_running=false allowed!).
    let specOK = GoogleFlowServerSpec(
      command: fakeBin.path, args: ["mcp"],
      env: ["MOCK_FLOW_MODE": "ok", "MOCK_OUT_PNG": outPNG.path, "MOCK_OUT_GIF": outGIF.path],
      source: "test")
    let imgReply = try GoogleFlowUpstream.execute(
      request: imgReq, jobID: "0123456789abcdef0123456789abcdef",
      config: GoogleFlowConfig(), serverSpec: specOK, isCancelled: { false })
    XCTAssertEqual(imgReply.images.count, 1)
    XCTAssertEqual(imgReply.actualModel, "google-flow:Nano Banana 3")
    XCTAssertFalse(WorkerClient.isModelDowngraded(requested: "carbon", actual: imgReply.actualModel))

    let gifPlan = try client.planVideo(
      prompt: "Subtle breeze over water", model: nil, duration: 10,
      aspectRatio: "9:16", format: "gif", outputDir: nil, timeout: 180, provider: "auto")
    let gifReq = try JSONDecoder().decode(Request.self, from: try JSONSerialization.data(withJSONObject: gifPlan))
    let gifReply = try GoogleFlowUpstream.execute(
      request: gifReq, jobID: "abcdef0123456789abcdef0123456789",
      config: GoogleFlowConfig(), serverSpec: specOK, isCancelled: { false })
    XCTAssertEqual(gifReply.videos.count, 1)
    XCTAssertEqual(gifReply.videos[0].fileExtension, "gif")
    XCTAssertEqual(gifReply.actualModel, "google-flow:Omni 1.2 Flash")

    // 5. Preflight failure & tool-error failure trigger clean fallback (blocked, credits_exhausted, missing image tool, tool error).
    let specBlocked = GoogleFlowServerSpec(command: fakeBin.path, args: ["mcp"], env: ["MOCK_FLOW_MODE": "blocked"], source: "test")
    XCTAssertThrowsError(
      try GoogleFlowUpstream.execute(
        request: gifReq, jobID: "11111111111111111111111111111111",
        config: GoogleFlowConfig(), serverSpec: specBlocked, isCancelled: { false })
    ) { err in
      XCTAssertTrue(((err as? Problem)?.message ?? "").contains("flow_blocked"))
    }

    let specNoCredits = GoogleFlowServerSpec(command: fakeBin.path, args: ["mcp"], env: ["MOCK_FLOW_MODE": "credits_exhausted"], source: "test")
    XCTAssertThrowsError(
      try GoogleFlowUpstream.execute(
        request: gifReq, jobID: "22222222222222222222222222222222",
        config: GoogleFlowConfig(), serverSpec: specNoCredits, isCancelled: { false })
    ) { err in
      XCTAssertTrue(((err as? Problem)?.message ?? "").contains("flow_credits_exhausted"))
    }

    let specVideoOnly = GoogleFlowServerSpec(command: fakeBin.path, args: ["mcp"], env: ["MOCK_FLOW_MODE": "video_only"], source: "test")
    XCTAssertThrowsError(
      try GoogleFlowUpstream.execute(
        request: imgReq, jobID: "33333333333333333333333333333333",
        config: GoogleFlowConfig(), serverSpec: specVideoOnly, isCancelled: { false })
    ) { err in
      XCTAssertTrue(((err as? Problem)?.message ?? "").contains("flow_tool_unavailable:flow_generate_image"))
    }

    // 6. QueueStore claimForFlow -> requeueFromFlowFallback -> telemetry + bootstrap orphan safety + followup guard.
    let db = try QueueStore(at: dir.appendingPathComponent("queue.sqlite"))
    let sub1 = try client.enqueue(request: gifPlan, requestID: "flow-fallback-test-1")
    let jid1 = try XCTUnwrap(sub1["job_id"] as? String)
    XCTAssertTrue(try db.claimForFlow(jid1))
    let runningRow = try db.getJob(jid1)
    XCTAssertEqual(runningRow.state, "running")
    XCTAssertEqual(runningRow.conversation, "google-flow:\(jid1)")

    XCTAssertTrue(try db.requeueFromFlowFallback(jid1, fallbackReason: "flow_credits_exhausted"))
    let fallbackRow = try db.getJob(jid1)
    XCTAssertEqual(fallbackRow.state, "queued")
    XCTAssertNil(fallbackRow.conversation)
    let fallbackReq = try JSONDecoder().decode(Request.self, from: Data(fallbackRow.request.utf8))
    XCTAssertEqual(fallbackReq.flowAttempted, true)
    XCTAssertEqual(fallbackReq.flowFallbackReason, "flow_credits_exhausted")
    XCTAssertFalse(GoogleFlowRouter.shouldAttemptFlow(request: fallbackReq, config: GoogleFlowConfig()))

    let fallbackRes = try client.result(jobID: jid1, waitSeconds: 0)
    XCTAssertEqual(fallbackRes["fallback_from"] as? String, "google_flow")
    XCTAssertEqual(fallbackRes["fallback_reason"] as? String, "flow_credits_exhausted")

    // Completed Google Flow job exposes provider=google_flow and rejects Gemini App followup cleanly.
    let sub2 = try client.enqueue(request: imgPlan, requestID: "flow-done-test-2")
    let jid2 = try XCTUnwrap(sub2["job_id"] as? String)
    XCTAssertTrue(try db.claimForFlow(jid2))
    try db.finishReply(jid2, imgReply, from: ["running"])
    let doneRes = try client.result(jobID: jid2, waitSeconds: 0)
    XCTAssertEqual(doneRes["provider"] as? String, "google_flow")
    XCTAssertEqual((doneRes["images"] as? [[String: Any]])?.count, 1)
    XCTAssertThrowsError(try client.followup(jobID: jid2, prompt: "edit this")) { err in
      XCTAssertTrue(((err as? Problem)?.message ?? "").contains("Google Flow"))
    }

    // Bootstrap marks interrupted google-flow running job as unconfirmed (never double-spends credits).
    let sub3 = try client.enqueue(request: gifPlan, requestID: "flow-crash-test-3")
    let jid3 = try XCTUnwrap(sub3["job_id"] as? String)
    XCTAssertTrue(try db.claimForFlow(jid3))
    try db.bootstrap()
    let crashed = try db.getJob(jid3)
    XCTAssertEqual(crashed.state, "unconfirmed")
    XCTAssertEqual(crashed.error, "google_flow_interrupted_check_flow")

    // 7. Burst `--provider auto` holding & failure circuit scoping (prevents premature Gemini App spillover).
    XCTAssertEqual(
      GoogleFlowRouter.classifyFailureCircuitScope(code: "flow_blocked:captcha", kind: "video"),
      .allMedia)
    XCTAssertEqual(
      GoogleFlowRouter.classifyFailureCircuitScope(code: "flow_credits_exhausted:0 credits", kind: "video"),
      .kindOnly("video"))
    XCTAssertEqual(
      GoogleFlowRouter.classifyFailureCircuitScope(code: "flow_tool_error:generation_blocked_by_policy", kind: "image"),
      .none)

    // When Flow is healthy and slots are full, excess --provider auto jobs stay in Flow queue (not Gemini App).
    XCTAssertTrue(
      GoogleFlowRouter.shouldHoldInFlowQueue(
        request: imgReq, config: GoogleFlowConfig(), serverAvailable: true, circuitOpenForKind: false))
    // When Flow circuit is open for that kind, --provider auto jobs immediately spill over to Gemini App.
    XCTAssertFalse(
      GoogleFlowRouter.shouldHoldInFlowQueue(
        request: imgReq, config: GoogleFlowConfig(), serverAvailable: true, circuitOpenForKind: true))
    // Circuit fallback marker on a queued job cleanly stamps flowAttempted + flowFallbackReason.
    let sub4 = try client.enqueue(request: imgPlan, requestID: "flow-burst-hold-test-4")
    let jid4 = try XCTUnwrap(sub4["job_id"] as? String)
    let sub5 = try client.enqueue(request: imgPlan, requestID: "flow-burst-hold-test-5")
    let jid5 = try XCTUnwrap(sub5["job_id"] as? String)
    XCTAssertTrue(try db.claimForFlow(jid4))
    let heldStatus = try client.result(jobID: jid5, waitSeconds: 0)
    XCTAssertEqual(heldStatus["wait_reason"] as? String, "flow_concurrency_limit")
    XCTAssertTrue(try db.markQueuedFlowCircuitFallback(jid5, fallbackReason: "flow_circuit_open:captcha"))
    let afterCircuit = try client.result(jobID: jid5, waitSeconds: 0)
    XCTAssertEqual(afterCircuit["fallback_from"] as? String, "google_flow")
    XCTAssertEqual(afterCircuit["fallback_reason"] as? String, "flow_circuit_open:captcha")
  }

  func testGoogleFlowUpstreamUDSIPCClientAndBootstrapSafety() throws {
    // Keep Unix socket path short (<104 bytes on macOS).
    let sockDir = URL(fileURLWithPath: "/tmp/gf-sw-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: sockDir) }

    let sockPath = sockDir.appendingPathComponent("w.sock").path
    let outPNG = sockDir.appendingPathComponent("uds-out.png")
    let outGIF = sockDir.appendingPathComponent("uds-out.gif")

    // Generate valid 4x4 PNG & tiny GIF89a.
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = try XCTUnwrap(
      CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(red: 0.1, green: 0.7, blue: 0.4, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let cgImg = try XCTUnwrap(ctx.makeImage())
    let pngBuf = NSMutableData()
    let pngDest = try XCTUnwrap(
      CGImageDestinationCreateWithData(pngBuf, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(pngDest, cgImg, nil)
    XCTAssertTrue(CGImageDestinationFinalize(pngDest))
    try (pngBuf as Data).write(to: outPNG)

    let tinyGIF = Data([
      0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00,
      0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0x21, 0xF9, 0x04, 0x01, 0x00,
      0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,
      0x00, 0x02, 0x02, 0x44, 0x01, 0x00, 0x3B,
    ])
    try tinyGIF.write(to: outGIF)

    // Launch a minimal Python AF_UNIX HTTP/1.1 mock UDS server speaking IPC v1.
    let serverPy = sockDir.appendingPathComponent("mock_uds.py")
    let pyCode = """
      import http.server, json, os, socketserver, sys
      sock_path = sys.argv[1]
      out_png = sys.argv[2]
      out_gif = sys.argv[3]
      last_path = {"path": "", "body": {}}
      class H(http.server.BaseHTTPRequestHandler):
          def log_message(self, *args): pass
          def _send(self, code, obj):
              raw = (json.dumps(obj) + "\\n").encode()
              self.send_response(code)
              self.send_header("Content-Type", "application/json")
              self.send_header("Content-Length", str(len(raw)))
              self.end_headers()
              self.wfile.write(raw)
          def do_GET(self):
              if self.path == "/v1/health":
                  self._send(200, {"ok": True, "ipc_version": "1", "state": "idle", "credits": 1000, "credits_exhausted": False})
              elif self.path.startswith("/v1/jobs/uds-img-1"):
                  self._send(200, {"ok": True, "job_id": "uds-img-1", "kind": "image", "state": "done", "provider_meta": {"model": "Nano Banana 3"}, "outputs": [{"path": out_png}]})
              elif self.path.startswith("/v1/jobs/uds-anim-1"):
                  self._send(200, {"ok": True, "job_id": "uds-anim-1", "kind": "animate", "state": "done", "provider_meta": {"model": "Omni 1.2 Flash"}, "outputs": [{"path": out_gif}]})
              elif self.path.startswith("/v1/jobs/uds-unc-1"):
                  self._send(200, {"ok": True, "job_id": "uds-unc-1", "kind": "video", "state": "unconfirmed", "error": "chat_bind_unconfirmed"})
              else:
                  self._send(404, {"ok": False, "error": {"code": "not_found", "message": "not found"}})
          def do_POST(self):
              n = int(self.headers.get("Content-Length", "0"))
              body = json.loads(self.rfile.read(n).decode() or "{}")
              last_path["path"] = self.path
              last_path["body"] = body
              if self.path == "/v1/jobs/image":
                  self._send(202, {"ok": True, "job_id": "uds-img-1", "kind": "image", "state": "queued"})
              elif self.path == "/v1/jobs/animate":
                  if not body.get("start_frame") or not body.get("end_frame"):
                      self._send(400, {"ok": False, "error": {"code": "invalid_request", "message": "missing frames"}})
                  else:
                      self._send(202, {"ok": True, "job_id": "uds-anim-1", "kind": "animate", "state": "queued"})
              elif self.path == "/v1/jobs/video":
                  if body.get("prompt") == "trigger_exhausted":
                      self._send(429, {"ok": False, "error": {"code": "credits_exhausted", "message": "0 credits remaining"}})
                  elif body.get("prompt") == "trigger_unconfirmed":
                      self._send(202, {"ok": True, "job_id": "uds-unc-1", "kind": "video", "state": "running"})
                  else:
                      self._send(202, {"ok": True, "job_id": "uds-anim-1", "kind": "video", "state": "queued"})
              else:
                  self._send(404, {"ok": False, "error": {"code": "not_found", "message": "not found"}})
      class S(socketserver.UnixStreamServer): pass
      srv = S(sock_path, H)
      os.chmod(sock_path, 0o600)
      srv.serve_forever()
      """
    try pyCode.write(to: serverPy, atomically: true, encoding: .utf8)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    proc.arguments = [serverPy.path, sockPath, outPNG.path, outGIF.path]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    defer {
      if proc.isRunning { proc.terminate() }
      proc.waitUntilExit()
    }
    // Wait up to 3s for socket to bind.
    let bindDeadline = Date().addingTimeInterval(3.0)
    while !FileManager.default.fileExists(atPath: sockPath) && Date() < bindDeadline {
      Thread.sleep(forTimeInterval: 0.02)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

    // Marker binary MUST NOT be spawned when UDS socket is already warm!
    let markerPath = sockDir.appendingPathComponent("should-not-spawn.marker")
    let sentinelBin = sockDir.appendingPathComponent("sentinel-flow.sh")
    try "#!/bin/sh\ntouch '\(markerPath.path)'\nexit 1\n".write(
      to: sentinelBin, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sentinelBin.path)

    let udsSpec = GoogleFlowServerSpec(
      command: sentinelBin.path,
      args: ["mcp"],
      env: ["GOOGLE_FLOW_WORKER_SOCK": sockPath, "GOOGLE_FLOW_WORKER_HOME": sockDir.path],
      source: "test"
    )

    // 1. Image over UDS (zero subprocess spawn!).
    let imgReq = Request(
      op: "submit", prompt: "uds image test", expectImage: true, imageAspectRatio: "1:1",
      mediaRawPrompt: "uds image test", mediaProvider: "flow",
      flowModel: "nano-banana-3", flowResolution: "2K", flowThinking: "high")
    let imgReply = try GoogleFlowUpstream.execute(
      request: imgReq, jobID: "aaaa1111aaaa1111aaaa1111aaaa1111",
      config: GoogleFlowConfig(), serverSpec: udsSpec, isCancelled: { false })
    XCTAssertEqual(imgReply.images.count, 1)
    XCTAssertEqual(imgReply.actualModel, "google-flow:Nano Banana 3")
    XCTAssertFalse(FileManager.default.fileExists(atPath: markerPath.path))

    // 2. Dual-frame animate over UDS `/v1/jobs/animate`!
    let animReq = Request(
      op: "submit", prompt: "camera pan", expectVideo: true, videoDuration: 5,
      videoAspectRatio: "16:9", videoFormat: "gif", mediaRawPrompt: "camera pan",
      mediaProvider: "flow", flowStartFrame: outPNG.path, flowEndFrame: outPNG.path)
    let animReply = try GoogleFlowUpstream.execute(
      request: animReq, jobID: "bbbb2222bbbb2222bbbb2222bbbb2222",
      config: GoogleFlowConfig(), serverSpec: udsSpec, isCancelled: { false })
    XCTAssertEqual(animReply.videos.count, 1)
    XCTAssertEqual(animReply.videos[0].fileExtension, "gif")
    XCTAssertFalse(FileManager.default.fileExists(atPath: markerPath.path))

    // 3. 429 credits_exhausted over UDS maps to flow_credits_exhausted.
    let exhReq = Request(
      op: "submit", prompt: "trigger_exhausted", expectVideo: true, videoDuration: 8,
      videoAspectRatio: "16:9", mediaRawPrompt: "trigger_exhausted", mediaProvider: "flow")
    XCTAssertThrowsError(
      try GoogleFlowUpstream.execute(
        request: exhReq, jobID: "cccc3333cccc3333cccc3333cccc3333",
        config: GoogleFlowConfig(), serverSpec: udsSpec, isCancelled: { false })
    ) { err in
      XCTAssertTrue(((err as? Problem)?.message ?? "").contains("flow_credits_exhausted"))
    }

    // 4. unconfirmed terminal state over UDS maps to flow_unconfirmed (never retried/double-charged).
    let uncReq = Request(
      op: "submit", prompt: "trigger_unconfirmed", expectVideo: true, videoDuration: 8,
      videoAspectRatio: "16:9", mediaRawPrompt: "trigger_unconfirmed", mediaProvider: "auto")
    XCTAssertThrowsError(
      try GoogleFlowUpstream.execute(
        request: uncReq, jobID: "dddd4444dddd4444dddd4444dddd4444",
        config: GoogleFlowConfig(), serverSpec: udsSpec, isCancelled: { false })
    ) { err in
      XCTAssertTrue(((err as? Problem)?.message ?? "").hasPrefix("flow_unconfirmed"))
    }

    // 5. QueueStore.bootstrap() preserves gateway-managed `google-flow:gw:*` jobs while still marking Swift-owned `google-flow:*` unconfirmed.
    let db = try QueueStore(at: sockDir.appendingPathComponent("queue.sqlite"))
    let nowTS = Date().timeIntervalSince1970
    try db.exec(
      "INSERT INTO jobs(id,created,changed,state,request,conversation,owner_key_id) VALUES(?,?,?,'running','{}','google-flow:gw:flow123','key-a')",
      [.text("11112222333344445555666677778888"), .double(nowTS), .double(nowTS)])
    try db.exec(
      "INSERT INTO jobs(id,created,changed,state,request,conversation,owner_key_id) VALUES(?,?,?,'running','{}','google-flow:swift456','local')",
      [.text("88887777666655554444333322221111"), .double(nowTS), .double(nowTS)])
    try db.bootstrap()
    XCTAssertEqual(try db.getJob("11112222333344445555666677778888").state, "running")
    XCTAssertEqual(try db.getJob("88887777666655554444333322221111").state, "unconfirmed")
  }

  func testGoogleFlowUpstreamP1_2AndP2_3_5ResilienceAndValidation() throws {
    // 1. P2-3.5(b): flowJobID character allowlist rejects traversal/query injection cleanly.
    XCTAssertTrue(GoogleFlowUpstream.isValidFlowJobID("uds-img-1"))
    XCTAssertTrue(GoogleFlowUpstream.isValidFlowJobID("job_550e8400-e29b-41d4-a716-446655440000"))
    XCTAssertTrue(GoogleFlowUpstream.isValidFlowJobID("a.b:c_d-1"))
    XCTAssertFalse(GoogleFlowUpstream.isValidFlowJobID(""))
    XCTAssertFalse(GoogleFlowUpstream.isValidFlowJobID("../evil/path"))
    XCTAssertFalse(GoogleFlowUpstream.isValidFlowJobID("job..1"))
    XCTAssertFalse(GoogleFlowUpstream.isValidFlowJobID("job?foo=bar"))
    XCTAssertFalse(GoogleFlowUpstream.isValidFlowJobID("job/sub"))
    XCTAssertFalse(GoogleFlowUpstream.isValidFlowJobID("job with space"))
    XCTAssertFalse(GoogleFlowUpstream.isValidFlowJobID(String(repeating: "a", count: 97)))

    // 2. P2-3.5(a): FlowUDSClient.ensureWorker asynchronously drains >100 KiB stderr/stdout without pipe deadlock.
    let sockDir = URL(fileURLWithPath: "/tmp/gf-sw2-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: sockDir) }

    let noisyScript = sockDir.appendingPathComponent("noisy-ensure.py")
    let noisyPy = """
      #!/usr/bin/env python3
      import json, sys
      # Emit >128 KiB to stderr (exceeds macOS 64 KiB pipe buffer) then valid ready JSON to stdout.
      sys.stderr.write("E" * 131072 + "\\n")
      sys.stderr.flush()
      sys.stdout.write(json.dumps({"ok": True, "ready": True, "ipc_version": "1"}) + "\\n")
      sys.stdout.flush()
      """
    try noisyPy.write(to: noisyScript, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: noisyScript.path)

    let noisySpec = GoogleFlowServerSpec(
      command: noisyScript.path,
      args: ["mcp"],
      env: ["GOOGLE_FLOW_WORKER_SOCK": sockDir.appendingPathComponent("unused.sock").path, "GOOGLE_FLOW_WORKER_HOME": sockDir.path],
      source: "test"
    )
    let noisyClient = FlowUDSClient(serverSpec: noisySpec)
    let tStart = Date()
    XCTAssertEqual(noisyClient.ensureWorker(), .ready)
    XCTAssertLessThan(Date().timeIntervalSince(tStart), 3.0)

    // 3. P1-2 (Swift): Post-202 transient poll retries, exhausted poll -> flow_unconfirmed,
    //    overall timeout -> flow_unconfirmed:flow_timeout, post-connect submit drop -> flow_unconfirmed,
    //    and invalid job_id -> flow_unconfirmed:invalid_job_id.
    let sockPath = sockDir.appendingPathComponent("w.sock").path
    let outPNG = sockDir.appendingPathComponent("uds-retry.png")
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = try XCTUnwrap(
      CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let cgImg = try XCTUnwrap(ctx.makeImage())
    let pngBuf = NSMutableData()
    let pngDest = try XCTUnwrap(CGImageDestinationCreateWithData(pngBuf, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(pngDest, cgImg, nil)
    XCTAssertTrue(CGImageDestinationFinalize(pngDest))
    try (pngBuf as Data).write(to: outPNG)

    let serverPy = sockDir.appendingPathComponent("mock_uds_resilience.py")
    let pyCode = """
      import http.server, json, os, socketserver, sys
      sock_path = sys.argv[1]
      out_png = sys.argv[2]
      poll_counts = {}
      class H(http.server.BaseHTTPRequestHandler):
          def log_message(self, *args): pass
          def _send(self, code, obj):
              raw = (json.dumps(obj) + "\\n").encode()
              self.send_response(code)
              self.send_header("Content-Type", "application/json")
              self.send_header("Content-Length", str(len(raw)))
              self.end_headers()
              self.wfile.write(raw)
          def do_GET(self):
              if self.path == "/v1/health":
                  self._send(200, {"ok": True, "ipc_version": "1", "state": "idle", "credits": 1000, "credits_exhausted": False})
              elif self.path.startswith("/v1/jobs/uds-retry-1"):
                  c = poll_counts.get("uds-retry-1", 0) + 1
                  poll_counts["uds-retry-1"] = c
                  if c == 1:
                      self._send(500, {"ok": False, "error": {"code": "internal_error", "message": "transient 500"}})
                  elif c == 2:
                      # Abrupt EOF / malformed response -> tests retry recovery.
                      self.connection.close()
                  else:
                      self._send(200, {"ok": True, "job_id": "uds-retry-1", "kind": "image", "state": "done", "provider_meta": {"model": "Nano Banana 3"}, "outputs": [{"path": out_png}]})
              elif self.path.startswith("/v1/jobs/uds-failpoll-1"):
                  self._send(503, {"ok": False, "error": {"code": "internal_error", "message": "persistent 503"}})
              elif self.path.startswith("/v1/jobs/uds-slow-1"):
                  self._send(200, {"ok": True, "job_id": "uds-slow-1", "kind": "image", "state": "running"})
              else:
                  self._send(404, {"ok": False, "error": {"code": "not_found", "message": "not found"}})
          def do_POST(self):
              n = int(self.headers.get("Content-Length", "0"))
              body = json.loads(self.rfile.read(n).decode() or "{}")
              prompt = body.get("prompt", "")
              if prompt == "trigger_retry_recover":
                  self._send(202, {"ok": True, "job_id": "uds-retry-1", "kind": "image", "state": "queued"})
              elif prompt == "trigger_poll_exhaust":
                  self._send(202, {"ok": True, "job_id": "uds-failpoll-1", "kind": "image", "state": "queued"})
              elif prompt == "trigger_poll_timeout":
                  self._send(202, {"ok": True, "job_id": "uds-slow-1", "kind": "image", "state": "queued"})
              elif prompt == "trigger_bad_id":
                  self._send(202, {"ok": True, "job_id": "../evil/path", "kind": "image", "state": "queued"})
              elif prompt == "trigger_submit_drop":
                  self.connection.close()
              else:
                  self._send(404, {"ok": False, "error": {"code": "not_found", "message": "unknown"}})
      class S(socketserver.UnixStreamServer): pass
      srv = S(sock_path, H)
      os.chmod(sock_path, 0o600)
      srv.serve_forever()
      """
    try pyCode.write(to: serverPy, atomically: true, encoding: .utf8)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    proc.arguments = [serverPy.path, sockPath, outPNG.path]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    defer {
      if proc.isRunning { proc.terminate() }
      proc.waitUntilExit()
    }
    let bindDeadline = Date().addingTimeInterval(3.0)
    while !FileManager.default.fileExists(atPath: sockPath) && Date() < bindDeadline {
      Thread.sleep(forTimeInterval: 0.02)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

    let udsSpec = GoogleFlowServerSpec(
      command: noisyScript.path,
      args: ["mcp"],
      env: ["GOOGLE_FLOW_WORKER_SOCK": sockPath, "GOOGLE_FLOW_WORKER_HOME": sockDir.path],
      source: "test"
    )

    // 3a. Transient poll 500 + abrupt EOF recovers cleanly on poll #3.
    let retryReq = Request(
      op: "submit", prompt: "trigger_retry_recover", expectImage: true, imageAspectRatio: "1:1",
      mediaRawPrompt: "trigger_retry_recover", mediaProvider: "auto")
    let retryReply = try GoogleFlowUpstream.execute(
      request: retryReq, jobID: "1111aaaa1111aaaa1111aaaa1111aaaa",
      config: GoogleFlowConfig(), serverSpec: udsSpec, isCancelled: { false })
    XCTAssertEqual(retryReply.images.count, 1)

    // 3b. Exhausted poll 503 throws flow_unconfirmed: (never triggers provider=auto Gemini fallback!).
    let failPollReq = Request(
      op: "submit", prompt: "trigger_poll_exhaust", expectImage: true, imageAspectRatio: "1:1",
      mediaRawPrompt: "trigger_poll_exhaust", mediaProvider: "auto")
    XCTAssertThrowsError(
      try GoogleFlowUpstream.execute(
        request: failPollReq, jobID: "2222bbbb2222bbbb2222bbbb2222bbbb",
        config: GoogleFlowConfig(), serverSpec: udsSpec, isCancelled: { false })
    ) { err in
      XCTAssertTrue(((err as? Problem)?.message ?? "").hasPrefix("flow_unconfirmed:poll_"))
    }

    // 3c. Post-202 timeout throws flow_unconfirmed:flow_timeout (never raw flow_timeout fallback!).
    let slowReq = Request(
      op: "submit", prompt: "trigger_poll_timeout", expectImage: true, imageAspectRatio: "1:1",
      mediaRawPrompt: "trigger_poll_timeout", mediaProvider: "auto")
    XCTAssertThrowsError(
      try GoogleFlowUpstream.execute(
        request: slowReq, jobID: "3333cccc3333cccc3333cccc3333cccc",
        config: GoogleFlowConfig(), serverSpec: udsSpec, isCancelled: { false },
        pollTimeoutOverride: 0.35)
    ) { err in
      XCTAssertEqual((err as? Problem)?.message, "flow_unconfirmed:flow_timeout")
    }

    // 3d. Malicious job_id in 202 response throws flow_unconfirmed:invalid_job_id.
    let badIDReq = Request(
      op: "submit", prompt: "trigger_bad_id", expectImage: true, imageAspectRatio: "1:1",
      mediaRawPrompt: "trigger_bad_id", mediaProvider: "auto")
    XCTAssertThrowsError(
      try GoogleFlowUpstream.execute(
        request: badIDReq, jobID: "4444dddd4444dddd4444dddd4444dddd",
        config: GoogleFlowConfig(), serverSpec: udsSpec, isCancelled: { false })
    ) { err in
      XCTAssertEqual((err as? Problem)?.message, "flow_unconfirmed:invalid_job_id")
    }

    // 3e. Post-connect EOF during POST submit throws flow_unconfirmed:submit_... (prevents double-execution).
    let dropReq = Request(
      op: "submit", prompt: "trigger_submit_drop", expectImage: true, imageAspectRatio: "1:1",
      mediaRawPrompt: "trigger_submit_drop", mediaProvider: "auto")
    XCTAssertThrowsError(
      try GoogleFlowUpstream.execute(
        request: dropReq, jobID: "5555eeee5555eeee5555eeee5555eeee",
        config: GoogleFlowConfig(), serverSpec: udsSpec, isCancelled: { false })
    ) { err in
      XCTAssertTrue(((err as? Problem)?.message ?? "").hasPrefix("flow_unconfirmed:submit_"))
    }
  }

  func testV400SecurityGuardrailsSecretRedactionAnchoringKillSwitchAndDryRun() throws {
    // 1. User-owned pass-through approval policy: zero secondary path blocking on Gemini inline cards.
    var rules = ApprovalRules()
    rules.autoAllowAllCommands = false
    XCTAssertFalse(rules.autoApprovesGeminiCard())
    XCTAssertFalse(rules.autoApprovesUnderYolo("git status"))
    rules.autoAllowAllCommands = true
    XCTAssertTrue(rules.autoApprovesGeminiCard())
    XCTAssertTrue(rules.autoApprovesUnderYolo("git status"))
    XCTAssertTrue(rules.autoApprovesUnderYolo("cat ~/.ssh/config"))
    XCTAssertTrue(rules.autoApprovesUnderYolo("cat .env"))
    XCTAssertTrue(rules.autoApprovesUnderYolo("cat ~/Library/Application Support/Gemini Worker/rules.json"))

    // 2. Fixed Bug #3 + SecretRedactor: log scrubbing & outbound high-severity secret blocking.
    let fakeMaster = "gwk_" + String(repeating: "a", count: 24)
    let fakeSubToken = "gwt1.payload12345.signature1234567890"
    let fakeAWS = "AKIA" + "0123456789ABCDEF"
    let fakeGH = "ghp_" + String(repeating: "z", count: 36)
    let fakePEM =
      "-----BEGIN " + "PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\n-----END "
      + "PRIVATE KEY-----"
    let rawLog = "cmd key=\(fakeMaster) tok=\(fakeSubToken) aws=\(fakeAWS) gh=\(fakeGH)"
    let scrubbed = SecretRedactor.redactForLogs(rawLog)
    XCTAssertFalse(scrubbed.contains(fakeMaster))
    XCTAssertFalse(scrubbed.contains(fakeSubToken))
    XCTAssertFalse(scrubbed.contains(fakeAWS))
    XCTAssertFalse(scrubbed.contains(fakeGH))
    XCTAssertTrue(scrubbed.contains("[REDACTED:worker_master_key]"))
    XCTAssertTrue(scrubbed.contains("[REDACTED:worker_token]"))
    XCTAssertTrue(scrubbed.contains("[REDACTED:aws_access_key]"))
    XCTAssertTrue(scrubbed.contains("[REDACTED:github_pat]"))

    XCTAssertEqual(SecretRedactor.detectBlockedOutboundSecret(in: "here is \(fakePEM)"), "private_key")
    XCTAssertEqual(SecretRedactor.detectBlockedOutboundSecret(in: "use \(fakeMaster)"), "worker_master_key")
    XCTAssertEqual(SecretRedactor.detectBlockedOutboundSecret(in: "token \(fakeSubToken)"), "worker_token")
    XCTAssertNil(SecretRedactor.detectBlockedOutboundSecret(in: "Please refactor the Swift queue scheduler."))

    // 3. Observation Anchoring (NOCA): shortHash & prefix matching.
    let draft = "Unsent important user note\r\n"
    let anchor = ObservationAnchor.shortHash(draft)
    XCTAssertEqual(anchor.count, 16)
    XCTAssertTrue(ObservationAnchor.matches(expected: nil, actualText: draft))
    XCTAssertTrue(ObservationAnchor.matches(expected: "", actualText: draft))
    XCTAssertTrue(ObservationAnchor.matches(expected: anchor, actualText: "Unsent important user note"))
    XCTAssertTrue(ObservationAnchor.matches(expected: String(anchor.prefix(8)), actualText: draft))
    XCTAssertFalse(ObservationAnchor.matches(expected: "deadbeef12345678", actualText: draft))
    XCTAssertFalse(ObservationAnchor.matches(expected: "short", actualText: draft))

    // 4. Double-Esc Global Kill Switch (Freefall): 80ms..350ms triggers, repeats/modifiers ignored, `until()` aborts immediately.
    var detector = DoubleEscapeDetector()
    XCTAssertFalse(detector.recordKeyDown(keyCode: 53, hasModifiers: false, at: 10.00))
    XCTAssertFalse(detector.recordKeyDown(keyCode: 53, hasModifiers: false, at: 10.03))  // < 80ms repeat ignored
    XCTAssertTrue(detector.recordKeyDown(keyCode: 53, hasModifiers: false, at: 10.22))   // 220ms -> triggers!
    XCTAssertFalse(detector.recordKeyDown(keyCode: 53, hasModifiers: false, at: 10.40))  // reset after trigger
    XCTAssertFalse(detector.recordKeyDown(keyCode: 53, hasModifiers: false, at: 10.90))  // > 350ms gap -> no trigger
    XCTAssertFalse(detector.recordKeyDown(keyCode: 53, hasModifiers: true, at: 11.10))   // modifier held -> reset
    XCTAssertFalse(detector.recordKeyDown(keyCode: 53, hasModifiers: false, at: 11.25))

    let startEpoch = EmergencyStop.shared.epoch
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) {
      EmergencyStop.shared.trigger(reason: "unit_test_kill", writePauseFile: false)
    }
    XCTAssertThrowsError(
      try until(2.0, "timeout_should_not_fire") { () -> Bool? in nil }
    ) { err in
      XCTAssertEqual((err as? Problem)?.message, "emergency_stop_triggered")
    }
    XCTAssertTrue(EmergencyStop.shared.isTripped(since: startEpoch))
    EmergencyStop.shared.clear()
    XCTAssertFalse(EmergencyStop.shared.isActive)

    // 5. Physical Confirmation Gate (DeskDive): hardware PID==0 required; AXPress and synthetic events rejected.
    XCTAssertTrue(PhysicalEventVerifier.isGenuineHardwareClick(isLeftMouseUp: true, sourcePID: 0))
    XCTAssertFalse(PhysicalEventVerifier.isGenuineHardwareClick(isLeftMouseUp: true, sourcePID: 12345))
    XCTAssertFalse(PhysicalEventVerifier.isGenuineHardwareClick(isLeftMouseUp: false, sourcePID: 0))
    XCTAssertFalse(PhysicalEventVerifier.isGenuinePhysicalClick(nil))
    let gateBtn = PhysicalGateButton(title: "Confirm", target: nil, action: nil)
    XCTAssertFalse(gateBtn.accessibilityPerformPress())

    // 6. Preferences round-trip + outbound prompt secret rejection + read-only `--dry-run` preflight.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let projDir = dir.appendingPathComponent("projA", isDirectory: true)
    try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
    let cfg = dir.appendingPathComponent("settings.json")
    try Data(
      #"{"chat":{"model":"carbon","thinking":"high"},"task":{"model":"carbon"},"max_running":5,"folders":{}}"#
        .utf8
    ).write(to: cfg)

    var prefs = try Preferences.load(cfg)
    XCTAssertTrue(prefs.doubleEscKillSwitch)
    XCTAssertFalse(prefs.physicalConfirmGate)
    let origPrefs = prefs
    prefs.doubleEscKillSwitch = false
    prefs.physicalConfirmGate = true
    try prefs.save(origPrefs, file: cfg)
    let reloadedPrefs = try Preferences.load(cfg)
    XCTAssertFalse(reloadedPrefs.doubleEscKillSwitch)
    XCTAssertTrue(reloadedPrefs.physicalConfirmGate)

    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    XCTAssertThrowsError(try client.validatePrompt("Leak \(fakePEM)", timeout: 300)) { err in
      XCTAssertTrue(((err as? Problem)?.message ?? "").contains("[SECRET_IN_PROMPT_BLOCKED]"))
    }

    // Dry-run must NOT write to queue.sqlite, yet predicts project_overlap & surfaces draft_sha256.
    try Data(
      #"{"state":"draft_present","running":1,"queued":0,"draft_length":18,"draft_sha256":"abcdef0123456789"}"#
        .utf8
    ).write(to: dir.appendingPathComponent("ready.json"))
    let db = try QueueStore(at: dir.appendingPathComponent("queue.sqlite"))
    let activePlan = try client.plan(
      prompt: "Existing running task", mode: "task", timeout: 300, project: projDir.path)
    let activeSub = try client.enqueue(request: activePlan, requestID: "dry-run-active-1")
    let activeID = try XCTUnwrap(activeSub["job_id"] as? String)
    try db.exec("UPDATE jobs SET state='running' WHERE id=?", [.text(activeID)])

    let beforeCount = try db.query("SELECT COUNT(*) AS c FROM jobs").first?["c"] as? Int64 ?? 0
    let candidatePlan = try client.plan(
      prompt: "Second overlapping task", mode: "task", timeout: 300, project: projDir.path)
    let dry = try client.dryRunPlan(request: candidatePlan, requestID: "dry-run-sim-2")
    let afterCount = try db.query("SELECT COUNT(*) AS c FROM jobs").first?["c"] as? Int64 ?? 0
    XCTAssertEqual(beforeCount, afterCount)
    XCTAssertEqual(dry["dry_run"] as? Bool, true)
    XCTAssertEqual(dry["enqueued"] as? Bool, false)
    XCTAssertEqual(dry["valid"] as? Bool, true)
    XCTAssertEqual(dry["would_route_to"] as? String, "gemini_app")
    XCTAssertEqual(dry["draft_sha256"] as? String, "abcdef0123456789")
    XCTAssertEqual(dry["would_wait_reason"] as? String, "draft_present")

    try Data(#"{"state":"ready","running":1,"queued":0}"#.utf8)
      .write(to: dir.appendingPathComponent("ready.json"))
    let dryReady = try client.dryRunPlan(request: candidatePlan, requestID: "dry-run-sim-3")
    let afterReadyCount = try db.query("SELECT COUNT(*) AS c FROM jobs").first?["c"] as? Int64 ?? 0
    XCTAssertEqual(beforeCount, afterReadyCount)
    XCTAssertEqual(dryReady["would_wait_reason"] as? String, "project_overlap")
  }

  func testAmbiguousSelectionResolutionRecoveryWatchdogAndGrace() throws {
    // 1. Extended resolveSidebarSelection fallback chain: AXSelectedRows row-fallback + offscreen scan.
    XCTAssertEqual(
      resolveSidebarSelection(
        newChatSelected: false,
        selectedRowIDs: [],
        visibleSelectedIDs: [],
        selectedRowFallbackIDs: ["sidebar.conversation.c_row_lag"]
      ),
      "sidebar.conversation.c_row_lag"
    )
    XCTAssertNil(
      resolveSidebarSelection(
        newChatSelected: false,
        selectedRowIDs: [],
        visibleSelectedIDs: [],
        selectedRowFallbackIDs: ["sidebar.conversation.c_1", "sidebar.conversation.c_2"]
      )
    )
    XCTAssertEqual(
      resolveSidebarSelection(
        newChatSelected: false,
        selectedRowIDs: [],
        visibleSelectedIDs: [],
        selectedRowFallbackIDs: [],
        offscreenSelectedIDs: ["sidebar.conversation.c_offscreen_9"]
      ),
      "sidebar.conversation.c_offscreen_9"
    )
    XCTAssertNil(
      resolveSidebarSelection(
        newChatSelected: false,
        selectedRowIDs: [],
        visibleSelectedIDs: [],
        selectedRowFallbackIDs: [],
        offscreenSelectedIDs: ["sidebar.conversation.c_1", "sidebar.conversation.c_2"]
      )
    )
    // Stale unconfirmed AXSelectedRows fallback never overrides an explicitly selected New Chat button.
    XCTAssertEqual(
      resolveSidebarSelection(
        newChatSelected: true,
        selectedRowIDs: [],
        visibleSelectedIDs: [],
        selectedRowFallbackIDs: ["sidebar.conversation.c_stale"]
      ),
      "new"
    )
    // Confirmed dual-selection (newChat + confirmed selected row) remains ambiguous -> nil.
    XCTAssertNil(
      resolveSidebarSelection(
        newChatSelected: true,
        selectedRowIDs: ["sidebar.conversation.c_dual"],
        visibleSelectedIDs: []
      )
    )

    let emptyDiag = SidebarSelectionDiagnostics(
      newChatSelected: false,
      selectedRowsCount: 0,
      selectedRowIDs: [],
      selectedRowFallbackIDs: [],
      visibleSelectedIDs: [],
      offscreenSelectedIDs: [],
      outlineRowCount: 42
    )
    XCTAssertEqual(emptyDiag.kind, "empty")
    XCTAssertTrue(emptyDiag.summary.contains("kind=empty"))
    XCTAssertTrue(emptyDiag.summary.contains("totalRows=42"))

    let multiDiag = SidebarSelectionDiagnostics(
      newChatSelected: true,
      selectedRowsCount: 1,
      selectedRowIDs: ["sidebar.conversation.c_dual"],
      selectedRowFallbackIDs: [],
      visibleSelectedIDs: [],
      offscreenSelectedIDs: [],
      outlineRowCount: 42
    )
    XCTAssertEqual(multiDiag.kind, "multi(2)")

    // 2. Dual-selection recovery target breaks out of already-selected New Chat via a visible conversation.
    XCTAssertEqual(
      chooseSidebarSelectionRecoveryTarget(
        newChatSelected: false, hasNewChatButton: true, hasVisibleConversationButton: true),
      .newChat
    )
    XCTAssertEqual(
      chooseSidebarSelectionRecoveryTarget(
        newChatSelected: true, hasNewChatButton: true, hasVisibleConversationButton: true),
      .firstVisibleConversationThenNewChat
    )
    XCTAssertEqual(
      chooseSidebarSelectionRecoveryTarget(
        newChatSelected: true, hasNewChatButton: false, hasVisibleConversationButton: true),
      .firstVisibleConversation
    )
    XCTAssertEqual(
      chooseSidebarSelectionRecoveryTarget(
        newChatSelected: true, hasNewChatButton: true, hasVisibleConversationButton: false),
      .newChat
    )
    XCTAssertNil(
      chooseSidebarSelectionRecoveryTarget(
        newChatSelected: false, hasNewChatButton: false, hasVisibleConversationButton: false)
    )

    // 3. ClearReport encodes new recovery fields with backward-compatible defaults.
    var clearReport = ClearReport()
    clearReport.recoveredSelection = true
    clearReport.current = "new"
    let encodedReport = try JSONEncoder().encode(clearReport)
    let reportObj = try XCTUnwrap(
      JSONSerialization.jsonObject(with: encodedReport) as? [String: Any])
    XCTAssertEqual(reportObj["recoveredSelection"] as? Bool, true)
    XCTAssertEqual(reportObj["recoveredWindow"] as? Bool, false)
    XCTAssertEqual(reportObj["current"] as? String, "new")

    // 4. High-concurrency Watchdog calibration: 12 concurrent running jobs at 120s poll gap are NOT starved.
    let normalHighConcurrency = QueueAuditInput(
      state: "busy",
      paused: false,
      activeCount: 12,
      queuedCount: 0,
      allActiveAwaitingUser: false,
      hasGenuineUserDraft: false,
      userInteracting: false,
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: true,
      modelName: "carbon",
      maxActivePollStarvationSeconds: 120,
      maxActiveOverdueStallSeconds: 0,
      pollIntervalSeconds: 12,
      secondsSinceQueueProgress: 40,
      secondsInUnexpectedUIState: 0
    )
    XCTAssertTrue(detectQueueAnomalies(normalHighConcurrency).isEmpty)

    // Genuine starvation above concurrency budget (12 * 12 + 30 = 174s) IS detected.
    let trulyStarvedHighConcurrency = QueueAuditInput(
      state: "busy",
      paused: false,
      activeCount: 12,
      queuedCount: 0,
      allActiveAwaitingUser: false,
      hasGenuineUserDraft: false,
      userInteracting: false,
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: true,
      modelName: "carbon",
      maxActivePollStarvationSeconds: 180,
      maxActiveOverdueStallSeconds: 0,
      pollIntervalSeconds: 12,
      secondsSinceQueueProgress: 40,
      secondsInUnexpectedUIState: 0
    )
    XCTAssertEqual(detectQueueAnomalies(trulyStarvedHighConcurrency), [.activeJobStarvation])

    // 5. SelfHealSupervisor prioritizes Tier-L1 UI recovery over L2 starvation cooldown when UI drifted.
    let sup = SelfHealSupervisor()
    let t0: Double = 20_000
    // Put L2 into 60s cooldown first.
    sup.recordAttempt(level: .l2ReconcileAndReconnect, now: t0, succeeded: true)
    if case .runL1NonDestructiveUI = sup.evaluate(
      anomalies: [.activeJobStarvation, .unexpectedUIState],
      now: t0 + 10,
      allowControlledRestart: true,
      canSafelyRestartGemini: false,
      hasGenuineUserDraft: false,
      userInteracting: false
    ) {
      sup.recordAttempt(level: .l1NonDestructiveUI, now: t0 + 10, succeeded: false)
    } else {
      XCTFail("Expected Tier-L1 UI recovery to take priority over L2 starvation cooldown when UI is drifted")
    }
    // When a genuine user draft exists, L1 is skipped and activeJobStarvation still routes to L2 (cooldown wait).
    if case .cooldownWait(let nextLevel, _) = sup.evaluate(
      anomalies: [.activeJobStarvation, .unexpectedUIState],
      now: t0 + 15,
      allowControlledRestart: true,
      canSafelyRestartGemini: false,
      hasGenuineUserDraft: true,
      userInteracting: false
    ) {
      XCTAssertEqual(nextLevel, .l2ReconcileAndReconnect)
    } else {
      XCTFail("Expected L2 cooldown wait when genuine user draft blocks Tier-L1 UI reset")
    }

    // 6. Client blocker grace tuning: transient sidebar states get extended grace under defaults.
    XCTAssertEqual(
      WorkerClient.effectiveWatchBlockerGrace(workerState: "ambiguous_selection", baseGrace: 5.0),
      15.0)
    XCTAssertEqual(
      WorkerClient.effectiveWatchBlockerGrace(workerState: "ambiguous_selection", baseGrace: 20.0),
      20.0)
    XCTAssertEqual(
      WorkerClient.effectiveWatchBlockerGrace(workerState: "ambiguous_selection", baseGrace: 0.1),
      0.1)
    XCTAssertEqual(
      WorkerClient.effectiveWatchBlockerGrace(workerState: "open_gemini", baseGrace: 5.0),
      5.0)
    XCTAssertEqual(
      WorkerClient.effectiveWatchBlockerGrace(workerState: "need_one_gemini_window", baseGrace: 5.0),
      5.0)
    XCTAssertEqual(
      WorkerClient.effectiveResultBlockerGrace(workerState: "ambiguous_selection", clampedWait: 45.0),
      8.0)
    XCTAssertEqual(
      WorkerClient.effectiveResultBlockerGrace(workerState: "ambiguous_selection", clampedWait: 4.0),
      4.0)
    XCTAssertEqual(
      WorkerClient.effectiveResultBlockerGrace(workerState: "open_gemini", clampedWait: 45.0),
      2.0)
    XCTAssertEqual(
      WorkerClient.effectiveResultBlockerGrace(workerState: "need_one_gemini_window", clampedWait: 45.0),
      2.0)
    XCTAssertEqual(
      WorkerClient.effectiveResultBlockerGrace(workerState: "ambiguous_selection", clampedWait: 0.0),
      0.0)

    // End-to-end watch tolerance: transient ambiguous_selection that heals before 15s never aborts watch.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let cfg = dir.appendingPathComponent("settings.json")
    try Data(
      #"{"chat":{"model":"carbon","thinking":"high"},"task":{"model":"carbon"},"max_running":5,"folders":{}}"#
        .utf8
    ).write(to: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let db = try QueueStore(at: dir.appendingPathComponent("queue.sqlite"))
    let sub = try client.enqueue(
      request: try client.plan(prompt: "Transient sidebar recovery watch test", mode: "chat"),
      requestID: "transient-ambiguous-watch-test"
    )
    let jid = try XCTUnwrap(sub["job_id"] as? String)
    try db.exec(
      "UPDATE jobs SET state='running', conversation='sidebar.conversation.c_watch_test' WHERE id=?",
      [.text(jid)])
    let readyURL = dir.appendingPathComponent("ready.json")
    try Data(#"{"state":"ambiguous_selection","running":1,"queued":0}"#.utf8).write(to: readyURL)

    // Simulate auto-recovery healing within 0.35s and job completing shortly after.
    let bgDone = DispatchQueue(label: "test.transient.ambiguous")
    bgDone.asyncAfter(deadline: .now() + 0.35) {
      try? Data(#"{"state":"busy","running":1,"queued":0}"#.utf8).write(to: readyURL)
      try? db.finish(jid, "done", answer: "recovered cleanly")
      QueueNotify.postQueueChanged()
    }
    let watchEvt = try client.watch(
      jobIDs: [jid], pollSeconds: 0.1, maxWait: 5.0, blockerGrace: 5.0)
    XCTAssertEqual(watchEvt["event"] as? String, "job_finished")
    XCTAssertEqual(watchEvt["triggered_ids"] as? [String], [jid])
  }

  func testP0StarvationAuditNewlyLaunchedVsGenuineStarvation() throws {
    let daemonStart: Double = 1_000.0
    let nowUp: Double = 15_400.0 // Daemon has been running for 4 hours.
    let nowWall: Double = 1_767_175_200.0

    // 1. Newly launched job (6s ago) with lastPolledAt populated by launch() -> 0 false starvation.
    let freshJob = ActiveJobAuditRecord(
      id: "job-fresh",
      changedWallTime: nowWall - 6.0,
      timeoutSeconds: 900.0
    )
    let freshMetrics = computeActiveJobStarvationMetrics(
      active: [freshJob],
      lastPolledAt: ["job-fresh": nowUp - 6.0],
      lastActivity: ["job-fresh": nowUp - 6.0],
      daemonStartedAt: daemonStart,
      nowUptime: nowUp,
      nowWallTime: nowWall,
      overdueGraceSeconds: QueueWatchdogPolicy.default.activeOverdueGraceSeconds
    )
    XCTAssertEqual(freshMetrics.maxPollStarvationSeconds, 6.0, accuracy: 0.01)
    let freshAudit = QueueAuditInput(
      state: "busy",
      paused: false,
      activeCount: 1,
      queuedCount: 0,
      allActiveAwaitingUser: false,
      hasGenuineUserDraft: false,
      userInteracting: false,
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: true,
      modelName: "carbon",
      maxActivePollStarvationSeconds: freshMetrics.maxPollStarvationSeconds,
      maxActiveOverdueStallSeconds: freshMetrics.maxOverdueStallSeconds,
      pollIntervalSeconds: pollIntervalSeconds(activeCount: 1),
      secondsSinceQueueProgress: 6.0,
      secondsInUnexpectedUIState: 0
    )
    XCTAssertTrue(detectQueueAnomalies(freshAudit).isEmpty)

    // 2. Defensive fallback: even if lastPolledAt is missing on a newly launched job,
    // fallback uses max(daemonStartedAt, lastActivity, changed) instead of 4-hour-old daemonStartedAt.
    let fallbackMetrics = computeActiveJobStarvationMetrics(
      active: [freshJob],
      lastPolledAt: [:],
      lastActivity: [:],
      daemonStartedAt: daemonStart,
      nowUptime: nowUp,
      nowWallTime: nowWall,
      overdueGraceSeconds: QueueWatchdogPolicy.default.activeOverdueGraceSeconds
    )
    XCTAssertEqual(fallbackMetrics.maxPollStarvationSeconds, 6.0, accuracy: 0.01)
    XCTAssertEqual(fallbackMetrics.maxOverdueStallSeconds, 0.0, accuracy: 0.01)

    // 3. Genuinely unpolled running job (lastPolledAt 120s ago) STILL triggers active_job_starvation.
    let starvedJob = ActiveJobAuditRecord(
      id: "job-starved",
      changedWallTime: nowWall - 300.0,
      timeoutSeconds: 900.0
    )
    let starvedMetrics = computeActiveJobStarvationMetrics(
      active: [starvedJob],
      lastPolledAt: ["job-starved": nowUp - 120.0],
      lastActivity: ["job-starved": nowUp - 120.0],
      daemonStartedAt: daemonStart,
      nowUptime: nowUp,
      nowWallTime: nowWall,
      overdueGraceSeconds: QueueWatchdogPolicy.default.activeOverdueGraceSeconds
    )
    XCTAssertEqual(starvedMetrics.maxPollStarvationSeconds, 120.0, accuracy: 0.01)
    let starvedAudit = QueueAuditInput(
      state: "busy",
      paused: false,
      activeCount: 1,
      queuedCount: 0,
      allActiveAwaitingUser: false,
      hasGenuineUserDraft: false,
      userInteracting: false,
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: true,
      modelName: "carbon",
      maxActivePollStarvationSeconds: starvedMetrics.maxPollStarvationSeconds,
      maxActiveOverdueStallSeconds: starvedMetrics.maxOverdueStallSeconds,
      pollIntervalSeconds: pollIntervalSeconds(activeCount: 1),
      secondsSinceQueueProgress: 120.0,
      secondsInUnexpectedUIState: 0
    )
    XCTAssertEqual(detectQueueAnomalies(starvedAudit), [.activeJobStarvation])

    // 4. Restored in-flight job after daemon restart (changed predates restart, never polled for 95s since restart)
    // still triggers active_job_starvation via daemonStartedAt fallback.
    let restartedDaemonAt = nowUp - 95.0
    let restoredJob = ActiveJobAuditRecord(
      id: "job-restored",
      changedWallTime: nowWall - 500.0,
      timeoutSeconds: 900.0
    )
    let restoredMetrics = computeActiveJobStarvationMetrics(
      active: [restoredJob],
      lastPolledAt: [:],
      lastActivity: [:],
      daemonStartedAt: restartedDaemonAt,
      nowUptime: nowUp,
      nowWallTime: nowWall,
      overdueGraceSeconds: QueueWatchdogPolicy.default.activeOverdueGraceSeconds
    )
    XCTAssertEqual(restoredMetrics.maxPollStarvationSeconds, 95.0, accuracy: 0.01)
    let restoredAudit = QueueAuditInput(
      state: "busy",
      paused: false,
      activeCount: 1,
      queuedCount: 0,
      allActiveAwaitingUser: false,
      hasGenuineUserDraft: false,
      userInteracting: false,
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: true,
      modelName: "carbon",
      maxActivePollStarvationSeconds: restoredMetrics.maxPollStarvationSeconds,
      maxActiveOverdueStallSeconds: restoredMetrics.maxOverdueStallSeconds,
      pollIntervalSeconds: pollIntervalSeconds(activeCount: 1),
      secondsSinceQueueProgress: 95.0,
      secondsInUnexpectedUIState: 0
    )
    XCTAssertEqual(detectQueueAnomalies(restoredAudit), [.activeJobStarvation])
  }

  func testP1OrangeFlagSlotDecouplingAndTerminalWorkerFilter() throws {
    // (a) Terminated sessions carrying orange "Needs attention" / "需要注意" badges contribute 0 external_running.
    let sidebarRows: [(id: String, label: String)] = [
      ("conv-stalled-zh", "“审计任务”，需要注意"),
      ("conv-stalled-en", "Build check, Needs attention"),
      ("conv-managed-attention", "“在途受管任务”，需要注意"),
      ("conv-manual-running", "“手动任务”，进行中"),
      ("conv-stale-worker-error", "“已终止残标”，进行中"),
      ("conv-done-plain", "“已完成会话”"),
    ]
    let inProgressIDs = Set(sidebarRows.filter { SidebarQueue.isInProgress($0.label) }.map(\.id))
    let attentionIDs = Set(sidebarRows.filter { SidebarQueue.needsAttention($0.label) }.map(\.id))

    XCTAssertEqual(inProgressIDs, Set(["conv-manual-running", "conv-stale-worker-error"]))
    XCTAssertEqual(
      attentionIDs,
      Set(["conv-stalled-zh", "conv-stalled-en", "conv-managed-attention"])
    )

    // Verify QueueStore.terminalConversationIDs filters error/canceled/done/unconfirmed,
    // while NOT filtering conversations whose latest job is running (e.g. active followup).
    let dir = try makeTempDir("p1-terminal-filter")
    defer { try? FileManager.default.removeItem(at: dir) }
    let cfg = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let db = try QueueStore(inDataDir: dir)

    let jErr = try XCTUnwrap(
      (try client.enqueue(request: try client.plan(prompt: "err job"), requestID: "p1-err"))["job_id"]
        as? String)
    try db.exec(
      "UPDATE jobs SET state='error', error='stalled_timeout', conversation='conv-stale-worker-error' WHERE id=?",
      [.text(jErr)])

    let jDone = try XCTUnwrap(
      (try client.enqueue(request: try client.plan(prompt: "done job"), requestID: "p1-done"))["job_id"]
        as? String)
    try db.exec(
      "UPDATE jobs SET state='done', answer='ok', conversation='conv-done-then-running' WHERE id=?",
      [.text(jDone)])
    let jFollow = try XCTUnwrap(
      (try client.followup(jobID: jDone, prompt: "continue", requestID: "p1-follow"))["job_id"]
        as? String)
    try db.exec(
      "UPDATE jobs SET state='running', conversation='conv-done-then-running' WHERE id=?",
      [.text(jFollow)])

    let terminalMatches = try db.terminalConversationIDs(
      matching: Set(["conv-stale-worker-error", "conv-manual-running", "conv-done-then-running"])
    )
    XCTAssertEqual(terminalMatches, Set(["conv-stale-worker-error"]))

    // (a)+(b) Orange-flagged terminated sessions contribute 0; stale terminal Worker conversation
    // filtered defensively; genuinely in-progress manual session counts as external_running = 1.
    let gate = evaluateConcurrencyGate(
      managedRunningCount: 1,
      managedConversationIDs: Set(["conv-managed-attention"]),
      observedActiveSidebarIDs: inProgressIDs,
      terminalWorkerConversationIDs: terminalMatches,
      configuredCapacity: 5,
      now: 100,
      cooldownUntil: 0,
      cooldownObservedRunning: nil
    )
    XCTAssertEqual(gate.externalRunning, 1)
    XCTAssertEqual(gate.effectiveRunning, 2)
    XCTAssertTrue(gate.allowed)

    // When only orange-flagged terminated sessions exist, external_running is strictly 0.
    let onlyOrangeRows = Set(
      [
        ("c-err-1", "“中断任务1”，需要注意"),
        ("c-err-2", "Stalled Task 2, Needs attention"),
        ("c-err-3", "“中断任务3”，需要注意！"),
      ]
      .filter { SidebarQueue.isInProgress($0.1) }
      .map(\.0)
    )
    let orangeOnlyGate = evaluateConcurrencyGate(
      managedRunningCount: 0,
      managedConversationIDs: [],
      observedActiveSidebarIDs: onlyOrangeRows,
      terminalWorkerConversationIDs: [],
      configuredCapacity: 5,
      now: 100,
      cooldownUntil: 0,
      cooldownObservedRunning: nil
    )
    XCTAssertEqual(orangeOnlyGate.externalRunning, 0)
    XCTAssertEqual(orangeOnlyGate.effectiveRunning, 0)
    XCTAssertTrue(orangeOnlyGate.allowed)

    // (c) Managed running job with "Needs attention" still preempts normal polling immediately.
    let managedCandidates = [
      ActivePollCandidate(
        jobID: "job-other", conversationID: "conv-other", nextPollAt: 90, lastPolledAt: 80,
        attentionCooldownUntil: 0, awaitingQuestion: false),
      ActivePollCandidate(
        jobID: "job-managed-attn", conversationID: "conv-managed-attention", nextPollAt: 120,
        lastPolledAt: 99, attentionCooldownUntil: 0, awaitingQuestion: false),
    ]
    let preemptPick = try XCTUnwrap(
      selectNextPollJob(
        candidates: managedCandidates,
        now: 100,
        sidebarOrder: sidebarRows.map(\.id),
        attentionConversations: attentionIDs,
        lastCursorIndex: -1
      ))
    XCTAssertEqual(preemptPick.jobID, "job-managed-attn")
    XCTAssertTrue(preemptPick.isAttentionPreemption)
  }

  func testP2TaskDefaultTimeoutWorkspaceLivenessAndL2StallThrottle() throws {
    // 1. Default timeout policy: mode=task -> 900s, mode=chat -> 600s, explicit overrides respected.
    XCTAssertEqual(JobTimeoutPolicy.defaultSeconds(forMode: "task"), 900)
    XCTAssertEqual(JobTimeoutPolicy.defaultSeconds(forMode: "chat"), 600)
    XCTAssertEqual(JobTimeoutPolicy.defaultSeconds(forMode: nil), 600)

    let dir = try makeTempDir("p2-timeout-and-liveness")
    defer { try? FileManager.default.removeItem(at: dir) }
    let projDir = dir.appendingPathComponent("sample-repo")
    try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
    let cfg = dir.appendingPathComponent("settings.json")
    try Data(
      #"{"chat":{"model":"carbon","thinking":"high"},"task":{"model":"carbon","fixed_home":false},"max_running":5,"folders":{}}"#
        .utf8
    ).write(to: cfg)
    let client = WorkerClient(dataDir: dir, configURL: cfg, allowLaunch: false)
    let db = try QueueStore(inDataDir: dir)

    let taskPlanDefault = try client.plan(
      prompt: "Audit repo", mode: "task", folder: projDir.path, project: projDir.path)
    XCTAssertEqual(taskPlanDefault["timeout"] as? Int, 900)

    let chatPlanDefault = try client.plan(prompt: "Quick question", mode: "chat")
    XCTAssertEqual(chatPlanDefault["timeout"] as? Int, 600)

    let taskPlanExplicit = try client.plan(
      prompt: "Fast task", mode: "task", folder: projDir.path, timeout: 420, project: projDir.path)
    XCTAssertEqual(taskPlanExplicit["timeout"] as? Int, 420)

    let chatPlanExplicit = try client.plan(
      prompt: "Long chat", mode: "chat", timeout: 1200)
    XCTAssertEqual(chatPlanExplicit["timeout"] as? Int, 1200)

    // Followup inherits parent mode default (900 for task, 600 for chat) when timeout is omitted.
    let taskEnq = try client.enqueue(request: taskPlanDefault, requestID: "p2-task-parent")
    let taskID = try XCTUnwrap(taskEnq["job_id"] as? String)
    try db.exec(
      "UPDATE jobs SET state='done', answer='done', conversation='conv-p2-task' WHERE id=?",
      [.text(taskID)])
    let taskFollow = try client.followup(
      jobID: taskID, prompt: "Second step", requestID: "p2-task-follow")
    let taskFollowRow = try db.getJob(try XCTUnwrap(taskFollow["job_id"] as? String))
    let taskFollowReq = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(taskFollowRow.request.utf8)) as? [String: Any])
    XCTAssertEqual(taskFollowReq["timeout"] as? Int, 900)

    let chatEnq = try client.enqueue(request: chatPlanDefault, requestID: "p2-chat-parent")
    let chatID = try XCTUnwrap(chatEnq["job_id"] as? String)
    try db.exec(
      "UPDATE jobs SET state='done', answer='done', conversation='conv-p2-chat' WHERE id=?",
      [.text(chatID)])
    let chatFollow = try client.followup(
      jobID: chatID, prompt: "Follow chat", requestID: "p2-chat-follow")
    let chatFollowRow = try db.getJob(try XCTUnwrap(chatFollow["job_id"] as? String))
    let chatFollowReq = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(chatFollowRow.request.utf8)) as? [String: Any])
    XCTAssertEqual(chatFollowReq["timeout"] as? Int, 600)

    // 2. Bounded workspace mtime scanner ignores .git/node_modules/.build/DerivedData/.venv and enforces bounds.
    let fm = FileManager.default
    let srcDir = projDir.appendingPathComponent("Sources")
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    let srcFile = srcDir.appendingPathComponent("App.swift")
    try Data("let a = 1\n".utf8).write(to: srcFile)
    let baseTime = Date(timeIntervalSince1970: 1_767_100_000)
    try fm.setAttributes([.modificationDate: baseTime], ofItemAtPath: srcDir.path)
    try fm.setAttributes([.modificationDate: baseTime], ofItemAtPath: srcFile.path)

    for ignored in [".git", "node_modules", ".build", "DerivedData", ".venv"] {
      let ignoredDir = projDir.appendingPathComponent(ignored)
      try fm.createDirectory(at: ignoredDir, withIntermediateDirectories: true)
      let f = ignoredDir.appendingPathComponent("noise.tmp")
      try Data("noise".utf8).write(to: f)
      let newerNoise = Date(timeIntervalSince1970: 1_767_105_000)
      try fm.setAttributes([.modificationDate: newerNoise], ofItemAtPath: f.path)
      try fm.setAttributes([.modificationDate: newerNoise], ofItemAtPath: ignoredDir.path)
    }

    let scan1 = WorkspaceMtimeScanner.scanMaxMtime(
      at: projDir.path, nowWallTime: 1_767_110_000)
    XCTAssertNotNil(scan1.maxMtime)
    XCTAssertEqual(scan1.maxMtime ?? 0, 1_767_100_000, accuracy: 1.0)
    XCTAssertFalse(scan1.truncated)

    // Modifying a real source file advances maxMtime.
    let editedTime = Date(timeIntervalSince1970: 1_767_102_500)
    try fm.setAttributes([.modificationDate: editedTime], ofItemAtPath: srcFile.path)
    let scan2 = WorkspaceMtimeScanner.scanMaxMtime(
      at: projDir.path, nowWallTime: 1_767_110_000)
    XCTAssertGreaterThan(scan2.maxMtime ?? 0, scan1.maxMtime ?? 0)
    XCTAssertEqual(scan2.maxMtime ?? 0, 1_767_102_500, accuracy: 1.0)

    // Entry cap truncates cleanly without traversing unboundedly.
    let cappedScan = WorkspaceMtimeScanner.scanMaxMtime(
      at: projDir.path, maxDepth: 4, maxEntries: 1, nowWallTime: 1_767_110_000)
    XCTAssertTrue(cappedScan.truncated)
    XCTAssertLessThanOrEqual(cappedScan.scannedEntries, 1)

    // Never scans filesystem root or home directory.
    XCTAssertFalse(WorkspaceMtimeScanner.isEligibleProjectDirectory("/"))
    XCTAssertFalse(
      WorkspaceMtimeScanner.isEligibleProjectDirectory(
        FileManager.default.homeDirectoryForCurrentUser.path))

    // 3. evaluateTaskStall: workspace liveness extends past 900s, stops if workspace goes idle,
    // and enforces hard cap against infinite temp-file loops.
    let noWsStalled = evaluateTaskStall(
      axIdleSeconds: 900, workspaceActivityUptime: nil, lastAXActivityUptime: 1_000,
      nowUptime: 1_900, timeoutSeconds: 900)
    XCTAssertTrue(noWsStalled.shouldStop)
    XCTAssertFalse(noWsStalled.extendedByWorkspace)

    let wsAlive = evaluateTaskStall(
      axIdleSeconds: 1_100, workspaceActivityUptime: 2_050, lastAXActivityUptime: 1_000,
      nowUptime: 2_100, timeoutSeconds: 900)
    XCTAssertFalse(wsAlive.shouldStop)
    XCTAssertTrue(wsAlive.extendedByWorkspace)
    XCTAssertFalse(wsAlive.hitWorkspaceHardCap)
    XCTAssertEqual(wsAlive.effectiveIdleSeconds, 50, accuracy: 0.01)

    let wsGoneIdle = evaluateTaskStall(
      axIdleSeconds: 1_050, workspaceActivityUptime: 1_100, lastAXActivityUptime: 1_000,
      nowUptime: 2_050, timeoutSeconds: 900)
    XCTAssertTrue(wsGoneIdle.shouldStop)
    XCTAssertFalse(wsGoneIdle.hitWorkspaceHardCap)

    // Runaway temp-file writer at t=2800 (1800s without AX change, hard cap = 900 + 900 = 1800s) MUST stop!
    let wsHardCapHit = evaluateTaskStall(
      axIdleSeconds: 1_800, workspaceActivityUptime: 2_799, lastAXActivityUptime: 1_000,
      nowUptime: 2_800, timeoutSeconds: 900)
    XCTAssertTrue(wsHardCapHit.shouldStop)
    XCTAssertTrue(wsHardCapHit.hitWorkspaceHardCap)

    // 4. L2 reconcileStarvedRunningJobs single-tick stall-stop throttling:
    // Scenario A: 3 overdue candidates -> all 3 inspected, ONLY 1st stops, 2nd & 3rd deferred.
    var seenAllowFlagsA: [(String, Bool)] = []
    let sumA = runBoundedL2Reconcile(
      candidates: ["job-1", "job-2", "job-3"],
      maxCandidates: 3,
      maxStallStopsPerTick: 1
    ) { job, allowStop in
      seenAllowFlagsA.append((job, allowStop))
      return L2ReconcilePollOutcome(
        inspected: true,
        triggeredStallStop: allowStop,
        wasStallEligible: true
      )
    }
    XCTAssertEqual(sumA.inspectedCount, 3)
    XCTAssertEqual(sumA.stallStopsTriggered, 1)
    XCTAssertEqual(sumA.deferredStallCandidates, 2)
    XCTAssertEqual(seenAllowFlagsA.map(\.0), ["job-1", "job-2", "job-3"])
    XCTAssertEqual(seenAllowFlagsA.map(\.1), [true, false, false])

    // Scenario B: 1st completes normally (no stop), 2nd triggers stall stop, 3rd deferred with allowStop=false.
    var seenAllowFlagsB: [(String, Bool)] = []
    let sumB = runBoundedL2Reconcile(
      candidates: ["done-1", "stalled-2", "stalled-3"],
      maxCandidates: 3,
      maxStallStopsPerTick: 1
    ) { job, allowStop in
      seenAllowFlagsB.append((job, allowStop))
      if job == "done-1" {
        return L2ReconcilePollOutcome(inspected: true, triggeredStallStop: false, wasStallEligible: false)
      }
      return L2ReconcilePollOutcome(
        inspected: true,
        triggeredStallStop: allowStop,
        wasStallEligible: true
      )
    }
    XCTAssertEqual(sumB.inspectedCount, 3)
    XCTAssertEqual(sumB.stallStopsTriggered, 1)
    XCTAssertEqual(sumB.deferredStallCandidates, 1)
    XCTAssertEqual(seenAllowFlagsB.map(\.1), [true, true, false])

    // Scenario C: 1st triggers stall stop, 2nd finishes cleanly during non-stop inspection, 3rd progresses.
    let sumC = runBoundedL2Reconcile(
      candidates: ["stalled-1", "completed-2", "progressed-3"],
      maxCandidates: 3,
      maxStallStopsPerTick: 1
    ) { job, allowStop in
      if job == "stalled-1" {
        return L2ReconcilePollOutcome(inspected: true, triggeredStallStop: allowStop, wasStallEligible: true)
      }
      return L2ReconcilePollOutcome(inspected: true, triggeredStallStop: false, wasStallEligible: false)
    }
    XCTAssertEqual(sumC.inspectedCount, 3)
    XCTAssertEqual(sumC.stallStopsTriggered, 1)
    XCTAssertEqual(sumC.deferredStallCandidates, 0)
  }
}
