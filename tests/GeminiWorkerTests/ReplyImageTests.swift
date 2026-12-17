import AppKit
import XCTest

@testable import GeminiWorkerCore

final class ReplyImageTests: XCTestCase {
  private let id = String(repeating: "a", count: 32)

  private func setupClient() throws -> (WorkerClient, QueueStore) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let db = try QueueStore(inDataDir: dir)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    let settings = dir.appendingPathComponent("settings.json")
    WorkerPaths.ensureDefaultSettingsIfNeeded(at: settings)
    let client = WorkerClient(dataDir: dir, configURL: settings, allowLaunch: false)
    try db.exec(
      "INSERT INTO jobs(id,created,changed,state,request) VALUES(?,1,1,'running','{}')",
      [.text(id)])
    return (client, db)
  }

  private func sample(_ w: Int) throws -> ReplyImage {
    let rep = try XCTUnwrap(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: 10,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let bytes = try XCTUnwrap(rep.tiffRepresentation)
    let image = try ReplyImage.encode(bytes)
    XCTAssertEqual(image.width, w)
    XCTAssertEqual(image.height, 10)
    XCTAssertTrue(image.png.starts(with: [0x89, 0x50, 0x4e, 0x47]))
    return image
  }

  func testCardsAndImageDecoding() throws {
    XCTAssertTrue(GeminiImageCapture.isCard(role: "AXButton", id: "", label: "生成的图片"))
    XCTAssertTrue(
      GeminiImageCapture.isCard(role: "AXButton", id: "tab_stop_rich_image_card_1", label: ""))
    XCTAssertFalse(
      GeminiImageCapture.isCard(role: "AXStaticText", id: "", label: "Generated image"))
    XCTAssertFalse(
      GeminiImageCapture.isCard(role: "AXButton", id: "copy-button", label: "Copy image"))
    XCTAssertThrowsError(try ReplyImage.encode(Data("text".utf8)))
    let image = try sample(1536)
    let preview = try ReplyImage.encode(image.png, preview: true)
    XCTAssertEqual(preview.width, 768)
    XCTAssertEqual(preview.height, 5)
  }

  func testImageOnlyReplyAndDeliveryModes() throws {
    let (client, db) = try setupClient()
    let a = try sample(1000)
    let b = try sample(32)
    try db.finishReply(id, CollectedReply(text: "", images: [a, b]), from: ["running"])
    let server = MCPServer(client: client)
    func call(_ mode: String?) throws -> [[String: String]] {
      var args: [String: Any] = ["job_id": id]
      if let mode { args["image_mode"] = mode }
      let response = server.handleRequest(
        id: 1, method: "tools/call",
        params: ["name": "result_by_id", "arguments": args])
      let result = try XCTUnwrap(response["result"] as? [String: Any])
      XCTAssertEqual(result["isError"] as? Bool, false)
      return try XCTUnwrap(result["content"] as? [[String: String]])
    }
    let file = try call(nil)
    XCTAssertEqual(file.count, 1)
    let text = try XCTUnwrap(file.first?["text"])
    let result = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    XCTAssertEqual(result["answer"] as? String, "")
    let entries = try XCTUnwrap(result["images"] as? [[String: Any]])
    XCTAssertEqual(entries.count, 2)
    let path = try XCTUnwrap(entries.first?["path"] as? String)
    let url = URL(fileURLWithPath: path)
    XCTAssertEqual(try Data(contentsOf: url), a.png)
    XCTAssertFalse(text.contains(a.png.base64EncodedString()))
    let inline = try call("inline")
    XCTAssertEqual(inline.count, 3)
    XCTAssertEqual(inline[1]["type"], "image")
    XCTAssertEqual(inline[1]["mimeType"], "image/png")
    XCTAssertEqual(inline[1]["data"], a.png.base64EncodedString())
    XCTAssertEqual(inline[2]["data"], b.png.base64EncodedString())
    let preview = try call("preview")
    XCTAssertEqual(preview.count, 3)
    XCTAssertNotEqual(preview[1]["data"], inline[1]["data"])
    XCTAssertFalse(try XCTUnwrap(call("none")[0]["text"]).contains("\"images\""))
    XCTAssertNil(try client.result(jobID: id, includeAnswer: false)["images"])

    // Successful cached images survive a failed retry, and a damaged PNG is never inlined.
    try db.finishReply(
      id, CollectedReply(text: "caption", imageError: "image_clipboard_busy"),
      from: ["done"])
    let retry = try client.result(jobID: id)
    XCTAssertEqual((retry["images"] as? [[String: Any]])?.count, 2)
    XCTAssertEqual(retry["image_error"] as? String, "image_clipboard_busy")
    try Data(repeating: 0, count: a.png.count).write(to: url)
    let damaged = try call("inline")
    XCTAssertEqual(damaged.count, 1)
    XCTAssertTrue(try XCTUnwrap(damaged[0]["text"]).contains("image_file_unavailable"))
    try FileManager.default.removeItem(at: url)
    XCTAssertEqual(try client.result(jobID: id)["image_error"] as? String, "image_file_unavailable")
  }

  func testRetentionCancellationAndExport() throws {
    let (client, db) = try setupClient()
    let image = try sample(16)
    let reply = CollectedReply(text: "caption", images: [image])
    let export = client.dataDir.resolvingSymlinksInPath()
    let exported = export.appendingPathComponent("gemini-\(id)-1.png")
    try db.finishReply(id, reply, exportTo: export.path, from: ["done"])
    XCTAssertNil(try db.getJob(id).imageManifest)
    XCTAssertFalse(FileManager.default.fileExists(atPath: exported.path))
    try db.finishReply(id, reply, exportTo: export.path, from: ["running"])
    XCTAssertEqual(try Data(contentsOf: exported), image.png)
    try db.finishReply(
      id, CollectedReply(text: "caption", images: [try sample(18)]),
      exportTo: export.path, from: ["done"])
    XCTAssertEqual(try client.result(jobID: id)["image_error"] as? String, "image_export_failed")
    XCTAssertEqual(try Data(contentsOf: exported), image.png)
    let dir = client.dataDir.appendingPathComponent("images/\(id)")
    let later = Date().timeIntervalSince1970 + 3 * 86400
    _ = try db.prune(maxAgeDays: 1, dryRun: true, nowTS: later)
    XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
    _ = try db.prune(maxAgeDays: 1, nowTS: later)
    XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    XCTAssertEqual(try Data(contentsOf: exported), image.png)
  }

  func testImagePlanningAndIsolation() throws {
    let (client, db) = try setupClient()
    let dir = client.dataDir.path
    let args = ["prompt": "a blue bowl", "aspect_ratio": "3:2", "output_dir": dir]
    let plan = try client.planImage(
      prompt: "a blue bowl", model: nil, aspectRatio: "3:2",
      outputDir: dir, timeout: 600)
    let prompt = try XCTUnwrap(plan["prompt"] as? String)
    XCTAssertFalse(prompt.contains(dir))
    XCTAssertTrue(prompt.contains("3:2"))
    XCTAssertEqual(plan["mode"] as? String, "chat")
    XCTAssertThrowsError(
      try client.planImage(
        prompt: "sample", model: nil,
        aspectRatio: "3:0", outputDir: nil, timeout: 600))
    let remote = MCPServer(client: client, allowLocalExport: false)
    let denied = remote.handleRequest(
      id: 1, method: "tools/call",
      params: ["name": "generate_image", "arguments": args])
    XCTAssertEqual((denied["result"] as? [String: Any])?["isError"] as? Bool, true)
    XCTAssertFalse(MCPServer.readOnlyToolNames.contains("generate_image"))
    let parent = try XCTUnwrap(client.enqueue(request: plan)["job_id"] as? String)
    try db.exec("UPDATE jobs SET state='done',conversation='c' WHERE id=?", [.text(parent)])
    let child = try XCTUnwrap(
      client.followup(jobID: parent, prompt: "describe")["job_id"] as? String)
    let follow = try db.getJob(child).request
    XCTAssertFalse(follow.contains("imageOutputDirectory"))
    XCTAssertFalse(follow.contains("expectImage"))
    let store = ReplyImageStore(dataDir: client.dataDir, jobID: id)
    XCTAssertThrowsError(try store.file("../other"))
    try FileManager.default.createSymbolicLink(
      at: client.dataDir.appendingPathComponent("images"),
      withDestinationURL: FileManager.default.temporaryDirectory)
    let failed = store.save(
      CollectedReply(text: "", images: [try sample(25)]),
      previous: ImageManifest(), exportTo: nil)
    XCTAssertEqual(failed.error, "image_save_failed")
  }
}
