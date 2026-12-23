import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ReplyVideo {
  let data: Data
  let fileExtension: String
  let mimeType: String
  let width: Int
  let height: Int
  let durationSeconds: Double
  let fps: Double
  let hasAudio: Bool
  let previewPNG: Data?

  static let maxCount = 4
  static let maxBytes = 256 * 1024 * 1024
  static let maxPreviewBytes = 4 * 1024 * 1024

  /// Validate generated video/GIF bytes strictly by magic bytes.
  static func validateMediaBytes(_ bytes: Data) -> (ext: String, mime: String)? {
    if bytes.count >= 12 {
      let box = String(decoding: bytes.subdata(in: 4..<8), as: UTF8.self)
      if box == "ftyp" {
        return ("mp4", "video/mp4")
      }
    }
    if bytes.count >= 6 {
      let header = String(decoding: bytes.prefix(6), as: UTF8.self)
      if header == "GIF87a" || header == "GIF89a" {
        return ("gif", "image/gif")
      }
    }
    return nil
  }

  /// Build a 2x2 keyframe contact sheet (PNG, max 768px long edge) from 1-4 CGImages.
  static func makeContactSheetPNG(frames: [CGImage], maxLongEdge: Int = 768) -> Data? {
    let valid = frames.filter { $0.width > 0 && $0.height > 0 }
    guard let first = valid.first else { return nil }
    let cols = valid.count == 1 ? 1 : 2
    let rows = valid.count <= 2 ? 1 : 2
    let gutter = valid.count == 1 ? 0 : 4
    let rawW = first.width * cols + gutter * (cols - 1)
    let rawH = first.height * rows + gutter * (rows - 1)
    let scale = min(1.0, Double(maxLongEdge) / Double(max(rawW, rawH)))
    let cellW = max(1, Int((Double(first.width) * scale).rounded()))
    let cellH = max(1, Int((Double(first.height) * scale).rounded()))
    let canvasW = cellW * cols + gutter * (cols - 1)
    let canvasH = cellH * rows + gutter * (rows - 1)

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard
      let ctx = CGContext(
        data: nil,
        width: canvasW,
        height: canvasH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
    else { return nil }

    ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))
    ctx.interpolationQuality = .high

    for (idx, frame) in valid.prefix(4).enumerated() {
      let col = idx % cols
      let rowFromTop = idx / cols
      let x = col * (cellW + gutter)
      let y = (rows - 1 - rowFromTop) * (cellH + gutter)
      ctx.draw(frame, in: CGRect(x: x, y: y, width: cellW, height: cellH))
    }

    guard let sheet = ctx.makeImage() else { return nil }
    let out = NSMutableData()
    guard
      let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(dest, sheet, nil)
    guard CGImageDestinationFinalize(dest), out.length <= maxPreviewBytes else { return nil }
    return out as Data
  }

  /// Inspect a downloaded MP4 or GIF on disk via native AVFoundation / ImageIO (zero ffmpeg).
  static func inspectAndBuild(fileURL: URL) throws -> ReplyVideo {
    let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    try require(size > 0 && size <= Int64(maxBytes), "video_too_large")
    let data = try Data(contentsOf: fileURL)
    guard let validated = validateMediaBytes(data) else {
      throw Problem("invalid_video")
    }

    if validated.ext == "gif" {
      guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
        throw Problem("invalid_video")
      }
      let frameCount = CGImageSourceGetCount(src)
      try require(frameCount >= 1, "invalid_video")
      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
      let width = props?[kCGImagePropertyPixelWidth as String] as? Int ?? 0
      let height = props?[kCGImagePropertyPixelHeight as String] as? Int ?? 0
      var totalDuration = 0.0
      for i in 0..<frameCount {
        let fp = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [String: Any]
        let gifDict = fp?[kCGImagePropertyGIFDictionary as String] as? [String: Any]
        let delay =
          (gifDict?[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double)
          ?? (gifDict?[kCGImagePropertyGIFDelayTime as String] as? Double)
          ?? 0.1
        totalDuration += max(0.02, delay)
      }
      let sampleIndices: [Int] =
        frameCount == 1
        ? [0]
        : [
          0,
          min(frameCount - 1, frameCount / 3),
          min(frameCount - 1, (frameCount * 2) / 3),
          frameCount - 1,
        ]
      var uniqueIndices: [Int] = []
      for i in sampleIndices where !uniqueIndices.contains(i) { uniqueIndices.append(i) }
      let frames = uniqueIndices.compactMap { CGImageSourceCreateImageAtIndex(src, $0, nil) }
      let preview = makeContactSheetPNG(frames: frames)
      let fps = totalDuration > 0 ? Double(frameCount) / totalDuration : 0
      return ReplyVideo(
        data: data,
        fileExtension: "gif",
        mimeType: "image/gif",
        width: width,
        height: height,
        durationSeconds: (totalDuration * 1000).rounded() / 1000,
        fps: (fps * 100).rounded() / 100,
        hasAudio: false,
        previewPNG: preview
      )
    }

    // Native AVFoundation inspection & 2x2 keyframe contact sheet for MP4.
    let asset = AVURLAsset(url: fileURL)
    let sem = DispatchSemaphore(value: 0)
    var inspectedWidth = 0
    var inspectedHeight = 0
    var inspectedDuration = 0.0
    var inspectedFPS = 0.0
    var inspectedHasAudio = false
    var frames: [CGImage] = []
    var loadFailed = false

    Task.detached {
      defer { sem.signal() }
      do {
        let durationCM = try await asset.load(.duration)
        let durSec = CMTimeGetSeconds(durationCM)
        if durSec.isFinite && durSec > 0 {
          inspectedDuration = durSec
        }
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let vTrack = videoTracks.first else {
          loadFailed = true
          return
        }
        let natural = try await vTrack.load(.naturalSize)
        let transform = try await vTrack.load(.preferredTransform)
        let transformed = natural.applying(transform)
        inspectedWidth = Int(abs(transformed.width).rounded())
        inspectedHeight = Int(abs(transformed.height).rounded())
        let nomFPS = try await vTrack.load(.nominalFrameRate)
        if nomFPS.isFinite && nomFPS > 0 {
          inspectedFPS = Double(nomFPS)
        }
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        inspectedHasAudio = !audioTracks.isEmpty

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.35, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.35, preferredTimescale: 600)
        let fractions: [Double] = inspectedDuration > 0.5 ? [0.05, 0.35, 0.65, 0.94] : [0.0]
        for frac in fractions {
          let t = CMTime(seconds: max(0, inspectedDuration * frac), preferredTimescale: 600)
          if let (cg, _) = try? await generator.image(at: t) {
            frames.append(cg)
          }
        }
      } catch {
        loadFailed = true
      }
    }

    let waited = sem.wait(timeout: .now() + 20)
    try require(waited == .success && !loadFailed && inspectedWidth > 0 && inspectedHeight > 0, "invalid_video")
    let preview = makeContactSheetPNG(frames: frames)
    return ReplyVideo(
      data: data,
      fileExtension: "mp4",
      mimeType: "video/mp4",
      width: inspectedWidth,
      height: inspectedHeight,
      durationSeconds: (inspectedDuration * 1000).rounded() / 1000,
      fps: (inspectedFPS * 100).rounded() / 100,
      hasAudio: inspectedHasAudio,
      previewPNG: preview
    )
  }
}

