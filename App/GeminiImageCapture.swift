import AppKit
import ApplicationServices
import ImageIO
import UniformTypeIdentifiers

struct CollectedReply {
  var text: String
  var images: [ReplyImage] = []
  var imageError: String?
  var videos: [ReplyVideo] = []
  var videoError: String?
  var actualModel: String? = nil
}

struct ReplyImage {
  let png: Data
  let width: Int
  let height: Int

  static let maxCount = 8
  static let maxBytes = 64 * 1024 * 1024

  // Decode just one still image. Check dimensions before allocating a full raster.
  static func encode(_ bytes: Data, preview: Bool = false) throws -> ReplyImage {
    try require(bytes.count <= maxBytes, "image_too_large")
    guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
      let type = CGImageSourceGetType(source) as String?,
      [UTType.png, .jpeg, .tiff, .webP].contains(where: { $0.identifier == type }),
      CGImageSourceGetCount(source) == 1,
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
      let w = props[kCGImagePropertyPixelWidth as String] as? Int,
      let h = props[kCGImagePropertyPixelHeight as String] as? Int, w > 0, h > 0
    else { throw Problem("invalid_image") }
    try require(w <= 8192 && h <= 8192 && w * h <= 24_000_000, "image_too_large")
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: preview ? min(768, max(w, h)) : max(w, h),
    ]
    let data = NSMutableData()
    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    else { throw Problem("image_encoding_failed") }
    CGImageDestinationAddImage(dest, cg, nil)
    guard CGImageDestinationFinalize(dest) else { throw Problem("image_encoding_failed") }
    try require(data.length <= maxBytes, "image_too_large")
    return ReplyImage(png: data as Data, width: cg.width, height: cg.height)
  }
}

// Called serially on DesktopQueue.shared, only inside a verified, completed answer row.
enum GeminiImageCapture {
  static func isCard(role: String, id: String, label: String) -> Bool {
    guard role == "AXButton" else { return false }
    return id.hasPrefix("tab_stop_rich_image_card_")
      || ["生成的图片", "生成的圖片", "Generated image", "Generated Image"].contains(label)
  }

  static func cards(in row: [AX]) -> [AX] {
    row.filter { node in
      node.role == "AXButton" && isCard(role: "AXButton", id: node.id, label: node.label)
    }
  }

  static func collect(
    _ cards: [AX], root: AX, into reply: inout CollectedReply,
    stillCurrent: () -> Bool
  ) {
    var size = 0
    for card in cards.prefix(ReplyImage.maxCount) {
      do {
        let image = try autoreleasepool {
          try ReplyImage.encode(copyData(card: card, root: root, stillCurrent: stillCurrent))
        }
        size += image.png.count
        try require(size <= ReplyImage.maxBytes, "image_too_large")
        reply.images.append(image)
      } catch {
        reply.imageError = (error as? Problem)?.message ?? "image_capture_failed"
        return
      }
    }
    if cards.count > ReplyImage.maxCount { reply.imageError = "image_count_limit" }
  }

  private static let copyLabels = ["复制图片", "複製圖片", "拷貝圖片", "Copy image", "Copy Image"]
  private static let types: [NSPasteboard.PasteboardType] = [
    .png, NSPasteboard.PasteboardType(UTType.jpeg.identifier), .tiff,
  ]

  private static func copyData(card: AX, root: AX, stillCurrent: () -> Bool) throws -> Data {
    func menus() -> [AX] { root.walk(18, limit: 8000).filter { $0.role == "AXMenu" } }
    try require(menus().isEmpty && stillCurrent(), "image_context_changed")
    try require(root.walk(18, limit: 8000).contains { CFEqual($0, card) }, "image_context_changed")
    // AXShowMenu may time out even when the menu is open. Inspect this row, never click twice.
    AXUIElementSetMessagingTimeout(card, 0.6)
    _ = AXUIElementPerformAction(card, kAXShowMenuAction as CFString)
    let menu: AX = try until(2, "image_menu_unavailable") {
      let candidates = menus()
      return candidates.count == 1 ? candidates.first : nil
    }
    defer {
      if menu.role == "AXMenu" && stillCurrent() {
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
      }
    }
    let matches = menu.children.filter {
      $0.role == "AXMenuItem" && copyLabels.contains($0.label)
    }
    try require(matches.count == 1 && stillCurrent(), "image_copy_unavailable")
    let snapshot: PasteboardSnapshot? = onMain {
      let pb = NSPasteboard.general
      let start = pb.changeCount
      let old = PasteboardSnapshot.capture(pb)
      guard start == old.changeCount, start == pb.changeCount,
        (pb.pasteboardItems ?? []).map({ $0.types.count }) == old.items.map({ $0.count })
      else { return nil }
      return old
    }
    let old = try need(snapshot, "image_clipboard_busy")
    try require(stillCurrent(), "image_context_changed")
    try require(
      onMain { NSPasteboard.general.changeCount } == old.changeCount, "image_clipboard_busy")
    let started = now
    matches[0].press()
    var observed: Int?
    while now - started < 10 {
      nap(0.08)
      let sample: (Int, Data?) = onMain {
        let pb = NSPasteboard.general
        let count = pb.changeCount
        guard count != old.changeCount, let items = pb.pasteboardItems, items.count == 1,
          let item = items.first, let type = types.first(where: { item.types.contains($0) })
        else { return (count, nil) }
        return (count, item.data(forType: type))
      }
      if sample.0 == old.changeCount { continue }
      if let observed, observed != sample.0 { throw Problem("image_clipboard_busy") }
      observed = sample.0
      guard let data = sample.1 else { continue }
      // Don't consume an unrelated user copy or replace newer clipboard contents.
      guard
        [.keyDown, .leftMouseDown, .rightMouseDown].allSatisfy({
          CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) > now
            - started
        }), old.restore(ifChangeCountEquals: sample.0)
      else { throw Problem("image_clipboard_busy") }
      try require(stillCurrent(), "image_context_changed")
      return data
    }
    throw Problem("image_copy_timed_out")
  }
}
