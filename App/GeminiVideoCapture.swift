import AppKit
import ApplicationServices
import Foundation

// Called serially on DesktopQueue.shared, only inside a verified, completed answer row.
enum GeminiVideoCapture {
  private static let cardIDPrefix = "video_generation_rich_video"
  private static let downloadFolderTitles: Set<String> = [
    "下载", "下載", "Downloads", "ダウンロード", "다운로드", "Téléchargements", "Descargas",
  ]

  static func isCard(role: String, id: String, label: String) -> Bool {
    guard role == "AXButton" || role == "AXStaticText" else { return false }
    return id.hasPrefix(cardIDPrefix)
  }

  static func isLoadingCard(role: String, id: String) -> Bool {
    role == "AXBusyIndicator" && id.hasPrefix(cardIDPrefix)
  }

  static func cards(in row: [AX]) -> [AX] {
    row.filter { node in
      isCard(role: node.role, id: node.id, label: node.label)
    }
  }

  static func hasLoadingCard(in row: [AX]) -> Bool {
    row.contains { isLoadingCard(role: $0.role, id: $0.id) }
  }

  static func findDownloadAction(in actionNames: [String]) -> String? {
    actionNames.first(where: { $0.contains("Name:download\n") })
      ?? actionNames.first(where: { name in
        let lower = name.lowercased()
        return lower.contains("download") || name.contains("下载") || name.contains("下載")
      })
  }

  static func detectExtension(fromSuggestedFilename raw: String) -> String {
    let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return lower.hasSuffix(".gif") ? "gif" : "mp4"
  }

  static func collect(
    _ cards: [AX], app: AX, window: AX, root: AX, into reply: inout CollectedReply,
    stillCurrent: () -> Bool
  ) {
    for (idx, _) in cards.prefix(ReplyVideo.maxCount).enumerated() {
      do {
        let video = try autoreleasepool {
          try downloadVideo(
            cardIndex: idx, app: app, window: window, root: root, stillCurrent: stillCurrent)
        }
        reply.videos.append(video)
      } catch {
        reply.videoError = (error as? Problem)?.message ?? "video_capture_failed"
        return
      }
    }
    if cards.count > ReplyVideo.maxCount {
      reply.videoError = "video_count_limit"
    }
  }

  private static func actionNames(of element: AX) -> [String] {
    var ref: CFArray?
    AXUIElementCopyActionNames(element, &ref)
    return (ref as? [String]) ?? []
  }

  private static func liveVideoNodes(in root: AX) -> [AX] {
    root.walk(18, limit: 8000).filter { $0.id.hasPrefix(cardIDPrefix) }
  }

  private static func currentCard(at index: Int, in root: AX) -> AX? {
    let liveCards = liveVideoNodes(in: root)
    guard liveCards.indices.contains(index) else { return nil }
    return liveCards[index]
  }

  private static func downloadTarget(at index: Int, in root: AX) -> (AX, String)? {
    let nodes = liveVideoNodes(in: root)
    if nodes.indices.contains(index), let act = findDownloadAction(in: actionNames(of: nodes[index]))
    {
      return (nodes[index], act)
    }
    for node in nodes {
      if let act = findDownloadAction(in: actionNames(of: node)) {
        return (node, act)
      }
    }
    return nil
  }

  private static func findInSubtree(
    _ root: AX, depth: Int = 8, match: (AX) -> Bool
  ) -> AX? {
    if match(root) { return root }
    guard depth > 0 else { return nil }
    for child in root.children {
      if let hit = findInSubtree(child, depth: depth - 1, match: match) { return hit }
    }
    return nil
  }