// Only metadata goes into SQLite. Cache filenames are derived locally, never from model output.
struct VideoManifest: Codable {
  struct Entry: Codable {
    let digest: String
    let fileExtension: String
    let mimeType: String
    let width: Int
    let height: Int
    let durationSeconds: Double
    let fps: Double
    let hasAudio: Bool
    let size: Int
    var previewDigest: String?
    var exportPath: String?
  }

  var entries: [Entry] = []
  var error: String?

  static func decode(_ json: String?) throws -> Self {
    guard let json else { return Self() }
    return try JSONDecoder().decode(Self.self, from: Data(json.utf8))
  }

  func addMetadata(to result: inout [String: Any], store: ReplyVideoStore) {
    var videos: [[String: Any]] = []
    if let error { result["video_error"] = error }
    for (index, entry) in entries.prefix(ReplyVideo.maxCount).enumerated() {
      guard let url = try? store.file(entry.digest, ext: entry.fileExtension),
        store.isRegularFile(url, size: entry.size)
      else {
        result["video_error"] = "video_file_unavailable"
        continue
      }
      var info: [String: Any] = [
        "id": "vid_\(index + 1)",
        "path": url.path,
        "mime_type": entry.mimeType,
        "width": entry.width,
        "height": entry.height,
        "duration_s": entry.durationSeconds,
        "fps": entry.fps,
        "has_audio": entry.hasAudio,
        "size_bytes": entry.size,
        "sha256": entry.digest,
      ]
      if let previewDigest = entry.previewDigest,
        let previewURL = try? store.previewFile(previewDigest),
        FileManager.default.fileExists(atPath: previewURL.path)
      {
        info["preview_path"] = previewURL.path
        info["preview_sha256"] = previewDigest
      }
      if let exported = entry.exportPath { info["export_path"] = exported }
      videos.append(info)
    }
    result["videos"] = videos
  }
}

struct ReplyVideoStore {
  let dataDir: URL
  let jobID: String

