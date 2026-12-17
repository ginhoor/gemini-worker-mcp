import CryptoKit
import Foundation

enum ImageMode: String, CaseIterable {
  case file, preview, inline, none
}

// Only metadata goes into SQLite. Cache filenames are derived locally, never from model output.
struct ImageManifest: Codable {
  struct Entry: Codable {
    let digest: String
    let width: Int
    let height: Int
    let size: Int
    var exportPath: String?
  }

  var entries: [Entry] = []
  var error: String?

  static func decode(_ json: String?) throws -> Self {
    guard let json else { return Self() }
    return try JSONDecoder().decode(Self.self, from: Data(json.utf8))
  }

  func addMetadata(to result: inout [String: Any], store: ReplyImageStore) {
    var images: [[String: Any]] = []
    if let error { result["image_error"] = error }
    for (index, entry) in entries.prefix(ReplyImage.maxCount).enumerated() {
      guard let url = try? store.file(entry.digest),
        store.isRegularFile(url, size: entry.size)
      else {
        result["image_error"] = "image_file_unavailable"
        continue
      }
      var info: [String: Any] = [
        "id": "img_\(index + 1)", "path": url.path, "mime_type": "image/png",
        "width": entry.width, "height": entry.height, "size_bytes": entry.size,
        "sha256": entry.digest,
      ]
      if let exported = entry.exportPath { info["export_path"] = exported }
      images.append(info)
    }
    result["images"] = images
  }
}

struct ReplyImageStore {
  let dataDir: URL
  let jobID: String

  private static func hex(_ s: String, length: Int) -> Bool {
    s.utf8.count == length
      && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func hash(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

  private func directory(create: Bool = false) throws -> URL {
    try require(Self.hex(jobID, length: 32), "invalid_image_job")
    var dir = dataDir
    let fm = FileManager.default
    for name in ["images", jobID] {
      dir.appendPathComponent(name, isDirectory: true)
      if create && !fm.fileExists(atPath: dir.path) {
        try fm.createDirectory(
          at: dir, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
      }
      let attrs = try fm.attributesOfItem(atPath: dir.path)
      try require(attrs[.type] as? FileAttributeType == .typeDirectory, "unsafe_image_directory")
    }
    return dir
  }

  func file(_ digest: String) throws -> URL {
    try require(Self.hex(digest, length: 64), "invalid_image_digest")
    return try directory().appendingPathComponent(digest + ".png")
  }

  func isRegularFile(_ url: URL, size: Int) -> Bool {
    guard size > 0, size <= ReplyImage.maxBytes,
      let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    else { return false }
    return attrs[.type] as? FileAttributeType == .typeRegular && attrs[.size] as? Int == size
  }

  private func export(_ data: Data, to directory: String, number: Int) throws -> String {
    let dir = URL(fileURLWithPath: directory, isDirectory: true)
    try require(dir.resolvingSymlinksInPath().path == directory, "image_export_failed")
    let url = dir.appendingPathComponent("gemini-\(jobID)-\(number).png")
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Problem("image_export_failed") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      try handle.write(contentsOf: data)
      try handle.close()
    } catch {
      try? FileManager.default.removeItem(at: url)
      throw error
    }
    return url.path
  }

  func save(_ reply: CollectedReply, previous: ImageManifest, exportTo: String?) -> ImageManifest {
    var manifest = ImageManifest(error: reply.imageError)
    for (index, image) in reply.images.enumerated() {
      let digest = Self.hash(image.png)
      do {
        let url = try directory(create: true).appendingPathComponent(digest + ".png")
        try image.png.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
      } catch {
        manifest.error = "image_save_failed"
        break
      }
      var entry = ImageManifest.Entry(
        digest: digest, width: image.width, height: image.height,
        size: image.png.count)
      if let exportTo {
        do { entry.exportPath = try export(image.png, to: exportTo, number: index + 1) } catch {
          manifest.error = "image_export_failed"
        }
      } else if previous.entries.indices.contains(index), previous.entries[index].digest == digest {
        entry.exportPath = previous.entries[index].exportPath
      }
      manifest.entries.append(entry)
    }
    // A failed or partial recovery must not discard an earlier complete capture.
    if manifest.entries.count < previous.entries.count {
      manifest.entries = previous.entries
      manifest.error = manifest.error ?? "image_recovery_incomplete"
    }
    return manifest
  }

  func removeCache() {
    guard let dir = try? directory() else { return }
    // Only prune content-addressed PNGs. Leave any unrelated files or exports intact.
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    for name in names where name.hasSuffix(".png") && Self.hex(String(name.dropLast(4)), length: 64)
    {
      _ = unlink(dir.appendingPathComponent(name).path)
    }
    _ = rmdir(dir.path)
  }

  // HTTP and stdio share this code. Never open a caller-supplied path, including export_path.
  func content(_ images: [[String: Any]], mode: ImageMode) throws -> [[String: String]] {
    guard mode == .inline || mode == .preview else { return [] }
    try require(images.count <= ReplyImage.maxCount, "image_count_limit")
    var remaining = 24 * 1024 * 1024
    return try images.map { info in
      try autoreleasepool {
        guard let digest = info["sha256"] as? String, let size = info["size_bytes"] as? Int,
          let url = try? file(digest), isRegularFile(url, size: size),
          let data = try? Data(contentsOf: url), Self.hash(data) == digest
        else { throw Problem("image_file_unavailable") }
        let bytes = mode == .preview ? try ReplyImage.encode(data, preview: true).png : data
        remaining -= bytes.count
        try require(remaining >= 0, "image_payload_too_large_use_preview_or_file")
        return ["type": "image", "mimeType": "image/png", "data": bytes.base64EncodedString()]
      }
    }
  }
}