  private static func visibleHoverPoint(for card: AX, in window: AX) -> CGPoint? {
    var pos = CGPoint.zero
    var size = CGSize.zero
    var wPos = CGPoint.zero
    var wSize = CGSize.zero
    guard let pv = ax(card, kAXPositionAttribute), CFGetTypeID(pv) == AXValueGetTypeID(),
      AXValueGetValue(pv as! AXValue, .cgPoint, &pos),
      let sv = ax(card, kAXSizeAttribute), CFGetTypeID(sv) == AXValueGetTypeID(),
      AXValueGetValue(sv as! AXValue, .cgSize, &size),
      let wpv = ax(window, kAXPositionAttribute), CFGetTypeID(wpv) == AXValueGetTypeID(),
      AXValueGetValue(wpv as! AXValue, .cgPoint, &wPos),
      let wsv = ax(window, kAXSizeAttribute), CFGetTypeID(wsv) == AXValueGetTypeID(),
      AXValueGetValue(wsv as! AXValue, .cgSize, &wSize),
      size.width > 40, size.height > 40
    else { return nil }
    let minX = max(pos.x + 30, wPos.x + 30)
    let maxX = min(pos.x + size.width - 30, wPos.x + wSize.width - 30)
    let minY = max(pos.y + 40, wPos.y + 80)
    let maxY = min(pos.y + size.height - 40, wPos.y + wSize.height - 150)
    guard maxX > minX, maxY > minY else { return nil }
    let x = min(max(pos.x + min(210, size.width * 0.35), minX), maxX)
    let y = min(max(pos.y + 110, minY), maxY)
    return CGPoint(x: x, y: y)
  }