  private static func hex(_ s: String, length: Int) -> Bool {
    s.utf8.count == length
      && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func hash(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

  private static func validExt(_ ext: String) -> Bool {
    ext == "mp4" || ext == "gif"
  }

  private func directory(create: Bool = false) throws -> URL {
    try require(Self.hex(jobID, length: 32), "invalid_video_job")
    var dir = dataDir
    let fm = FileManager.default
    for name in ["videos", jobID] {
      dir.appendPathComponent(name, isDirectory: true)
      if create && !fm.fileExists(atPath: dir.path) {
        try fm.createDirectory(
          at: dir, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
      }
      let attrs = try fm.attributesOfItem(atPath: dir.path)
      try require(attrs[.type] as? FileAttributeType == .typeDirectory, "unsafe_video_directory")
    }
    return dir
  }

  func file(_ digest: String, ext: String) throws -> URL {
    try require(Self.hex(digest, length: 64) && Self.validExt(ext), "invalid_video_digest")
    return try directory().appendingPathComponent("\(digest).\(ext)")
  }

  func previewFile(_ digest: String) throws -> URL {
    try require(Self.hex(digest, length: 64), "invalid_video_preview_digest")
    return try directory().appendingPathComponent("\(digest).preview.png")
  }

  func isRegularFile(_ url: URL, size: Int) -> Bool {
    guard size > 0, size <= ReplyVideo.maxBytes,
      let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    else { return false }
    return attrs[.type] as? FileAttributeType == .typeRegular && attrs[.size] as? Int == size
  }

  private func export(_ data: Data, ext: String, to directory: String, number: Int) throws -> String {
    try require(Self.validExt(ext), "video_export_failed")
    let dir = URL(fileURLWithPath: directory, isDirectory: true)
    try require(dir.resolvingSymlinksInPath().path == directory, "video_export_failed")
    let url = dir.appendingPathComponent("gemini-\(jobID)-\(number).\(ext)")
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Problem("video_export_failed") }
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

  func save(_ reply: CollectedReply, previous: VideoManifest, exportTo: String?) -> VideoManifest {
    var manifest = VideoManifest(error: reply.videoError)
    for (index, video) in reply.videos.enumerated() {
      let digest = Self.hash(video.data)
      do {
        let dir = try directory(create: true)
        let url = dir.appendingPathComponent("\(digest).\(video.fileExtension)")
        try video.data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
      } catch {
        manifest.error = "video_save_failed"
        break
      }
      var previewDigest: String?
      if let previewData = video.previewPNG {
        let pDigest = Self.hash(previewData)
        if let dir = try? directory(create: true) {
          let pURL = dir.appendingPathComponent("\(pDigest).preview.png")
          if (try? previewData.write(to: pURL, options: .atomic)) != nil {
            try? FileManager.default.setAttributes(
              [.posixPermissions: 0o600], ofItemAtPath: pURL.path)
            previewDigest = pDigest
          }
        }
      }
      var entry = VideoManifest.Entry(
        digest: digest,
        fileExtension: video.fileExtension,
        mimeType: video.mimeType,
        width: video.width,
        height: video.height,
        durationSeconds: video.durationSeconds,
        fps: video.fps,
        hasAudio: video.hasAudio,
        size: video.data.count,
        previewDigest: previewDigest
      )
      if let exportTo {
        do {
          entry.exportPath = try export(
            video.data, ext: video.fileExtension, to: exportTo, number: index + 1)
        } catch {
          manifest.error = "video_export_failed"
        }
      } else if previous.entries.indices.contains(index), previous.entries[index].digest == digest {
        entry.exportPath = previous.entries[index].exportPath
      }
      manifest.entries.append(entry)
    }
    if manifest.entries.count < previous.entries.count {
      manifest.entries = previous.entries
      manifest.error = manifest.error ?? "video_recovery_incomplete"
    }
    return manifest
  }

  func removeCache() {
    guard let dir = try? directory() else { return }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    for name in names {
      let validMedia =
        (name.hasSuffix(".mp4") && Self.hex(String(name.dropLast(4)), length: 64))
        || (name.hasSuffix(".gif") && Self.hex(String(name.dropLast(4)), length: 64))
        || (name.hasSuffix(".preview.png") && Self.hex(String(name.dropLast(12)), length: 64))
      if validMedia {
        _ = unlink(dir.appendingPathComponent(name).path)
      }
    }
    _ = rmdir(dir.path)
  }

  /// Return 2x2 keyframe preview PNG blocks when caller asks for `image_mode: "preview"`.
  /// Raw MP4 bytes are never inlined into MCP JSON responses.
  func previewContent(_ videos: [[String: Any]], mode: ImageMode) throws -> [[String: String]] {
    guard mode == .preview else { return [] }
    try require(videos.count <= ReplyVideo.maxCount, "video_count_limit")
    var out: [[String: String]] = []
    for info in videos {
      guard let pDigest = info["preview_sha256"] as? String,
        let pURL = try? previewFile(pDigest),
        let data = try? Data(contentsOf: pURL),
        data.count <= ReplyVideo.maxPreviewBytes,
        Self.hash(data) == pDigest
      else { continue }
      out.append(["type": "image", "mimeType": "image/png", "data": data.base64EncodedString()])
    }
    return out
  }
}