  private static func hover(_ point: CGPoint) {
    CGWarpMouseCursorPosition(point)
    if let ev = CGEvent(
      mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
    {
      ev.post(tap: .cghidEventTap)
    }
  }

  private static func downloadVideo(
    cardIndex: Int, app: AX, window: AX, root: AX, stillCurrent: () -> Bool
  ) throws -> ReplyVideo {
    try require(stillCurrent(), "video_context_changed")
    guard let initialCard = currentCard(at: cardIndex, in: root) else {
      throw Problem("video_card_missing")
    }

    // Step 1: Ensure the inline player & overlay controls are mounted so `Name:download` is exposed.
    var readyCard: AX = initialCard
    var dlAction: String? = nil
    let savedMouseLoc = CGEvent(source: nil)?.location
    var didMoveMouse = false
    defer {
      if didMoveMouse, let savedMouseLoc {
        CGWarpMouseCursorPosition(savedMouseLoc)
      }
    }

    if let hit = downloadTarget(at: cardIndex, in: root) {
      readyCard = hit.0
      dlAction = hit.1
    } else {
      let pressTarget = currentCard(at: cardIndex, in: root) ?? initialCard
      let hoverPt = visibleHoverPoint(for: pressTarget, in: window)
      if let hoverPt, canDrive(app) && (ax(app, "AXFrontmost") as? Bool) == true {
        didMoveMouse = true
        hover(hoverPt)
        nap(0.25)
      }
      pressTarget.press(1.2)
      let started = now
      var lastJiggle = started
      var found: (AX, String)?
      while now - started < 45.0 {
        try require(stillCurrent(), "video_context_changed")
        if let hit = downloadTarget(at: cardIndex, in: root) {
          found = hit
          break
        }
        if didMoveMouse, let hoverPt, now - lastJiggle >= 2.5 {
          lastJiggle = now
          let dx: CGFloat = Int(now) % 2 == 0 ? 4 : -4
          hover(CGPoint(x: hoverPt.x + dx, y: hoverPt.y))
        }
        nap(0.25)
      }
      guard let loaded = found else {
        throw Problem("video_download_action_unavailable")
      }
      readyCard = loaded.0
      dlAction = loaded.1
    }
    guard let downloadAction = dlAction else {
      throw Problem("video_download_action_unavailable")
    }

    // Step 2: Trigger native download action and capture the `save-panel` AXSheet.
    let existingSheet = window.children.first { $0.role == "AXSheet" }
    try require(existingSheet == nil, "video_save_panel_busy")
    AXUIElementSetMessagingTimeout(readyCard, 2.0)
    let performErr = AXUIElementPerformAction(readyCard, downloadAction as CFString)
    try require(performErr == .success, "video_download_trigger_failed")

    let sheet: AX = try until(6.0, "video_save_panel_missing") {
      window.children.first {
        $0.role == "AXSheet" && ($0.id == "save-panel" || $0.id.contains("save"))
      } ?? window.children.first { $0.role == "AXSheet" }
    }

    var saved = false
    defer {
      if !saved {
        if let cancel = findInSubtree(
          sheet, match: { $0.role == "AXButton" && $0.id == "CancelButton" })
        {
          cancel.press(1.0)
        }
      }
    }

    guard
      let downloadsDir = FileManager.default.urls(
        for: .downloadsDirectory, in: .userDomainMask
      ).first
    else {
      throw Problem("downloads_directory_unavailable")
    }

    // Step 3: Direct NSSavePanel to ~/Downloads via its standard `where popup` AXPopUpButton.
    guard
      let wherePopup = findInSubtree(
        sheet, match: { $0.role == "AXPopUpButton" && $0.id == "where popup" })
    else {
      throw Problem("video_save_where_missing")
    }
    wherePopup.press(1.0)
    let whereMenu: AX = try until(3.0, "video_save_where_menu_missing") {
      wherePopup.children.first { $0.role == "AXMenu" }
    }
    guard
      let downloadsItem = whereMenu.children.first(where: { item in
        item.role == "AXMenuItem"
          && (ax(item, kAXEnabledAttribute) as? Bool ?? true)
          && downloadFolderTitles.contains(
            (ax(item, kAXTitleAttribute) as? String ?? "").trimmingCharacters(
              in: .whitespacesAndNewlines)
          )
      })
    else {
      _ = AXUIElementPerformAction(whereMenu, kAXCancelAction as CFString)
      throw Problem("video_save_downloads_item_missing")
    }
    downloadsItem.press(1.0)
    nap(0.25)

    // Step 4: Set a unique capture filename in `saveAsNameTextField` and press `OKButton`.
    guard
      let nameField = findInSubtree(
        sheet, match: { $0.role == "AXTextField" && $0.id == "saveAsNameTextField" }),
      let okButton = findInSubtree(
        sheet, match: { $0.role == "AXButton" && $0.id == "OKButton" })
    else {
      throw Problem("video_save_controls_missing")
    }
    let suggested = (ax(nameField, kAXValueAttribute) as? String) ?? "video.mp4"
    let ext = detectExtension(fromSuggestedFilename: suggested)
    let tempName = "gemini-worker-cap-\(UUID().uuidString.lowercased()).\(ext)"
    let targetURL = downloadsDir.appendingPathComponent(tempName)
    defer {
      // Always keep ~/Downloads spotless after moving bytes into content-addressed cache.
      try? FileManager.default.removeItem(at: targetURL)
    }

    try require(
      AXUIElementSetAttributeValue(nameField, kAXValueAttribute as CFString, tempName as CFString)
        == .success,
      "video_save_filename_failed")
    nap(0.15)
    let verifiedName = (ax(nameField, kAXValueAttribute) as? String ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    try require(verifiedName == tempName, "video_save_filename_mismatch")

    okButton.press(1.2)
    saved = true

    // Step 5: Wait for save-panel dismissal and stable media file write on disk.
    let _: Bool = try until(10.0, "video_save_panel_stuck") {
      window.children.contains(where: { $0.role == "AXSheet" }) ? nil : true
    }

    var previousSize: Int64 = -1
    let _: Bool = try until(30.0, "video_download_timed_out") {
      guard let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
        let size = (attrs[.size] as? NSNumber)?.int64Value,
        size > 128
      else {
        previousSize = -1
        return nil
      }
      if size == previousSize {
        return true
      }
      previousSize = size
      nap(0.25)
      return nil
    }

    return try ReplyVideo.inspectAndBuild(fileURL: targetURL)
  }
}
