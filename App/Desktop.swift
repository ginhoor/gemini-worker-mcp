import ApplicationServices
import Cocoa

// All Gemini UI operations (including the approval monitor) share DesktopQueue.shared.
typealias AX = AXUIElement
func ax(_ e: AX, _ name: String) -> CFTypeRef? {
  var v: CFTypeRef?
  AXUIElementCopyAttributeValue(e, name as CFString, &v)
  return v
}
func asAXElement(_ ref: CFTypeRef?) -> AX? {
  guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
  return (ref as! AX)
}
extension AXUIElement {
  var role: String { ax(self, "AXRole") as? String ?? "" }
  var id: String { ax(self, "AXIdentifier") as? String ?? "" }
  var text: String { ax(self, "AXValue") as? String ?? "" }
  var label: String {
    if let desc = ax(self, "AXDescription") as? String, !desc.isEmpty { return desc }
    if let title = ax(self, "AXTitle") as? String, !title.isEmpty { return title }
    return ""
  }
  var selected: Bool { ax(self, "AXSelected") as? Bool == true }
  var children: [AX] { ax(self, "AXChildren") as? [AX] ?? [] }
  func press(_ seconds: Float = 1.2) {
    AXUIElementSetMessagingTimeout(self, seconds)
    // SwiftUI sometimes invalidates the element before returning. Verify the resulting state instead.
    AXUIElementPerformAction(self, "AXPress" as CFString)
  }
  func walk(_ depth: Int, limit: Int = 350) -> [AX] {
    var items: [AX] = []
    func visit(_ node: AX, _ d: Int) {
      guard items.count < limit else { return }
      items.append(node)
      if d > 0 && node.role != "AXColumn" {
        for child in node.children { visit(child, d - 1) }
      }
    }
    visit(self, depth)
    return items
  }
}
struct Problem: Error {
  let message: String
  init(_ s: String) { message = s }
}
func require(_ flag: Bool, _ reason: String) throws { if !flag { throw Problem(reason) } }
func need<T>(_ x: T?, _ msg: String) throws -> T {
  guard let x else { throw Problem(msg) }
  return x
}
func nap(_ s: Double = 0.18) { Thread.sleep(forTimeInterval: s) }
var now: Double { ProcessInfo.processInfo.systemUptime }
@discardableResult func until<T>(_ timeout: Double, _ msg: String, _ body: () throws -> T?) throws
  -> T
{
  let startEpoch = EmergencyStop.shared.epoch
  let end = now + timeout
  repeat {
    if EmergencyStop.shared.isTripped(since: startEpoch) {
      throw Problem("emergency_stop_triggered")
    }
    if let v = try body() { return v }
    nap(0.13)
  } while now < end
  throw Problem(msg)
}
struct Request: Decodable {
  let op: String
  var prompt: String?
  var model: String?
  var mode: String?
  var thinking: String?
  var folder: String?
  var project: String?
  var workScope: String? { project ?? folder }
  var conversation: String?
  var previous: String?
  var timeout: Int?
  var cancelFile: String?
  var expectImage: Bool?
  var imageOutputDirectory: String?
  var imageAspectRatio: String?
  var expectVideo: Bool?
  var videoDuration: Int?
  var videoAspectRatio: String?
  var videoFormat: String?
  var videoOutputDirectory: String?
  var mediaRawPrompt: String?
  var mediaProvider: String?
  var flowAttempted: Bool?
  var flowFallbackReason: String?
  var flowModel: String?
  var flowResolution: String?
  var flowThinking: String?
  var flowDownloadQuality: String?
  var flowCount: Int?
  var flowMaxCredits: Int?
  var flowStartFrame: String?
  var flowEndFrame: String?
  var attachments: [String]?
}
func checkAX() throws -> AX {
  try require(AXIsProcessTrusted(), "accessibility_required")
  let p = try need(
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS")
      .first(where: { app in
        guard !app.isTerminated else { return false }
        guard let bsd = queryProcessBSDStatus(pid: app.processIdentifier) else { return false }
        return !bsd.isZombie
      }),
    "open_gemini")
  let a = AXUIElementCreateApplication(p.processIdentifier)
  AXUIElementSetMessagingTimeout(a, 1.5)
  return a
}

func isGeminiFrontmost(appAX: AX?) -> Bool {
  if let appAX, (ax(appAX, "AXFrontmost") as? Bool) == true {
    return true
  }
  return onMain {
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier == geminiBundleID
  }
}

func processResidentMemoryMB(pid: pid_t) -> Int? {
  var info = proc_taskinfo()
  let size = Int32(MemoryLayout<proc_taskinfo>.size)
  let rc = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
  guard rc == size else { return nil }
  return Int(info.pti_resident_size / (1024 * 1024))
}

func geminiResidentMemoryMB() -> Int? {
  guard
    let app = NSRunningApplication.runningApplications(
      withBundleIdentifier: "com.google.GeminiMacOS"
    ).first
  else { return nil }
  return processResidentMemoryMB(pid: app.processIdentifier)
}

func shouldAutoRestartGemini(
  rssMB: Int,
  thresholdMB: Int,
  activeCount: Int,
  queuedCount: Int,
  hasPendingRecoveryOrMaintenance: Bool,
  isFrontmost: Bool,
  hasDraft: Bool,
  cooldownElapsed: Bool
) -> Bool {
  thresholdMB > 0
    && rssMB >= thresholdMB
    && activeCount == 0
    && queuedCount == 0
    && !hasPendingRecoveryOrMaintenance
    && !isFrontmost
    && !hasDraft
    && cooldownElapsed
}

func shouldRestoreStolenFocus(
  hadPreviousApp: Bool,
  geminiBecameFrontmostOrAbove: Bool,
  secondsSinceMouseInput: Double,
  commandKeyHeld: Bool,
  operationElapsed: Double
) -> Bool {
  guard hadPreviousApp && geminiBecameFrontmostOrAbove else { return false }
  guard !commandKeyHeld else { return false }
  return secondsSinceMouseInput > operationElapsed + 0.15
}

/// Captures the user's active application before background Gemini Accessibility automation runs,
/// and restores it immediately if Gemini unexpectedly jumps to frontmost or above the user's active window
/// without intentional user mouse/⌘Tab interaction.
struct BackgroundFocusGuard {
  let previousApp: NSRunningApplication?
  let previousPID: pid_t
  let startedAt: Double
  private static var lastLogAt: Double = -1e9
  private static let logLock = NSLock()

  static func capture(excludingBundleIDs: Set<String> = [geminiBundleID]) -> BackgroundFocusGuard {
    let front: NSRunningApplication? = onMain { NSWorkspace.shared.frontmostApplication }
    var excluded = excludingBundleIDs
    if let selfBundle = Bundle.main.bundleIdentifier {
      excluded.insert(selfBundle)
    }
    let validPrev: NSRunningApplication? = {
      guard let front, !front.isTerminated else { return nil }
      if let bid = front.bundleIdentifier, excluded.contains(bid) { return nil }
      return front
    }()
    return BackgroundFocusGuard(
      previousApp: validPrev,
      previousPID: validPrev?.processIdentifier ?? 0,
      startedAt: now
    )
  }

  private static func secondsSinceMouseClick() -> Double {
    let left = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
    let right = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDown)
    return min(left, right)
  }

  private static func isGeminiWindowAbove(previousPID: pid_t) -> Bool {
    guard
      let geminiPID = NSRunningApplication.runningApplications(
        withBundleIdentifier: geminiBundleID
      ).first?.processIdentifier,
      let list = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
      ) as? [[String: Any]]
    else { return false }
    var geminiRank: Int?
    var prevRank: Int?
    for (idx, w) in list.enumerated() {
      let layer = w[kCGWindowLayer as String] as? Int ?? -1
      guard layer == 0 else { continue }
      let ownerPID = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
      if ownerPID == geminiPID && geminiRank == nil { geminiRank = idx }
      if ownerPID == previousPID && prevRank == nil { prevRank = idx }
      if geminiRank != nil && prevRank != nil { break }
    }
    guard let g = geminiRank, let p = prevRank else { return false }
    return g < p
  }

  @discardableResult
  func restoreIfGeminiStoleFocus() -> Bool {
    guard let prev = previousApp, !prev.isTerminated, previousPID > 0 else { return false }
    let currentFrontBundle: String? = onMain {
      NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }
    let frontIsGemini = (currentFrontBundle == geminiBundleID)
    let windowAbove = frontIsGemini || Self.isGeminiWindowAbove(previousPID: previousPID)
    let elapsed = max(0, now - startedAt)
    let mouseIdle = Self.secondsSinceMouseClick()
    let cmdHeld = CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand)
    guard
      shouldRestoreStolenFocus(
        hadPreviousApp: true,
        geminiBecameFrontmostOrAbove: windowAbove,
        secondsSinceMouseInput: mouseIdle,
        commandKeyHeld: cmdHeld,
        operationElapsed: elapsed
      )
    else { return false }

    let prevAX = AXUIElementCreateApplication(previousPID)
    AXUIElementSetMessagingTimeout(prevAX, 0.8)
    let axOK =
      AXUIElementSetAttributeValue(prevAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
      == .success
    let appOK: Bool = onMain {
      prev.activate(options: [])
    }
    let restored = axOK || appOK
    if restored {
      Self.logLock.lock()
      let shouldLog = (now - Self.lastLogAt >= 15.0)
      if shouldLog { Self.lastLogAt = now }
      Self.logLock.unlock()
      if shouldLog {
        let prevName = prev.localizedName ?? "previous app"
        log("检测到后台操作导致 Gemini 窗口上浮，已自动将焦点恢复回「\(prevName)」。")
      }
    }
    return restored
  }
}

@discardableResult
func restartGeminiAppGracefullyWithReport(
  config: GeminiRestartConfig = .default
) -> GeminiRestartResult {
  let restarter = GeminiAppRestarter(driver: LiveGeminiRestartDriver(), config: config)
  let result = restarter.restart()
  if result.succeeded {
    WorkerLogger.info(result.logSummary)
  } else {
    WorkerLogger.error(result.logSummary)
  }
  return result
}

@discardableResult
func relaunchGeminiAppInBackgroundWithReport(
  excludingPIDs: Set<pid_t> = [],
  config: GeminiRestartConfig = .default
) -> GeminiRestartResult {
  let restarter = GeminiAppRestarter(driver: LiveGeminiRestartDriver(), config: config)
  let result = restarter.relaunchOnly(excludingPIDs: excludingPIDs, maxAttempts: 1)
  if result.succeeded {
    WorkerLogger.info("Gemini.app 后续补拉成功：newPID=\(result.newPID.map(String.init) ?? "unknown")（总耗时 \(String(format: "%.1fs", result.totalDurationSeconds))）。")
  } else {
    WorkerLogger.error("Gemini.app 后续补拉失败：\(result.lastError ?? "unknown")。")
  }
  return result
}

@discardableResult
func restartGeminiAppGracefully() -> Bool {
  restartGeminiAppGracefullyWithReport().succeeded
}
struct ComposerTreeNode {
  let role: String
  let children: [ComposerTreeNode]
}

enum ComposerLocation: Equatable {
  case direct(textAreaScrollIndex: Int)
  case nested(panelIndex: Int, textAreaScrollIndex: Int)
}

func findComposerLocation(inRightPaneChildren children: [ComposerTreeNode]) -> ComposerLocation? {
  func directTextAreaScrollIndices(in nodes: [ComposerTreeNode]) -> [Int] {
    nodes.enumerated().compactMap { idx, node in
      guard node.role == "AXScrollArea", node.children.first?.role == "AXTextArea" else {
        return nil
      }
      return idx
    }
  }

  let direct = directTextAreaScrollIndices(in: children)
  if direct.count == 1 {
    return .direct(textAreaScrollIndex: direct[0])
  }
  if direct.count > 1 {
    return nil
  }

  // Start page (with or without a top banner such as a system-settings notice):
  // locate the unique immediate AXScrollArea / AXGroup child owning AXScrollArea -> AXTextArea.
  var nestedMatches: [ComposerLocation] = []
  for (panelIdx, child) in children.enumerated()
  where child.role == "AXScrollArea" || child.role == "AXGroup" {
    let nested = directTextAreaScrollIndices(in: child.children)
    if nested.count == 1 {
      nestedMatches.append(.nested(panelIndex: panelIdx, textAreaScrollIndex: nested[0]))
    } else if nested.count > 1 {
      return nil
    }
  }
  guard nestedMatches.count == 1 else { return nil }
  return nestedMatches[0]
}

func axFirstChild(_ element: AX) -> AX? {
  var count = 0
  let attr = kAXChildrenAttribute as CFString
  if AXUIElementGetAttributeValueCount(element, attr, &count) == .success {
    guard count > 0 else { return nil }
    var result: CFArray?
    if AXUIElementCopyAttributeValues(element, attr, 0, 1, &result) == .success,
      let first = (result as? [AX])?.first
    {
      return first
    }
  }
  return element.children.first
}

func axOutlineRowCount(_ outline: AX) -> Int {
  var count = 0
  if AXUIElementGetAttributeValueCount(outline, kAXRowsAttribute as CFString, &count) == .success {
    return count
  }
  if AXUIElementGetAttributeValueCount(outline, kAXChildrenAttribute as CFString, &count) == .success {
    return count
  }
  return 0
}

func resolveSidebarSelection(
  newChatSelected: Bool,
  selectedRowIDs: [String],
  visibleSelectedIDs: [String],
  selectedRowFallbackIDs: [String] = [],
  offscreenSelectedIDs: [String] = []
) -> String? {
  var ids: [String] = []
  func appendUnique(_ id: String) {
    if !ids.contains(id) { ids.append(id) }
  }
  if newChatSelected { appendUnique("new") }
  for id in selectedRowIDs { appendUnique(id) }
  if ids.isEmpty {
    for id in visibleSelectedIDs { appendUnique(id) }
  }
  if ids.isEmpty {
    for id in selectedRowFallbackIDs { appendUnique(id) }
  }
  if ids.isEmpty {
    for id in offscreenSelectedIDs { appendUnique(id) }
  }
  return ids.count == 1 ? ids[0] : nil
}

struct SidebarSelectionDiagnostics: Equatable {
  let newChatSelected: Bool
  let selectedRowsCount: Int
  let selectedRowIDs: [String]
  let selectedRowFallbackIDs: [String]
  let visibleSelectedIDs: [String]
  let offscreenSelectedIDs: [String]
  let outlineRowCount: Int

  var kind: String {
    var ids: [String] = []
    func appendUnique(_ id: String) {
      if !ids.contains(id) { ids.append(id) }
    }
    if newChatSelected { appendUnique("new") }
    for id in selectedRowIDs { appendUnique(id) }
    if ids.isEmpty {
      for id in visibleSelectedIDs { appendUnique(id) }
    }
    if ids.isEmpty {
      for id in selectedRowFallbackIDs { appendUnique(id) }
    }
    if ids.isEmpty {
      for id in offscreenSelectedIDs { appendUnique(id) }
    }
    if ids.isEmpty { return "empty" }
    if ids.count > 1 { return "multi(\(ids.count))" }
    return "single"
  }

  var summary: String {
    "kind=\(kind) newChat=\(newChatSelected) axSelectedRows=\(selectedRowsCount) confirmed=\(selectedRowIDs.count) fallback=\(selectedRowFallbackIDs.count) visible=\(visibleSelectedIDs.count) offscreen=\(offscreenSelectedIDs.count) totalRows=\(outlineRowCount)"
  }
}

private enum AmbiguousSelectionLogGuard {
  private static let lock = NSLock()
  private static var lastLogAt: [String: Double] = [:]

  static func logThrottled(key: String, interval: Double = 15.0, _ message: () -> String) {
    lock.lock()
    let prev = lastLogAt[key] ?? -1e9
    let shouldEmit = (now - prev >= interval)
    if shouldEmit { lastLogAt[key] = now }
    lock.unlock()
    if shouldEmit {
      log(message())
    }
  }
}

func findOffscreenSelectedConversationButtons(
  in outline: AX,
  skippingIndices: Set<Int> = [],
  maxRows: Int = 96
) -> [SidebarRowButton] {
  var totalRows = 0
  guard
    AXUIElementGetAttributeValueCount(outline, kAXRowsAttribute as CFString, &totalRows)
      == .success, totalRows > 0
  else { return [] }
  let scanLimit = min(totalRows, maxRows)
  var matches: [SidebarRowButton] = []
  var seenIDs = Set<String>()
  let batchSize = 16
  var offset = 0
  while offset < scanLimit {
    let len = min(batchSize, scanLimit - offset)
    var cfRows: CFArray?
    guard
      AXUIElementCopyAttributeValues(outline, kAXRowsAttribute as CFString, offset, len, &cfRows)
        == .success,
      let rows = cfRows as? [AX], !rows.isEmpty
    else { break }
    for (i, row) in rows.enumerated() {
      if skippingIndices.contains(offset + i) { continue }
      if let btn = sidebarConversationButton(fromRow: row), btn.selected,
        seenIDs.insert(btn.id).inserted
      {
        matches.append(btn)
        if matches.count >= 2 { return matches }
      }
    }
    offset += rows.count
  }
  return matches
}

struct SidebarRowButton {
  let element: AX
  let id: String
  let selected: Bool
  let description: String?
}

func sidebarConversationButton(fromRow row: AX, includeDescription: Bool = false) -> SidebarRowButton? {
  guard let cell = axFirstChild(row), let btn = axFirstChild(cell) else { return nil }
  let attrs: [String] = includeDescription
    ? [kAXRoleAttribute, kAXIdentifierAttribute, kAXSelectedAttribute, kAXDescriptionAttribute]
    : [kAXRoleAttribute, kAXIdentifierAttribute, kAXSelectedAttribute]
  var result: CFArray?
  let status = AXUIElementCopyMultipleAttributeValues(btn, attrs as CFArray, [], &result)
  guard status == .success, let values = result as? [AnyObject], values.count == attrs.count else {
    return nil
  }
  let role = values[0] as? String ?? ""
  let id = values[1] as? String ?? ""
  guard role == kAXButtonRole, id.hasPrefix("sidebar.conversation.") else { return nil }
  let selected = (values[2] as? Bool) == true
  let description = includeDescription ? (values[3] as? String) : nil
  return SidebarRowButton(element: btn, id: id, selected: selected, description: description)
}

func resolveComposerPanel(in right: AX) -> (panel: AX, box: AX)? {
  let rightChildren = right.children
  var directMatches: [AX] = []
  for child in rightChildren where child.role == "AXScrollArea" {
    if let first = axFirstChild(child), first.role == "AXTextArea" {
      directMatches.append(first)
    }
  }
  if directMatches.count == 1 {
    return (right, directMatches[0])
  }
  if directMatches.count > 1 {
    return nil
  }

  // Fallback for start page (including when Gemini displays a top notice/permission banner).
  var nestedMatches: [(panel: AX, box: AX)] = []
  for child in rightChildren where child.role == "AXScrollArea" || child.role == "AXGroup" {
    var areas: [AX] = []
    for grand in child.children where grand.role == "AXScrollArea" {
      if let first = axFirstChild(grand), first.role == "AXTextArea" {
        areas.append(first)
      }
    }
    if areas.count == 1 {
      nestedMatches.append((child, areas[0]))
    } else if areas.count > 1 {
      return nil
    }
  }
  guard nestedMatches.count == 1 else { return nil }
  return nestedMatches[0]
}

struct Screen {
  let window: AX
  let pane: AX
  let composer: AX?
  let box: AX?
  let hasQuestionPanel: Bool
  let outline: AX
  let newChatButton: AX?
  let current: String
  private let knownButtons: [String: AX]

  init(_ app: AX, settleAmbiguousSelection: Bool = true) throws {
    let windows = geminiMainWindows(app)
    try require(windows.count == 1, "need_one_gemini_window")
    let w = windows[0]
    try require(
      w.id != "open-panel" && !w.children.contains { $0.role == "AXSheet" }
        && (ax(w, "AXMinimized") as? Bool) != true, "dialog_or_minimized")
    let split = try need(
      w.children.filter { $0.role == "AXGroup" }.flatMap { $0.children }.first {
        $0.role == "AXSplitGroup"
      }, "open_full_window")
    let parts = split.children
    try require(parts.count == 3, "open_sidebar")
    let left = parts[0]
    let right = parts[2]
    let controls = left.children
    let outline = try need(
      controls.filter { $0.role == "AXScrollArea" }.flatMap { $0.children }.first {
        $0.role == "AXOutline"
      }, "open_sidebar")
    let newChat = findNewChatSidebarButton(in: controls)
    var cached: [String: AX] = [:]
    if let newChat { cached["new"] = newChat }

    func sampleSelection() -> (resolved: String?, diagnostics: SidebarSelectionDiagnostics) {
      // Resolve current selection via AXSelectedRows (O(1)) without materializing off-screen rows.
      let newChatSelected = newChat?.selected == true
      var selectedRowIDs: [String] = []
      var selectedRowFallbackIDs: [String] = []
      var selectedRowsCount = 0
      if let selectedRows = ax(outline, kAXSelectedRowsAttribute) as? [AX] {
        selectedRowsCount = selectedRows.count
        for row in selectedRows {
          if let btn = sidebarConversationButton(fromRow: row) {
            cached[btn.id] = btn.element
            if btn.selected {
              selectedRowIDs.append(btn.id)
            } else {
              selectedRowFallbackIDs.append(btn.id)
            }
          }
        }
      }

      var visibleSelectedIDs: [String] = []
      var visitedVisibleIndices = Set<Int>()
      if !newChatSelected && selectedRowIDs.isEmpty,
        let visibleRows = ax(outline, kAXVisibleRowsAttribute) as? [AX]
      {
        for row in visibleRows {
          if let idx = ax(row, kAXIndexAttribute) as? Int {
            visitedVisibleIndices.insert(idx)
          }
          if let btn = sidebarConversationButton(fromRow: row) {
            cached[btn.id] = btn.element
            if btn.selected { visibleSelectedIDs.append(btn.id) }
          }
        }
      }

      var offscreenSelectedIDs: [String] = []
      if resolveSidebarSelection(
        newChatSelected: newChatSelected,
        selectedRowIDs: selectedRowIDs,
        visibleSelectedIDs: visibleSelectedIDs,
        selectedRowFallbackIDs: selectedRowFallbackIDs
      ) == nil
        && !newChatSelected && selectedRowIDs.isEmpty && visibleSelectedIDs.isEmpty
        && selectedRowFallbackIDs.isEmpty
        && !hasActiveMediaToolComposer(in: right)
      {
        // Rare error-path fallback: when high concurrency pushes the currently selected
        // conversation below AXVisibleRows and AXSelectedRows is empty, run a bounded chunked scan.
        let offscreen = findOffscreenSelectedConversationButtons(
          in: outline, skippingIndices: visitedVisibleIndices)
        for btn in offscreen {
          cached[btn.id] = btn.element
          offscreenSelectedIDs.append(btn.id)
        }
      }

      let resolved = resolveSidebarSelection(
        newChatSelected: newChatSelected,
        selectedRowIDs: selectedRowIDs,
        visibleSelectedIDs: visibleSelectedIDs,
        selectedRowFallbackIDs: selectedRowFallbackIDs,
        offscreenSelectedIDs: offscreenSelectedIDs
      )
      let diag = SidebarSelectionDiagnostics(
        newChatSelected: newChatSelected,
        selectedRowsCount: selectedRowsCount,
        selectedRowIDs: selectedRowIDs,
        selectedRowFallbackIDs: selectedRowFallbackIDs,
        visibleSelectedIDs: visibleSelectedIDs,
        offscreenSelectedIDs: offscreenSelectedIDs,
        outlineRowCount: axOutlineRowCount(outline)
      )
      return (resolved, diag)
    }

    var attempt = sampleSelection()
    if attempt.resolved == nil
      && !(attempt.diagnostics.kind == "empty" && hasActiveMediaToolComposer(in: right))
      && settleAmbiguousSelection
    {
      // Absorb single-frame SwiftUI AXOutline transition/re-sort races before declaring ambiguous_selection.
      nap(0.15)
      attempt = sampleSelection()
    }

    let resolvedCurrent: String
    if let resolved = attempt.resolved {
      resolvedCurrent = resolved
    } else if attempt.diagnostics.kind == "empty" && hasActiveMediaToolComposer(in: right) {
      resolvedCurrent = "new"
    } else {
      AmbiguousSelectionLogGuard.logThrottled(key: "screen_ambiguous_selection") {
        "侧边栏选中状态解析失败（ambiguous_selection）：\(attempt.diagnostics.summary)"
      }
      throw Problem("ambiguous_selection")
    }

    // Check for an interactive multiple-choice question overlay BEFORE resolving the composer,
    // so a conversation asking a clarifying question never triggers `composer_not_ready` or blocks other jobs.
    if findInteractiveQuestionCard(in: right) != nil {
      self.window = w
      self.outline = outline
      self.newChatButton = newChat
      self.knownButtons = cached
      self.current = resolvedCurrent
      self.box = nil
      self.composer = nil
      self.hasQuestionPanel = true
      self.pane = right
      return
    }

    guard let resolved = resolveComposerPanel(in: right) else {
      throw Problem("composer_not_ready")
    }
    self.window = w
    self.outline = outline
    self.newChatButton = newChat
    self.knownButtons = cached
    self.current = resolvedCurrent
    box = resolved.box
    composer = resolved.panel
    hasQuestionPanel = false
    pane = right
  }

  var sidebarRowCount: Int { axOutlineRowCount(outline) }

  struct SidebarVisibilitySnapshot {
    let orderedIDs: [String]
    let attentionIDs: Set<String>
    /// Conversations visibly marked as genuinely running (`isInProgress`).
    /// Never includes orange-flagged "Needs attention" ("需要注意") rows that are not in progress.
    let inProgressIDs: Set<String>
  }

  func visibleSidebarSnapshot() -> SidebarVisibilitySnapshot {
    var ordered: [String] = []
    var seen: Set<String> = []
    var attention: Set<String> = []
    var inProgress: Set<String> = []
    if let visibleRows = ax(outline, kAXVisibleRowsAttribute) as? [AX] {
      for row in visibleRows {
        guard let btn = sidebarConversationButton(fromRow: row, includeDescription: true) else {
          continue
        }
        if seen.insert(btn.id).inserted {
          ordered.append(btn.id)
        }
        if let label = btn.description {
          if SidebarQueue.needsAttention(label) {
            attention.insert(btn.id)
          }
          if SidebarQueue.isInProgress(label) {
            inProgress.insert(btn.id)
          }
        }
      }
    }
    return SidebarVisibilitySnapshot(
      orderedIDs: ordered, attentionIDs: attention, inProgressIDs: inProgress)
  }

  /// Scans sidebar rows (including scrolled rows up to `maxRows`) for conversations marked genuinely
  /// in progress ("进行中" / "In progress" / "Running") so pre-dispatch concurrency checks account
  /// for both Worker-managed and manually launched Gemini tasks without counting stale orange-flagged
  /// "Needs attention" ("需要注意") sessions.
  func allInProgressSidebarConversationIDs(maxRows: Int = 120) -> Set<String> {
    var inProgress: Set<String> = []
    let rows =
      (ax(outline, kAXRowsAttribute) as? [AX])
      ?? (ax(outline, kAXVisibleRowsAttribute) as? [AX])
      ?? []
    for row in rows.prefix(maxRows) {
      guard let btn = sidebarConversationButton(fromRow: row, includeDescription: true),
        let label = btn.description
      else { continue }
      if SidebarQueue.isInProgress(label) {
        inProgress.insert(btn.id)
      }
    }
    return inProgress
  }

  func visibleConversationButtons() -> [String: AX] {
    var result = knownButtons
    if let visibleRows = ax(outline, kAXVisibleRowsAttribute) as? [AX] {
      for row in visibleRows {
        if let btn = sidebarConversationButton(fromRow: row), result[btn.id] == nil {
          result[btn.id] = btn.element
        }
      }
    }
    return result
  }

  var visibleConversationCount: Int {
    let all = visibleConversationButtons()
    return all.keys.filter { $0 != "new" }.count
  }

  func visibleConversationIDs() -> Set<String> {
    Set(visibleConversationButtons().keys)
  }

  func sidebarButton(for target: String, allowOffscreenScan: Bool = true) -> AX? {
    if target == "new" { return newChatButton }
    if let cached = knownButtons[target] { return cached }

    // Check currently materialized visible rows first to avoid off-screen SwiftUI row churn.
    var visitedRowIndices = Set<Int>()
    if let visibleRows = ax(outline, kAXVisibleRowsAttribute) as? [AX] {
      for row in visibleRows {
        if let idx = ax(row, kAXIndexAttribute) as? Int {
          visitedRowIndices.insert(idx)
        }
        if let btn = sidebarConversationButton(fromRow: row), btn.id == target {
          return btn.element
        }
      }
    }
    guard allowOffscreenScan else { return nil }

    // On-demand fallback for explicit navigation to an older off-screen conversation:
    // scan in small chunks and stop immediately on first match.
    var totalRows = 0
    if AXUIElementGetAttributeValueCount(outline, kAXRowsAttribute as CFString, &totalRows)
      == .success, totalRows > 0
    {
      let batchSize = 16
      var offset = 0
      while offset < totalRows {
        let len = min(batchSize, totalRows - offset)
        var cfRows: CFArray?
        guard
          AXUIElementCopyAttributeValues(
            outline, kAXRowsAttribute as CFString, offset, len, &cfRows) == .success,
          let rows = cfRows as? [AX], !rows.isEmpty
        else { break }
        for (i, row) in rows.enumerated() {
          if visitedRowIndices.contains(offset + i) { continue }
          if let btn = sidebarConversationButton(fromRow: row), btn.id == target {
            return btn.element
          }
        }
        offset += rows.count
      }
      return nil
    }

    for row in outline.children {
      if let btn = sidebarConversationButton(fromRow: row), btn.id == target {
        return btn.element
      }
    }
    return nil
  }
  var controls: [AX] { composer?.children ?? [] }
  var boxText: String { box?.text ?? "" }
  func requireBox() throws -> AX {
    if let box { return box }
    throw Problem(hasQuestionPanel ? "question_card_pending" : "composer_not_ready")
  }
  func button(_ id: String) -> AX? { controls.first { $0.id == id } }
  var selector: AX? { button("tab_stop_model_selector") }
  var mode: String? {
    let btn = button("chat-input-mode-toggle")?.children.first { $0.selected }
    switch btn?.id {
    case "chat-input-mode-ask": return "chat"
    case "chat-input-mode-assign": return "task"
    default: return nil
    }
  }
  func idle(leavingRunning: Bool = false) throws {
    if hasQuestionPanel {
      // A bottom question card temporarily replaces the composer without any unsent user draft;
      // leaving this conversation to poll or launch other jobs is safe.
      return
    }
    let activeBox = try requireBox()
    try require(ax(activeBox, "AXValue") as? String == "", "draft_present")
    let sendBtn = button("send_button")
    let sendEnabled = sendBtn.map { (ax($0, kAXEnabledAttribute) as? Bool) != false } ?? false
    try require(
      !isBusyOrSendReady(
        hasStopButton: button("stop_button") != nil,
        leavingRunning: leavingRunning,
        hasSendButton: sendBtn != nil,
        sendButtonEnabled: sendEnabled
      ),
      "busy_or_draft")
    try require(
      !controls.contains { $0.role == "AXMenu" } && selector?.children.isEmpty == true,
      "menu_or_dialog_open")
  }
  var rows: [AX] {
    guard current != "new" else { return [] }
    return pane.children.filter { $0.role == "AXScrollArea" }.compactMap { $0.children.first }
      .flatMap { $0.children }.filter { $0.role == "AXRow" }
  }
}

func isBusyOrSendReady(
  hasStopButton: Bool,
  leavingRunning: Bool,
  hasSendButton: Bool,
  sendButtonEnabled: Bool
) -> Bool {
  let stopBlocking = hasStopButton && !leavingRunning
  let sendBlocking = hasSendButton && sendButtonEnabled
  return stopBlocking || sendBlocking
}

func isMediaStudioGalleryElement(id: String) -> Bool {
  id.hasPrefix("media_gen_gallery_")
    || id.hasPrefix("media_gen_filter_tab_")
    || id.hasPrefix("media_gen_template_")
}

let builtInModelNames = ["hydrogen", "neon", "carbon"]
let builtInModelAliases: [String: String] = [
  "helium": "hydrogen",
  "argon": "neon",
  "flash-lite": "auto",
  "flash_lite": "auto",
  "helium-low": "auto",
]

func isNewChatButtonLabel(_ label: String) -> Bool {
  let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
  return [
    "发起新对话", "發起新對話", "新对话", "新對話",
    "New chat", "Start new chat",
    "新しいチャット", "새 채팅", "Neuer Chat", "Nouveau chat", "Nuevo chat",
  ].contains(trimmed)
}

func isNewChatSidebarButton(role: String, identifier: String, label: String) -> Bool {
  guard role == kAXButtonRole else { return false }
  let lowerID = identifier.lowercased()
  if lowerID == "sidebar_toggle" || lowerID == "sidebar_header_search"
    || lowerID.hasPrefix("sidebar.conversation.")
    || lowerID.contains("search") || lowerID.contains("settings")
    || lowerID.contains("account") || lowerID.contains("agent")
  {
    return false
  }
  if isNewChatButtonLabel(label) { return true }
  return lowerID.contains("new_chat") || lowerID.contains("newchat")
}

private func findNewChatSidebarButton(in controls: [AX]) -> AX? {
  controls.first {
    isNewChatSidebarButton(role: $0.role, identifier: $0.id, label: $0.label)
  }
}

func isThinkingSubmenuLabel(_ label: String) -> Bool {
  let lower = label.lowercased()
  return label.contains("思考等级") || label.contains("思考等級") || lower.contains("thinking")
}

func normalizeModelSlug(_ raw: String) -> String {
  var v = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  var stripped = true
  while stripped {
    stripped = false
    for prefix in ["gemini-", "gemini ", "4 ", "3 "] {
      if v.hasPrefix(prefix) {
        v = String(v.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        stripped = true
      }
    }
  }
  return builtInModelAliases[v] ?? v
}

func stripLeadingSelectionMark(_ raw: String) -> String {
  var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  while let first = s.first, ["✓", "✔", "☑", "•", "·"].contains(first) {
    s.removeFirst()
    s = s.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  return s
}

func modelName(_ s: String, extraModels: [String] = []) -> String? {
  let trimmed = stripLeadingSelectionMark(s)
  guard !trimmed.isEmpty, !isThinkingSubmenuLabel(trimmed) else { return nil }
  let v = trimmed.lowercased()
  if v.hasPrefix("自动") || v.hasPrefix("自動") || v.hasPrefix("auto") { return "auto" }
  let candidates = extraModels.map(normalizeModelSlug).filter { !$0.isEmpty } + builtInModelNames
  if let known = candidates.first(where: { v.contains($0) }) {
    return known
  }
  for (alias, canonical) in builtInModelAliases where v.contains(alias) {
    return canonical
  }
  // Fallback for future/custom Gemini models not yet in the built-in list.
  let slug = normalizeModelSlug(trimmed)
  guard !slug.isEmpty, slug.count <= 64 else { return nil }
  return slug
}
func levelName(_ s: String) -> String? {
  let trimmed = stripLeadingSelectionMark(s)
  let lower = trimmed.lowercased()
  for (name, cns) in [("low", ["低"]), ("medium", ["中"]), ("high", ["高"])] {
    if cns.contains(where: { trimmed.hasPrefix($0) }) || lower.hasPrefix(name) { return name }
  }
  return nil
}

// MARK: - Resilient Popover & Menu Discovery (macOS 14 / 15 / 26 / 27)

struct PopoverNodeSnapshot {
  let role: String
  let identifier: String
  let label: String
  let pressable: Bool
  let index: Int
  let children: [PopoverNodeSnapshot]
}

enum PopoverMenuKind: Equatable {
  case model
  case thinking
}

private let menuOptionRoles: Set<String> = [
  kAXButtonRole, kAXMenuItemRole, kAXRadioButtonRole, kAXCheckBoxRole,
]

func isRecognizedModelMenuOptionLabel(_ rawLabel: String, extraModels: [String] = []) -> Bool {
  let trimmed = stripLeadingSelectionMark(rawLabel)
  guard !trimmed.isEmpty else { return false }
  if isThinkingSubmenuLabel(trimmed) { return true }
  let lower = trimmed.lowercased()
  if lower.hasPrefix("自动") || lower.hasPrefix("自動") || lower.hasPrefix("auto") { return true }
  let known =
    extraModels.map(normalizeModelSlug).filter { !$0.isEmpty } + builtInModelNames
    + Array(builtInModelAliases.keys)
  return known.contains { lower.contains($0) }
}

private func isNestedMenuOptionContainer(_ node: PopoverNodeSnapshot) -> Bool {
  guard node.role == kAXMenuItemRole else { return false }
  return node.children.contains { child in
    child.role == kAXScrollAreaRole
      || menuOptionRoles.contains(child.role)
      || child.children.contains { menuOptionRoles.contains($0.role) }
  }
}

func isNestedMenuOptionContainer(_ element: AX) -> Bool {
  guard element.role == kAXMenuItemRole else { return false }
  for child in element.children.prefix(8) {
    let childRole = child.role
    if childRole == kAXScrollAreaRole || menuOptionRoles.contains(childRole) {
      return true
    }
    if child.children.prefix(8).contains(where: { menuOptionRoles.contains($0.role) }) {
      return true
    }
  }
  return false
}

func extractMenuOptionIndices(from roots: [PopoverNodeSnapshot], maxDepth: Int = 8) -> [Int] {
  var primary: [Int] = []
  var fallbackPressable: [Int] = []
  func visit(_ node: PopoverNodeSnapshot, depth: Int) {
    if node.role == kAXOutlineRole || node.role == kAXTextAreaRole || node.role == kAXSheetRole {
      return
    }
    if menuOptionRoles.contains(node.role) && !isNestedMenuOptionContainer(node) {
      if node.identifier != "tab_stop_model_selector" {
        primary.append(node.index)
      }
      // Treat interactive buttons / menu items as leaves.
      return
    }
    if node.pressable
      && (node.role == kAXGroupRole || node.role == kAXRowRole || node.role == kAXCellRole)
      && !node.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      fallbackPressable.append(node.index)
    }
    guard depth < maxDepth else { return }
    for child in node.children {
      visit(child, depth: depth + 1)
    }
  }
  for root in roots {
    visit(root, depth: 0)
  }
  return primary.isEmpty ? fallbackPressable : primary
}

func selectMatchingMenuContainerIndex(
  containers: [(optionLabels: [String], isDirectAnchorChild: Bool)],
  kind: PopoverMenuKind,
  extraModels: [String] = []
) -> Int? {
  // Pass 1: semantic match (strongest signal, works even when popovers attach to window/app on macOS 26).
  for (idx, container) in containers.enumerated() where !container.optionLabels.isEmpty {
    switch kind {
    case .model:
      let hits = container.optionLabels.filter {
        isRecognizedModelMenuOptionLabel($0, extraModels: extraModels)
      }.count
      if hits >= 2 || (container.isDirectAnchorChild && hits >= 1) {
        return idx
      }
    case .thinking:
      let hits = container.optionLabels.filter { levelName($0) != nil }.count
      if hits >= 2 || (container.isDirectAnchorChild && hits >= 1) {
        return idx
      }
    }
  }
  // Pass 2: direct anchor child fallback (preserves custom/localized labels attached directly to selector/sub).
  if let directIdx = containers.firstIndex(where: {
    $0.isDirectAnchorChild && !$0.optionLabels.isEmpty
  }) {
    return directIdx
  }
  return nil
}

func menuOptionLabel(_ element: AX) -> String {
  let direct = element.label.trimmingCharacters(in: .whitespacesAndNewlines)
  var parts: [String] = []
  if !direct.isEmpty { parts.append(direct) }
  let childTexts = collectAXButtonTexts(from: element.children, maxDepth: 3, limit: 12)
  for text in childTexts {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { continue }
    if !parts.contains(where: { $0.contains(trimmed) }) {
      parts.append(trimmed)
    }
  }
  return parts.joined(separator: " ")
}

private func collectMenuOptions(in container: AX, maxDepth: Int = 8, limit: Int = 240) -> [AX] {
  var primary: [AX] = []
  var fallbackPressable: [AX] = []
  var visited = 0
  func visit(_ node: AX, depth: Int) {
    guard visited < limit else { return }
    visited += 1
    let role = node.role
    if role == kAXOutlineRole || role == kAXTextAreaRole || role == kAXSheetRole { return }
    if menuOptionRoles.contains(role) && !isNestedMenuOptionContainer(node) {
      if node.id != "tab_stop_model_selector" {
        primary.append(node)
      }
      return
    }
    if (role == kAXGroupRole || role == kAXRowRole || role == kAXCellRole)
      && axElementSupportsPress(node)
    {
      let lbl = menuOptionLabel(node)
      if !lbl.isEmpty {
        fallbackPressable.append(node)
      }
    }
    guard depth < maxDepth else { return }
    for child in node.children.prefix(40) {
      visit(child, depth: depth + 1)
    }
  }
  visit(container, depth: 0)
  return primary.isEmpty ? fallbackPressable : primary
}

func choices(_ btn: AX) -> [AX] {
  var collected: [AX] = []
  for child in btn.children where child.role == "AXPopover" || child.role == "AXMenu" {
    collected.append(contentsOf: collectMenuOptions(in: child))
  }
  return collected
}

private func candidatePopoverContainers(
  app: AX, screen: Screen, anchor: AX
) -> [(container: AX, isDirectAnchorChild: Bool)] {
  var result: [(AX, Bool)] = []
  func appendUnique(_ el: AX, direct: Bool) {
    if !result.contains(where: { CFEqual($0.0, el) }) {
      result.append((el, direct))
    }
  }
  // 1. Direct children of the anchor button (macOS 27 standard SwiftUI popover path).
  for child in anchor.children where child.role == "AXPopover" || child.role == "AXMenu" {
    appendUnique(child, direct: true)
  }
  // 2. Composer and right-pane children.
  for child in screen.controls where child.role == "AXPopover" || child.role == "AXMenu" {
    appendUnique(child, direct: false)
  }
  for child in screen.pane.children where child.role == "AXPopover" || child.role == "AXMenu" {
    appendUnique(child, direct: false)
  }
  // 3. Main window children (macOS 26 often attaches NSPopover / AXMenu to the parent window).
  for child in screen.window.children {
    let r = child.role
    if r == "AXPopover" || r == "AXMenu" {
      appendUnique(child, direct: false)
    } else if r == kAXGroupRole {
      for grand in child.children where grand.role == "AXPopover" || grand.role == "AXMenu" {
        appendUnique(grand, direct: false)
      }
    }
  }
  // 4. Separate auxiliary popover windows & top-level app popovers/menus (macOS 26 NSPopoverWindow).
  if let appWindows = ax(app, "AXWindows") as? [AX] {
    for w in appWindows {
      if CFEqual(w, screen.window) || w.id == "open-panel" || isGeminiSettingsWindow(w) {
        continue
      }
      let subrole = ax(w, kAXSubroleAttribute) as? String ?? ""
      if subrole != kAXStandardWindowSubrole {
        appendUnique(w, direct: false)
      }
    }
  }
  if let appChildren = ax(app, kAXChildrenAttribute) as? [AX] {
    for child in appChildren where child.role == "AXPopover" || child.role == "AXMenu" {
      appendUnique(child, direct: false)
    }
  }
  // 5. Focused UI element parent climb (universal fallback: macOS focuses the first item when a popover opens).
  if let focused = asAXElement(ax(app, kAXFocusedUIElementAttribute)) {
    var cursor: AX? = focused
    for _ in 0..<10 {
      guard let el = cursor else { break }
      let r = el.role
      if r == "AXPopover" || r == "AXMenu" {
        appendUnique(el, direct: false)
        break
      }
      if r == kAXWindowRole {
        if !CFEqual(el, screen.window) && !isGeminiSettingsWindow(el) && el.id != "open-panel" {
          appendUnique(el, direct: false)
        }
        break
      }
      cursor = asAXElement(ax(el, kAXParentAttribute))
    }
  }
  return result
}

private func findMenuPopover(
  app: AX, screen: Screen, anchor: AX, kind: PopoverMenuKind, extraModels: [String] = []
) -> (container: AX, options: [AX])? {
  let rawContainers = candidatePopoverContainers(app: app, screen: screen, anchor: anchor)
  guard !rawContainers.isEmpty else { return nil }
  var optionsPerContainer: [[AX]] = []
  var descriptors: [(optionLabels: [String], isDirectAnchorChild: Bool)] = []
  for entry in rawContainers {
    let opts = collectMenuOptions(in: entry.container)
    optionsPerContainer.append(opts)
    descriptors.append((opts.map(menuOptionLabel), entry.isDirectAnchorChild))
  }
  guard
    let chosenIdx = selectMatchingMenuContainerIndex(
      containers: descriptors, kind: kind, extraModels: extraModels)
  else { return nil }
  return (rawContainers[chosenIdx].container, optionsPerContainer[chosenIdx])
}

private func dismissMenuPopover(_ container: AX, options: [AX], anchor: AX) {
  AXUIElementPerformAction(container, "AXCancel" as CFString)
  AXUIElementPerformAction(anchor, "AXCancel" as CFString)
  if let selected = options.first(where: { $0.selected }) {
    selected.press(0.5)
  }
}

func selectModel(
  _ app: AX, _ s: Screen, _ model: String, _ level: String?, extraModels: [String] = []
) throws {
  let selector = try need(s.selector, "model_picker_missing")
  let wanted = normalizeModelSlug(model)
  func openModelMenu() throws -> (container: AX, options: [AX]) {
    if let existing = findMenuPopover(
      app: app, screen: s, anchor: selector, kind: .model, extraModels: extraModels),
      !existing.options.isEmpty
    {
      return existing
    }
    selector.press()
    return try until(3, "model_menu_missing") {
      findMenuPopover(app: app, screen: s, anchor: selector, kind: .model, extraModels: extraModels)
    }
  }
  func waitPopoverClosed(_ errorCode: String) throws {
    try until(2.5, errorCode) {
      let directClosed = selector.children.filter {
        $0.role == "AXPopover" || $0.role == "AXMenu"
      }.isEmpty
      let stillOpen =
        findMenuPopover(
          app: app, screen: s, anchor: selector, kind: .model, extraModels: extraModels) != nil
      return (directClosed && !stillOpen) ? true : nil
    }
  }
  if modelName(selector.label, extraModels: extraModels) != wanted {
    let (container, options) = try openModelMenu()
    guard let option = options.first(where: {
      let lbl = menuOptionLabel($0)
      return modelName(lbl, extraModels: extraModels) == wanted
        || normalizeModelSlug(lbl) == wanted
        || lbl.lowercased().contains(wanted)
    }) else {
      dismissMenuPopover(container, options: options, anchor: selector)
      throw Problem("model_unavailable")
    }
    if (ax(option, kAXEnabledAttribute) as? Bool) == false {
      dismissMenuPopover(container, options: options, anchor: selector)
      throw Problem("model_quota_disabled")
    }
    option.press()
    try until(3, "model_not_applied") {
      let current = modelName(selector.label, extraModels: extraModels)
      let matches = current == wanted || selector.label.lowercased().contains(wanted)
      let directClosed = selector.children.filter {
        $0.role == "AXPopover" || $0.role == "AXMenu"
      }.isEmpty
      let stillOpen =
        findMenuPopover(
          app: app, screen: s, anchor: selector, kind: .model, extraModels: extraModels) != nil
      return (matches && directClosed && !stillOpen) ? true : nil
    }
  }
  if let level {
    for pass in 0...1 {
      let (modelContainer, options) = try openModelMenu()
      guard
        let sub = options.first(where: { isThinkingSubmenuLabel(menuOptionLabel($0)) })
      else {
        dismissMenuPopover(modelContainer, options: options, anchor: selector)
        throw Problem("thinking_unavailable")
      }
      sub.press()
      let (thinkingContainer, levels): (AX, [AX]) = try until(3, "thinking_menu_missing") {
        findMenuPopover(app: app, screen: s, anchor: sub, kind: .thinking)
      }
      guard let option = levels.first(where: { levelName(menuOptionLabel($0)) == level }) else {
        dismissMenuPopover(thinkingContainer, options: levels, anchor: sub)
        dismissMenuPopover(modelContainer, options: options, anchor: selector)
        throw Problem("thinking_unavailable")
      }
      let already = option.selected
      option.press()
      try waitPopoverClosed("thinking_menu_still_open")
      if already { return }
      try require(pass == 0, "thinking_not_applied")
    }
  }
}
func folderButton(_ s: Screen) -> AX? {
  s.controls.first {
    $0.role == "AXButton"
      && ["文件夹", "資料夾", "Folder", "Folders", "フォルダ", "폴더", "Ordner", "Dossier", "Carpeta"]
        .contains($0.label)
  }
}
func isRemoveSelectionLabel(_ label: String) -> Bool {
  ["移除", "Remove", "移除此选择", "移除此選擇", "Remove selection", "削除", "제거"].contains(label)
}
func isRemoveToolLabel(_ label: String) -> Bool {
  ["移除工具", "Remove tool", "ツールを削除", "도구 제거"].contains(label)
}
func isAttachmentPreviewLabel(_ label: String) -> Bool {
  ["预览附件", "預覽附件", "Preview attachment", "Attachment preview", "添付ファイルをプレビュー", "첨부 파일 미리보기"]
    .contains(label)
}
func isAttachPlusButtonLabel(_ label: String) -> Bool {
  ["附加", "Attach", "添加", "Add", "追加", "추가"].contains(label)
}
private let videoDurationButtonLabels: Set<String> = [
  "视频时长", "影片長度", "影片時長", "Video duration", "Duration", "動画の長さ", "동영상 길이",
]
private let videoAspectButtonLabels: Set<String> = [
  "视频宽高比", "影片長寬比", "影片寬高比", "Video aspect ratio", "Aspect ratio", "動画のアスペクト比", "동영상 가로세로 비율",
]
private let videoFormatButtonLabels: Set<String> = [
  "视频格式", "影片格式", "Video format", "Format", "動画形式", "동영상 형식",
]
private let createVideoMenuItemLabels: Set<String> = [
  "生成视频", "生成影片", "創作影片", "创作视频", "Create video", "Generate video", "Video", "動画を作成", "동영상 만들기",
]

func hasActiveMediaToolComposer(in pane: AX) -> Bool {
  var hasModelSelector = false
  var hasMediaTool = false
  for node in pane.walk(6, limit: 220) {
    let id = node.id
    if isMediaStudioGalleryElement(id: id) {
      // Standalone Image/Video Studio sidebar tabs render gallery cards and filter tabs
      // (and no model selector); treat them as unselected sidebar state so auto-recovery
      // can switch cleanly back to New Chat when empty.
      return false
    }
    guard node.role == "AXButton" else { continue }
    if id == "tab_stop_model_selector" {
      hasModelSelector = true
      continue
    }
    let lbl = node.label
    if isRemoveToolLabel(lbl) || videoDurationButtonLabels.contains(lbl)
      || videoAspectButtonLabels.contains(lbl) || videoFormatButtonLabels.contains(lbl)
    {
      hasMediaTool = true
    }
  }
  return hasModelSelector && hasMediaTool
}

private func hasRemoveAttachmentAction(_ button: AX) -> Bool {
  var actionsRef: CFArray?
  AXUIElementCopyActionNames(button, &actionsRef)
  let actions = (actionsRef as? [String]) ?? []
  return actions.contains {
    $0.contains("移除附件") || $0.lowercased().contains("remove attachment")
  }
}

private func nonConversationComposerContainers(in s: Screen) -> [AX] {
  var containers: [AX] = []
  func appendUnique(_ el: AX) {
    if !containers.contains(where: { CFEqual($0, el) }) {
      containers.append(el)
    }
  }
  for ctrl in s.controls { appendUnique(ctrl) }
  for child in s.pane.children { appendUnique(child) }
  return containers
}

func attachmentPreviewButtons(in s: Screen) -> [AX] {
  var result: [AX] = []
  func appendUnique(_ el: AX) {
    if !result.contains(where: { CFEqual($0, el) }) {
      result.append(el)
    }
  }
  for ctrl in nonConversationComposerContainers(in: s) {
    if ctrl.role == "AXButton" && (isAttachmentPreviewLabel(ctrl.label) || hasRemoveAttachmentAction(ctrl)) {
      appendUnique(ctrl)
    } else if ctrl.role == "AXScrollArea" || ctrl.role == "AXGroup" {
      let kids = ctrl.children
      if kids.contains(where: {
        $0.role == "AXTextArea" || $0.role == "AXOutline" || $0.role == "AXRow"
          || $0.id.hasPrefix("media_gen_template_")
      }) {
        continue
      }
      // Skip the large conversation list wrapper AXScrollArea -> AXGroup -> AXRow
      if kids.count == 1 && kids[0].role == "AXGroup"
        && kids[0].children.contains(where: { $0.role == "AXRow" || $0.id.hasPrefix("media_gen_template_") })
      {
        continue
      }
      for sub in ctrl.walk(4, limit: 60)
      where sub.role == "AXButton" && (isAttachmentPreviewLabel(sub.label) || hasRemoveAttachmentAction(sub)) {
        appendUnique(sub)
      }
    }
  }
  return result
}

func hasUploadingAttachment(in s: Screen) -> Bool {
  for ctrl in nonConversationComposerContainers(in: s) where ctrl.role == "AXScrollArea" || ctrl.role == "AXGroup" {
    let kids = ctrl.children
    if kids.contains(where: {
      $0.role == "AXTextArea" || $0.role == "AXOutline" || $0.role == "AXRow"
        || $0.id.hasPrefix("media_gen_template_")
    }) {
      continue
    }
    if kids.count == 1 && kids[0].role == "AXGroup"
      && kids[0].children.contains(where: { $0.role == "AXRow" || $0.id.hasPrefix("media_gen_template_") })
    {
      continue
    }
    if ctrl.walk(4, limit: 60).contains(where: { $0.role == "AXBusyIndicator" }) {
      return true
    }
  }
  return false
}

@discardableResult
func removeAttachmentPreviewButton(_ button: AX) -> Bool {
  var actionsRef: CFArray?
  AXUIElementCopyActionNames(button, &actionsRef)
  let actions = (actionsRef as? [String]) ?? []
  if let rmAct = actions.first(where: {
    $0.contains("移除附件") || $0.contains("移除") || $0.lowercased().contains("remove")
  }) {
    return AXUIElementPerformAction(button, rmAct as CFString) == .success
  }
  return false
}

func removeSelectionCount(_ s: Screen) -> Int {
  s.controls.filter { isRemoveSelectionLabel($0.label) }.count
}
func totalAttachmentChipCount(_ s: Screen) -> Int {
  removeSelectionCount(s) + attachmentPreviewButtons(in: s).count
}
func containsSelection(_ s: Screen) -> Bool {
  totalAttachmentChipCount(s) > 0
}
private func findEditPasteMenuItem(_ app: AX) -> AX? {
  guard let menuBar = asAXElement(ax(app, kAXMenuBarAttribute)) else { return nil }
  let editTitles: Set<String> = [
    "编辑", "編輯", "Edit", "編集", "편집", "Bearbeiten", "Édition", "Editar",
  ]
  let pasteTitles: Set<String> = [
    "粘贴", "貼上", "Paste", "ペースト", "붙여넣기", "Einsetzen", "Coller", "Pegar",
  ]
  for top in menuBar.children {
    let topTitle = (ax(top, kAXTitleAttribute) as? String ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard editTitles.contains(topTitle) else { continue }
    for sub in top.children {
      for item in sub.children {
        let itemTitle = (ax(item, kAXTitleAttribute) as? String ?? "")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if pasteTitles.contains(itemTitle) { return item }
      }
    }
  }
  return nil
}
/// Safely attach validated local images/PDFs to Gemini's composer via Accessibility Edit -> Paste,
/// waiting for upload completion (`AXBusyIndicator` cleared) and restoring the user's NSPasteboard snapshot.
func attachLocalFiles(_ app: AX, _ s: Screen, paths: [String]) throws {
  guard !paths.isEmpty else { return }
  let validated = try SafeAttachmentReader.readAttachments(paths: paths)
  let pb = NSPasteboard.general
  let snapshot = PasteboardSnapshot.capture(pb)
  var expectedChangeCount: Int?
  defer {
    if let expectedChangeCount {
      _ = snapshot.restore(ifChangeCountEquals: expectedChangeCount, to: pb)
    }
  }
  for item in validated {
    let liveBefore = try Screen(app)
    let box = try liveBefore.requireBox()
    let beforeCount = totalAttachmentChipCount(liveBefore)
    let countAfterWrite: Int = onMain {
      pb.clearContents()
      let fileURL = NSURL(fileURLWithPath: item.path)
      if item.isImage, let img = NSImage(data: item.bytes) {
        pb.writeObjects([img, fileURL])
      } else {
        pb.writeObjects([fileURL])
      }
      return pb.changeCount
    }
    expectedChangeCount = countAfterWrite
    nap(0.15)
    _ = AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    nap(0.12)
    if (ax(box, kAXFocusedAttribute) as? Bool) != true {
      box.press(0.4)
      nap(0.12)
      _ = AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      nap(0.12)
    }
    var pasteItem = try need(findEditPasteMenuItem(app), "paste_menu_unavailable")
    let pasteEnabledInitial = (ax(pasteItem, kAXEnabledAttribute) as? Bool) ?? true
    if !pasteEnabledInitial {
      box.press(0.4)
      nap(0.15)
      _ = AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      nap(0.15)
      if let refreshed = findEditPasteMenuItem(app) {
        pasteItem = refreshed
      }
    }
    pasteItem.press(0.8)
    var attached = false
    for attempt in 0...1 {
      let waitSecs = attempt == 0 ? 4.5 : 8.0
      let ok: Bool =
        (try? until(waitSecs, "attachment_paste_retry") {
          guard let after = try? Screen(app), after.current == liveBefore.current else { return nil }
          return (totalAttachmentChipCount(after) > beforeCount && !hasUploadingAttachment(in: after))
            ? true : nil
        }) ?? false
      if ok {
        attached = true
        break
      }
      if attempt == 0 {
        // Retry once after explicitly pressing box + refreshing Edit -> Paste (if not mid-upload).
        if let mid = try? Screen(app), hasUploadingAttachment(in: mid) {
          continue
        }
        box.press(0.4)
        nap(0.15)
        _ = AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        nap(0.15)
        if let refreshed = findEditPasteMenuItem(app) {
          pasteItem = refreshed
        }
        pasteItem.press(0.8)
      }
    }
    if !attached {
      let after = try? Screen(app)
      let afterCount = after.map(totalAttachmentChipCount) ?? -1
      let uploading = after.map(hasUploadingAttachment) ?? false
      let pasteEnAfter = (ax(pasteItem, kAXEnabledAttribute) as? Bool) ?? false
      let boxFocused = (ax(box, kAXFocusedAttribute) as? Bool) ?? false
      let labels = (after?.controls ?? []).map { "\($0.role):\($0.label)" }.prefix(14).joined(separator: ",")
      log(
        "attachLocalFiles timeout: before=\(beforeCount) after=\(afterCount) uploading=\(uploading) pasteEnabled=\(pasteEnabledInitial)/\(pasteEnAfter) boxFocused=\(boxFocused) controls=[\(labels)]"
      )
      throw Problem("attachment_paste_failed")
    }
    nap(0.15)
  }
}

func matchesVideoDurationMenuItem(_ title: String, seconds: Int) -> Bool {
  let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  return trimmed.contains("\(seconds) 秒") || trimmed.contains("\(seconds)秒")
    || trimmed.contains("\(seconds)s") || trimmed.contains("\(seconds) sec")
    || trimmed == "\(seconds)"
}

func matchesVideoAspectMenuItem(_ title: String, aspectRatio: String) -> Bool {
  let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  if aspectRatio == "9:16" {
    return trimmed.contains("9:16") || trimmed.contains("纵向") || trimmed.contains("直向")
      || trimmed.contains("portrait") || trimmed.contains("vertical") || trimmed.contains("縦")
      || trimmed.contains("세로")
  }
  return trimmed.contains("16:9") || trimmed.contains("横向") || trimmed.contains("橫向")
    || trimmed.contains("landscape") || trimmed.contains("horizontal") || trimmed.contains("横")
    || trimmed.contains("가로")
}

func matchesVideoFormatMenuItem(_ title: String, format: String) -> Bool {
  let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  if format == "gif" {
    return trimmed == "gif" || trimmed.contains("gif")
  }
  return trimmed == "视频" || trimmed == "影片" || trimmed == "video" || trimmed == "動画"
    || trimmed == "동영상" || trimmed.contains("mp4")
}

private func findOpenAXMenus(app: AX, window: AX) -> [AX] {
  var out: [AX] = []
  for node in window.walk(8, limit: 400) where node.role == "AXMenu" {
    out.append(node)
  }
  if let appChildren = ax(app, kAXChildrenAttribute) as? [AX] {
    for child in appChildren where child.role == "AXMenu" {
      if !out.contains(where: { CFEqual($0, child) }) {
        out.append(child)
      }
    }
  }
  return out
}

private func cancelAllOpenAXMenus(app: AX, window: AX) {
  for menu in findOpenAXMenus(app: app, window: window) {
    _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
  }
}

private func removeMediaToolIfPresent(_ app: AX) {
  guard let live = try? Screen(app),
    let rmTool = live.controls.first(where: { $0.role == "AXButton" && isRemoveToolLabel($0.label) })
  else { return }
  rmTool.press(0.5)
  _ = try? until(2.5, "tool_remove_timeout") {
    guard let cur = try? Screen(app) else { return nil as Bool? }
    return cur.controls.contains(where: { $0.role == "AXButton" && isRemoveToolLabel($0.label) })
      ? nil : true
  }
}

private func pickComposerDropdownOption(
  app: AX,
  buttonLabels: Set<String>,
  alreadySelected: (String) -> Bool,
  itemMatches: (String) -> Bool,
  missingButtonError: String,
  missingOptionError: String,
  optionalIfMissingButton: Bool = false
) throws {
  let live = try Screen(app)
  guard
    let btn = live.controls.first(where: { $0.role == "AXButton" && buttonLabels.contains($0.label) })
  else {
    if optionalIfMissingButton { return }
    throw Problem(missingButtonError)
  }
  let currentVal = (ax(btn, kAXValueAttribute) as? String ?? "")
    .trimmingCharacters(in: .whitespacesAndNewlines)
  if !currentVal.isEmpty && alreadySelected(currentVal) {
    return
  }
  cancelAllOpenAXMenus(app: app, window: live.window)
  btn.press(0.5)
  let menu: AX = try until(3.0, "\(missingOptionError)_menu") {
    let menus = findOpenAXMenus(app: app, window: live.window)
    return menus.first(where: { m in
      m.children.contains(where: { $0.role == "AXMenuItem" })
    })
  }
  let items = menu.children.filter {
    $0.role == "AXMenuItem" && (ax($0, kAXEnabledAttribute) as? Bool ?? true)
  }
  guard
    let chosen = items.first(where: {
      let title = (ax($0, kAXTitleAttribute) as? String ?? $0.label)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return !title.isEmpty && itemMatches(title)
    })
  else {
    _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
    throw Problem(missingOptionError)
  }
  chosen.press(0.8)
  nap(0.25)
  cancelAllOpenAXMenus(app: app, window: live.window)
}

/// Activates Gemini's native Video creation tool (`+ 附加 -> 生成视频`) and applies
/// native duration (`10`/`15`), aspect ratio (`16:9`/`9:16`), and format (`video`/`gif`) controls.
func configureVideoComposer(
  _ app: AX, duration: Int?, aspectRatio: String?, format: String?
) throws {
  var live = try Screen(app)
  if !hasActiveMediaToolComposer(in: live.pane) {
    guard
      let attachBtn = live.controls.first(where: {
        $0.role == "AXButton" && isAttachPlusButtonLabel($0.label)
      })
    else {
      throw Problem("video_tool_button_missing")
    }
    cancelAllOpenAXMenus(app: app, window: live.window)
    attachBtn.press(0.5)
    let menu: AX = try until(3.0, "video_tool_menu_missing") {
      findOpenAXMenus(app: app, window: live.window).first(where: { m in
        m.children.contains(where: { $0.role == "AXMenuItem" })
      })
    }
    guard
      let videoItem = menu.children.first(where: { item in
        item.role == "AXMenuItem"
          && createVideoMenuItemLabels.contains(
            (ax(item, kAXTitleAttribute) as? String ?? item.label)
              .trimmingCharacters(in: .whitespacesAndNewlines))
      })
    else {
      _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
      throw Problem("video_tool_unavailable")
    }
    videoItem.press(0.8)
    live = try until(4.0, "video_tool_not_activated") {
      guard let after = try? Screen(app), hasActiveMediaToolComposer(in: after.pane) else {
        return nil
      }
      return after
    }
  }

  let effectiveFormat = format ?? "video"
  try pickComposerDropdownOption(
    app: app,
    buttonLabels: videoFormatButtonLabels,
    alreadySelected: { val in
      effectiveFormat == "gif" ? val.lowercased().contains("gif") : false
    },
    itemMatches: { matchesVideoFormatMenuItem($0, format: effectiveFormat) },
    missingButtonError: "video_format_button_missing",
    missingOptionError: "video_format_unavailable",
    optionalIfMissingButton: effectiveFormat == "video"
  )

  if effectiveFormat != "gif", let dur = duration {
    try pickComposerDropdownOption(
      app: app,
      buttonLabels: videoDurationButtonLabels,
      alreadySelected: { matchesVideoDurationMenuItem($0, seconds: dur) },
      itemMatches: { matchesVideoDurationMenuItem($0, seconds: dur) },
      missingButtonError: "video_duration_button_missing",
      missingOptionError: "video_duration_unavailable"
    )
  }

  if let ratio = aspectRatio {
    try pickComposerDropdownOption(
      app: app,
      buttonLabels: videoAspectButtonLabels,
      alreadySelected: { matchesVideoAspectMenuItem($0, aspectRatio: ratio) },
      itemMatches: { matchesVideoAspectMenuItem($0, aspectRatio: ratio) },
      missingButtonError: "video_aspect_button_missing",
      missingOptionError: "video_aspect_unavailable",
      optionalIfMissingButton: effectiveFormat == "gif"
    )
  }
}
func connectedFolderPath(_ item: String) -> String? {
  guard item == "~" || item.hasPrefix("~/") || item.hasPrefix("/") else { return nil }
  let path = (item as NSString).expandingTildeInPath
  let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
  return canonical == "/" ? nil : canonical
}
private func findMatchingFolderMenuItems(in menu: AX, path: String) -> [AX] {
  var matches: [AX] = []
  for item in menu.walk(6, limit: 1500)
  where menuOptionRoles.contains(item.role) && !isNestedMenuOptionContainer(item) {
    var pathCandidates = item.children.filter { $0.role == "AXStaticText" }.map { $0.text }
    pathCandidates.append(contentsOf: collectAXButtonTexts(from: item.children, maxDepth: 2, limit: 8))
    let directLabel = item.label
    if !directLabel.isEmpty { pathCandidates.append(directLabel) }
    let directValue = (axValue(item, kAXValueAttribute) as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !directValue.isEmpty { pathCandidates.append(directValue) }
    if pathCandidates.contains(where: { connectedFolderPath($0) == path }) {
      matches.append(item)
    }
  }
  return matches
}
func attach(_ app: AX, _ s: Screen, _ path: String) throws {
  var lastScreen = s
  for attempt in 0...1 {
    if attempt > 0 {
      nap(0.3)
      lastScreen = try Screen(app)
      if hasFolder(lastScreen, path) { return }
    }
    let btn = try need(folderButton(lastScreen), "folder_button_missing")
    btn.press(0.35)
    let menu: AX
    do {
      menu = try until(3, "folder_menu_missing") {
        if let direct = lastScreen.controls.first(where: { $0.role == "AXMenu" }) { return direct }
        let candidates = candidatePopoverContainers(app: app, screen: lastScreen, anchor: btn)
        return candidates.first(where: {
          !collectMenuOptions(in: $0.container).isEmpty
        })?.container
      }
    } catch let e as Problem where e.message == "folder_menu_missing" && attempt == 0 {
      continue
    }
    // SwiftUI's ConnectedFolderScrollMenuItem rows can populate shortly after the menu opens;
    // returns immediately on first poll when already populated.
    let matches: [AX] =
      (try? until(attempt == 0 ? 1.2 : 1.5, "folder_match_timeout") {
        let found = findMatchingFolderMenuItems(in: menu, path: path)
        return found.isEmpty ? nil : found
      }) ?? []
    if matches.count == 1 {
      matches[0].press()
      AXUIElementPerformAction(menu, "AXCancel" as CFString)
      let _: Bool = try until(3, "folder_not_applied") { () -> Bool? in
        guard let live = try? Screen(app), hasFolder(live, path),
          !live.controls.contains(where: { $0.role == "AXMenu" })
        else { return nil }
        return true
      }
      return
    }
    AXUIElementPerformAction(menu, "AXCancel" as CFString)
    if attempt == 0 && matches.isEmpty {
      continue
    }
    throw Problem(
      L(
        "folder_not_connected: Task → 文件夹 → 添加新文件夹，首次授权后移除草稿中的选择，再重试",
        "folder_not_connected: In Gemini (Task → Folder → Add new folder), authorize the directory once, remove the draft chip, then retry"
      ))
  }
}
func hasFolder(_ s: Screen, _ path: String) -> Bool {
  let name = URL(fileURLWithPath: path).lastPathComponent
  return containsSelection(s) && s.controls.contains { $0.role == "AXButton" && $0.label == name }
}
func select(
  _ app: AX,
  _ target: String,
  from s: Screen,
  leavingRunning: Bool = false,
  recentWorkerPrompts: [String] = []
) throws -> Screen {
  if target == s.current {
    if target == "new" && containsSelection(s) {
      let settled = try ensureIdleScreen(
        app, s, leavingRunning: leavingRunning, recentWorkerPrompts: recentWorkerPrompts)
      try require(canDrive(app), "user_interacting")
      if settled.current == "new" && !containsSelection(settled) {
        return settled
      }
      for _ in 0..<8 {
        guard let live = try? Screen(app), live.current == "new", containsSelection(live) else {
          break
        }
        if let preview = attachmentPreviewButtons(in: live).first {
          _ = removeAttachmentPreviewButton(preview)
          nap(0.2)
        } else if let remove = live.controls.first(where: { isRemoveSelectionLabel($0.label) }) {
          remove.press(0.35)
          nap(0.2)
        } else {
          throw Problem("attachment_remove_unavailable")
        }
      }
      return try until(4, "attachment_remove_failed") {
        guard let clean = try? Screen(app), clean.current == "new", !containsSelection(clean)
        else { return nil }
        return clean
      }
    }
    return s
  }
  let readySource = try ensureIdleScreen(
    app, s, leavingRunning: leavingRunning, recentWorkerPrompts: recentWorkerPrompts)
  try require(canDrive(app), "user_interacting")
  try require(!containsSelection(readySource) || readySource.current != "new", "existing_attachment")
  for attempt in 0...1 {
    let rawLive = attempt == 0 ? readySource : ((try? Screen(app)) ?? readySource)
    if rawLive.current == target { return rawLive }
    let live: Screen
    if attempt > 0 {
      live = try ensureIdleScreen(
        app, rawLive, leavingRunning: leavingRunning, recentWorkerPrompts: recentWorkerPrompts)
      try require(canDrive(app), "user_interacting")
    } else {
      live = rawLive
    }
    try need(live.sidebarButton(for: target), "conversation_not_in_sidebar").press()
    nap(0.32)
    if let after = try? until(attempt == 0 ? 4.0 : 5.0, "switch_failed", {
      guard let cur = try? Screen(app), cur.current == target else { return nil as Screen? }
      return cur
    }) {
      return after
    }
  }
  throw Problem("switch_failed")
}
func latest(_ s: Screen) -> [AX] { s.rows.suffix(8).flatMap { $0.walk(12) } }
func matchesPrompt(_ nodes: [AX], _ prompt: String) -> Bool {
  let v = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
  return nodes.contains {
    $0.role == "AXHeading"
      && [$0.label, $0.text].contains(where: {
        $0.trimmingCharacters(in: .whitespacesAndNewlines) == v
      })
  }
}

func isTableCopyButton(_ label: String) -> Bool {
  let lower = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  return lower == "复制表格" || lower == "複製表格" || lower == "copy table"
    || lower.contains("表格") || lower.contains("table") || lower.contains("テーブル")
}

func isResponseCopyButton(id: String, label: String) -> Bool {
  guard id == "copy-button" else { return false }
  return !isTableCopyButton(label)
}

struct AnswerNode {
  let role: String
  let id: String
  let label: String
  let text: String
}

func extractAnswerText(from nodes: [AnswerNode]) -> String? {
  guard let footerIndex = nodes.lastIndex(where: { isResponseCopyButton(id: $0.id, label: $0.label) }) else {
    return nil
  }
  let texts = nodes.prefix(footerIndex).compactMap { node -> String? in
    let rich =
      node.role == "AXButton" && (node.id.contains("code-widget") || node.text.contains("\u{fffc}"))
    guard rich || ["AXStaticText", "AXTextArea", "AXHeading", "AXLink"].contains(node.role) else {
      return nil
    }
    let value = node.label.isEmpty ? node.text : node.label
    return value.isEmpty ? nil : value
  }
  let value = texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  return value.isEmpty ? nil : value
}

private let partialNoiseExactLabels: Set<String> = [
  "正在思考", "思考中", "显示思考过程", "顯示思考過程", "正在等待输入", "正在等待輸入",
  "需要输入内容", "需要輸入內容", "thinking", "show thinking", "waiting for input", "needs input",
  "not now", "continue", "继续", "繼續", "允许", "允許", "不允许", "不允許", "始终允许", "始終允許",
]

private let partialNoiseSubstrings: [String] = [
  "gemini 是一款 ai 工具",
  "gemini 是一款ai工具",
  "gemini is an ai tool",
  "gemini can make mistakes",
  "选择允许 gemini 在此应用上执行操作",
  "選擇允許 gemini 在此應用程式上執行操作",
  "choose to allow gemini to perform actions",
]

/// Extract best-effort partial assistant output from an interrupted/stopped/failed turn so callers
/// receive preserved progress (`incomplete: true`, `partial_answer`) instead of losing generated work.
func extractPartialAssistantText(from nodes: [AnswerNode]) -> String? {
  if let completed = extractAnswerText(from: nodes), !completed.isEmpty {
    return completed
  }
  var lines: [String] = []
  for node in nodes {
    if node.id.hasPrefix("chat.failedTurnErr") || node.id == "copy-button" { continue }
    let rich =
      node.role == "AXButton" && (node.id.contains("code-widget") || node.text.contains("\u{fffc}"))
    guard rich || ["AXStaticText", "AXTextArea", "AXHeading", "AXLink"].contains(node.role) else {
      continue
    }
    let raw = (node.label.isEmpty ? node.text : node.label)
      .replacingOccurrences(of: "\u{fffc}", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { continue }
    let lower = raw.lowercased()
    if partialNoiseExactLabels.contains(lower) { continue }
    if partialNoiseSubstrings.contains(where: { lower.contains($0) }) { continue }
    if lines.last != raw {
      lines.append(raw)
    }
  }
  let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  return joined.isEmpty ? nil : joined
}

func isPromptBoundaryRow(_ nodes: [AnswerNode]) -> Bool {
  guard !nodes.contains(where: { isResponseCopyButton(id: $0.id, label: $0.label) }) else {
    return false
  }
  let hasPromptCopy = nodes.contains(where: {
    $0.id.contains("copy-button") && !isTableCopyButton($0.label)
  })
  return nodes.contains(where: {
    $0.role == "AXHeading" && ($0.id.hasPrefix("userMessage.") || hasPromptCopy)
  })
}

private func makeAnswerNode(_ node: AX) -> AnswerNode {
  let role = node.role
  var label = node.label
  if label.isEmpty && role == kAXButtonRole {
    let texts = collectAXButtonTexts(from: node.children)
    if !texts.isEmpty {
      label = texts.joined(separator: " ")
    }
  }
  return AnswerNode(role: role, id: node.id, label: label, text: node.text)
}

private func isFollowingPromptRow(_ row: [AX]) -> Bool {
  let nodes = row.map(makeAnswerNode)
  return isPromptBoundaryRow(nodes)
}

func onMain<T>(_ work: () -> T) -> T {
  Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
}

struct PasteboardSnapshot {
  let items: [[(NSPasteboard.PasteboardType, Data)]]
  let changeCount: Int

  static func capture(_ pb: NSPasteboard = .general) -> PasteboardSnapshot {
    onMain {
      autoreleasepool {
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).compactMap { item in
          var pairs: [(NSPasteboard.PasteboardType, Data)] = []
          for type in item.types {
            if let data = item.data(forType: type) {
              pairs.append((type, data))
            }
          }
          return pairs.isEmpty ? nil : pairs
        }
        return PasteboardSnapshot(items: saved, changeCount: pb.changeCount)
      }
    }
  }

  func restore(ifChangeCountEquals expectedCount: Int, to pb: NSPasteboard = .general) -> Bool {
    onMain {
      autoreleasepool {
        guard pb.changeCount == expectedCount else { return false }
        pb.clearContents()
        guard !items.isEmpty else { return true }
        let restored: [NSPasteboardItem] = items.map { pairs in
          let item = NSPasteboardItem()
          for (type, data) in pairs {
            item.setData(data, forType: type)
          }
          return item
        }
        return pb.writeObjects(restored)
      }
    }
  }
}

private func findCompletedAnswerRow(_ s: Screen, _ prompt: String, allowFollowingTurns: Bool = false) throws -> [AX]? {
  let rows = s.rows.suffix(12).map { $0.walk(18, limit: 8000) }
  guard let index = rows.lastIndex(where: { matchesPrompt($0, prompt) }) else { return nil }
  let rawTail = rows.dropFirst(index + 1)
  let tail: ArraySlice<[AX]>
  if allowFollowingTurns {
    tail = rawTail.prefix(while: { !isFollowingPromptRow($0) })
  } else {
    // Do not attribute another turn's response to a worker prompt.
    if rawTail.contains(where: isFollowingPromptRow) {
      throw Problem("conversation_modified")
    }
    tail = rawTail
  }
  if tail.joined().contains(where: { $0.id.hasPrefix("chat.failedTurnErr") }) {
    throw Problem("gemini_failed_turn")
  }
  let tailAnswerNodes = tail.joined().map(makeAnswerNode)
  if detectPendingApprovalCard(in: tailAnswerNodes) != nil {
    return nil
  }
  if s.button("stop_button") == nil {
    if isGeminiSessionEndedCard(nodes: tailAnswerNodes) {
      throw Problem("gemini_session_ended")
    }
  }
  if GeminiVideoCapture.hasLoadingCard(in: Array(tail.joined())) {
    return nil
  }
  guard s.button("stop_button") == nil,
    let row = tail.last(where: { nodes in
      nodes.contains(where: { isResponseCopyButton(id: $0.id, label: $0.label) })
        || !GeminiImageCapture.cards(in: nodes).isEmpty
        || !GeminiVideoCapture.cards(in: nodes).isEmpty
    })
  else { return nil }
  return row
}

// Read-only check used for followup verification and fallback extraction without touching the pasteboard.
func answer(_ s: Screen, _ prompt: String, allowFollowingTurns: Bool = false) throws -> String? {
  guard let row = try findCompletedAnswerRow(s, prompt, allowFollowingTurns: allowFollowingTurns) else {
    return nil
  }
  let answerNodes = row.map(makeAnswerNode)
  if !GeminiImageCapture.cards(in: row).isEmpty || !GeminiVideoCapture.cards(in: row).isEmpty {
    return extractAnswerText(from: answerNodes) ?? ""
  }
  guard let value = extractAnswerText(from: answerNodes) else {
    throw Problem("response_not_text")
  }
  return value
}

private func copyResponseViaButton(_ copyButton: AX) -> String? {
  let pb = NSPasteboard.general
  let snapshot = PasteboardSnapshot.capture(pb)
  var copiedCount: Int?
  defer {
    if let copiedCount {
      _ = snapshot.restore(ifChangeCountEquals: copiedCount, to: pb)
    }
  }
  for attempt in 0...1 {
    if attempt == 1 {
      AXUIElementPerformAction(copyButton, "AXScrollToVisible" as CFString)
      nap(0.25)
    }
    let beforePress = onMain { pb.changeCount }
    copyButton.press(1.2)
    let deadline = now + (attempt == 0 ? 1.0 : 1.5)
    while now < deadline {
      let current: (Int, String?) = onMain { (pb.changeCount, pb.string(forType: .string)) }
      if current.0 != beforePress {
        copiedCount = current.0
        let trimmed = (current.1 ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
          return trimmed
        }
      }
      nap(0.06)
    }
  }
  return nil
}

// Collect Markdown, images, and videos independently. Media-only turns are valid.
func collectAnswer(_ app: AX, _ s: Screen, _ prompt: String, allowFollowingTurns: Bool = false)
  throws -> CollectedReply?
{
  guard let row = try findCompletedAnswerRow(s, prompt, allowFollowingTurns: allowFollowingTurns),
    let root = row.first else { return nil }
  let imageCards = GeminiImageCapture.cards(in: row)
  let videoCards = GeminiVideoCapture.cards(in: row)
  let copy = row.last(where: { isResponseCopyButton(id: $0.id, label: $0.label) })
  func fallbackText() -> String? {
    let nodes = row.map(makeAnswerNode)
    return extractAnswerText(from: nodes)
  }
  if imageCards.isEmpty && videoCards.isEmpty {
    guard let text = copy.flatMap(copyResponseViaButton) ?? fallbackText() else {
      throw Problem("response_not_text")
    }
    return CollectedReply(text: text)
  }
  let fallback = fallbackText()?.replacingOccurrences(of: "\u{fffc}", with: "")
    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  let copied = fallback.isEmpty ? nil : copy.flatMap(copyResponseViaButton)
  var reply = CollectedReply(text: copied ?? fallback)
  reply.text = reply.text.replacingOccurrences(of: "\u{fffc}", with: "")
    .trimmingCharacters(in: .whitespacesAndNewlines)
  let stillCurrent: () -> Bool = {
    guard let live = try? Screen(app), live.current == s.current, live.button("stop_button") == nil
    else { return false }
    return live.rows.contains { CFEqual($0, root) }
  }
  if !imageCards.isEmpty {
    GeminiImageCapture.collect(imageCards, root: root, into: &reply, stillCurrent: stillCurrent)
  }
  if !videoCards.isEmpty {
    GeminiVideoCapture.collect(
      videoCards, app: app, window: s.window, root: root, into: &reply, stillCurrent: stillCurrent)
  }
  return reply
}
func canceled(_ r: Request) -> Bool {
  r.cancelFile.map { FileManager.default.fileExists(atPath: $0) } ?? false
}
func canDrive(_ app: AX) -> Bool {
  if ax(app, "AXFrontmost") as? Bool != true { return true }
  return [.keyDown, .leftMouseDown, .rightMouseDown].allSatisfy {
    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) > 4
  }
}

func canLeaveActiveScreen(
  current: String,
  hasStopButton: Bool,
  managedRunningConversations: Set<String>
) -> Bool {
  !hasStopButton || managedRunningConversations.contains(current)
}

@discardableResult
func restore(_ app: AX, _ cid: String, _ original: String) -> Bool {
  if cid == original { return true }
  for attempt in 0...1 {
    if attempt > 0 { nap(0.35) }
    guard let live = try? Screen(app) else { continue }
    if live.current == original { return true }
    guard live.current == cid, live.boxText.isEmpty else { return false }
    if let back = try? select(app, original, from: live, leavingRunning: true),
      back.current == original
    {
      return true
    }
  }
  // If restoring an off-screen original left the sidebar unselected/ambiguous,
  // recover non-destructively so the next tick does not surface a transient blocker.
  if (try? Screen(app, settleAmbiguousSelection: false)) == nil {
    _ = tryRestoreSidebarSelection(app)
  }
  return false
}

func ensureIdleScreen(
  _ app: AX,
  _ screen: Screen,
  leavingRunning: Bool = false,
  recentWorkerPrompts: [String] = []
) throws -> Screen {
  do {
    try screen.idle(leavingRunning: leavingRunning)
    return screen
  } catch let e as Problem where e.message == "draft_present" || e.message == "busy_or_draft" {
    // Allow brief SwiftUI AX settling right after switching conversations before judging draft state.
    nap(0.25)
    if let settled = try? Screen(app), settled.current == screen.current {
      if (try? settled.idle(leavingRunning: leavingRunning)) != nil {
        return settled
      }
    }
    // Never misclassify active user typing/clicking in Gemini as a stuck draft blocker.
    try require(canDrive(app), "user_interacting")
    if tryAutoClearReturnedWorkerDraft(app, recentWorkerPrompts: recentWorkerPrompts) {
      let cleaned = try Screen(app)
      try require(cleaned.current == screen.current, "context_changed")
      try cleaned.idle(leavingRunning: leavingRunning)
      return cleaned
    }
    throw e
  }
}

struct DispatchResult: Equatable {
  let conversation: String
  let actualModel: String?
}

func dispatchTurn(
  _ r: Request, _ app: AX, _ start: Screen, leavingRunning: Bool = false,
  extraModels: [String] = [],
  recentWorkerPrompts: [String] = [],
  sending: () throws -> Void
) throws
  -> DispatchResult
{
  let prompt = try need(r.prompt, "prompt_required")
  try require(canDrive(app), "user_interacting")
  let readyStart = try ensureIdleScreen(
    app, start, leavingRunning: leavingRunning, recentWorkerPrompts: recentWorkerPrompts)
  let mode = try need(r.mode, "mode_required")
  let model = normalizeModelSlug(try need(r.model, "model_required"))
  let dest = r.conversation ?? "new"
  var s = try select(
    app, dest, from: readyStart, leavingRunning: leavingRunning,
    recentWorkerPrompts: recentWorkerPrompts)
  s = try ensureIdleScreen(app, s, recentWorkerPrompts: recentWorkerPrompts)
  let existing: Set<String> = dest == "new" ? s.visibleConversationIDs() : []
  if dest == "new" {
    try require(!containsSelection(s), "existing_attachment")
    if r.expectVideo != true {
      removeMediaToolIfPresent(app)
      s = try Screen(app)
    }
    if s.mode != mode && !(r.expectVideo == true && hasActiveMediaToolComposer(in: s.pane)) {
      let id = mode == "chat" ? "chat-input-mode-ask" : "chat-input-mode-assign"
      try need(
        s.button("chat-input-mode-toggle")?.children.first { $0.id == id }, "mode_not_available"
      ).press()
      nap()
      s = try until(3, "mode_not_applied") {
        guard let after = try? Screen(app), after.current == dest, after.mode == mode else {
          return nil
        }
        return after
      }
    }
    s = try ensureIdleScreen(app, s, recentWorkerPrompts: recentWorkerPrompts)
    try require(!containsSelection(s), "existing_attachment")
    try selectModel(app, s, model, r.thinking, extraModels: extraModels)
    if r.expectVideo == true {
      try configureVideoComposer(
        app, duration: r.videoDuration, aspectRatio: r.videoAspectRatio, format: r.videoFormat)
      s = try Screen(app)
    }
    if let folder = r.folder {
      let live = try Screen(app)
      try require(
        live.current == dest && live.mode == mode && !containsSelection(live), "context_changed")
      try live.idle()
      try attach(app, live, folder)
    }
  } else {
    let p = try need(r.previous, "missing_parent")
    let prior = try until(5, "parent_not_visible") { () -> Screen? in
      guard let current = try? Screen(app), current.current == dest, try answer(current, p) != nil
      else { return nil }
      return current
    }
    let last = prior.rows.reversed().first {
      $0.walk(6).contains { $0.role == "AXHeading" && !$0.id.contains("code-widget") }
    }
    try require(last.map { matchesPrompt($0.walk(6), p) } == true, "conversation_modified")
  }
  let attachments = r.attachments ?? []
  var pastedAttachments = false
  if !attachments.isEmpty {
    let liveForAttach = try Screen(app)
    try attachLocalFiles(app, liveForAttach, paths: attachments)
    pastedAttachments = true
  }
  func validate(_ screen: Screen) throws {
    let modeMatches =
      dest != "new" || screen.mode == mode
      || (r.expectVideo == true && hasActiveMediaToolComposer(in: screen.pane))
    try require(screen.current == dest && modeMatches, "context_changed")
    let currentLabel = screen.selector?.label ?? ""
    let currentModel = modelName(currentLabel, extraModels: extraModels)
    try require(
      currentModel == model || currentLabel.lowercased().contains(model), "model_changed")
    if let f = r.folder {
      try require(hasFolder(screen, f), "folder_changed")
    } else if attachments.isEmpty {
      try require(!containsSelection(screen), "unexpected_attachment")
    }
    if !attachments.isEmpty {
      let minChips = (r.folder != nil ? 1 : 0) + attachments.count
      try require(totalAttachmentChipCount(screen) >= minChips, "attachment_missing")
    }
    try require(!canceled(r), "canceled_before_send")
  }
  s = try Screen(app)
  if !pastedAttachments {
    s = try ensureIdleScreen(app, s, recentWorkerPrompts: recentWorkerPrompts)
  } else {
    // Pasted attachments cause Gemini to show send_button even before prompt text is entered.
    try require(s.boxText.isEmpty && s.button("stop_button") == nil, "busy_or_draft")
  }
  let activeBox = try s.requireBox()
  try validate(s)
  let before = s.rows.count
  var wrotePrompt = false
  var didPressSend = false
  defer {
    if !didPressSend {
      if wrotePrompt {
        clearExactWorkerDraft(
          app, expectedPrompt: prompt,
          removeAttachment: pastedAttachments || (dest == "new" && r.folder != nil))
      } else if pastedAttachments {
        for _ in 0..<attachments.count {
          guard let cur = try? Screen(app), let preview = attachmentPreviewButtons(in: cur).first
          else { break }
          _ = removeAttachmentPreviewButton(preview)
          nap(0.2)
        }
      }
    }
  }
  try require(
    AXUIElementSetAttributeValue(activeBox, "AXValue" as CFString, prompt as CFString) == .success,
    "input_failed")
  wrotePrompt = true
  nap()
  let ready: Screen = try until(3, "cannot_verify_input") {
    guard let screen = try? Screen(app), screen.boxText == prompt,
      screen.button("send_button") != nil
    else { return nil }
    return screen
  }
  try validate(ready)
  let send = try need(ready.button("send_button"), "send_missing")
  try require(ax(send, "AXEnabled") as? Bool == true && ready.boxText == prompt, "send_not_ready")
  try require(canDrive(app), "user_interacting")
  try sending()
  didPressSend = true
  send.press()
  nap(0.35)
  let active: Screen = try until(16, "send_unconfirmed_do_not_resend") {
    guard let live = try? Screen(app), live.current != "new",
      dest == "new" ? !existing.contains(live.current) : live.current == dest,
      live.boxText.isEmpty, live.rows.count > before || live.button("stop_button") != nil,
      matchesPrompt(latest(live), prompt)
    else { return nil }
    return live
  }
  let observedModel = modelName(active.selector?.label ?? "", extraModels: extraModels)
  return DispatchResult(conversation: active.current, actualModel: observedModel)
}

struct PendingUserInput: Equatable {
  enum Kind: String, Equatable {
    case approval
    case question
  }
  let kind: Kind
  let prompt: String
  let question: String?
  let options: [String]
  let allowsCustomAnswer: Bool

  static func approval(_ prompt: String) -> PendingUserInput {
    PendingUserInput(
      kind: .approval, prompt: prompt, question: nil, options: [], allowsCustomAnswer: false)
  }

  static func question(
    _ question: String, options: [String], allowsCustomAnswer: Bool
  ) -> PendingUserInput {
    let lines = [question] + options
    return PendingUserInput(
      kind: .question,
      prompt: lines.joined(separator: "\n"),
      question: question,
      options: options,
      allowsCustomAnswer: allowsCustomAnswer
    )
  }
}

enum Inspection {
  case waiting(fingerprint: UInt64?, hasStop: Bool, pendingInput: PendingUserInput? = nil)
  case canceled(partialText: String? = nil)
  case stalledStopped(partialText: String? = nil)
  case failed(error: String, unconfirmed: Bool, partialText: String? = nil)
  case taskLimitExceeded(limit: Int)
  case complete(CollectedReply)
}

// MARK: - Interactive Question Card (bottom multiple-choice / custom-answer overlay)

struct QuestionNodeSnapshot: Equatable {
  let role: String
  let identifier: String
  let label: String
  let value: String
  let placeholder: String
  let pressable: Bool
  let index: Int
}

struct QuestionOptionInfo: Equatable {
  let index: Int
  let text: String
  let nodeIndex: Int
}

struct InteractiveQuestionCardMatch: Equatable {
  let question: String
  let options: [QuestionOptionInfo]
  let submitNodeIndex: Int
  let customInputNodeIndex: Int?
  let dismissNodeIndex: Int?

  var formattedOptions: [String] {
    options.map { "\($0.index). \($0.text)" }
  }

  var formattedPrompt: String {
    ([question] + formattedOptions).joined(separator: "\n")
  }
}

private let questionSubmitLabels: Set<String> = [
  "提交", "submit", "送信", "제출", "send answer", "发送回答", "發送回答",
]
private let questionSubmitIDs: Set<String> = [
  "tab_stop_提交", "tab_stop_Submit", "tab_stop_送信",
]
private let questionCustomInputMarkers: [String] = [
  "添加其他回答", "新增其他回答", "其他回答", "add another answer", "another answer",
  "other answer", "custom answer", "type your own", "その他の回答", "別の回答",
]
private let questionDismissLabels: Set<String> = [
  "关闭", "關閉", "close", "dismiss", "cancel", "取消", "✕", "×", "x", "xmark",
]
private let numberedOptionPrefixPattern = try! NSRegularExpression(
  pattern: #"^\s*(\d{1,2})(?:[\.\)、,:：\s]+)(.+?)\s*$"#,
  options: [.dotMatchesLineSeparators]
)

private func isQuestionSubmitButton(_ node: QuestionNodeSnapshot) -> Bool {
  guard node.role == kAXButtonRole else { return false }
  if ["send_button", "stop_button", "copy-button", "tab_stop_model_selector"].contains(node.identifier)
    || isResponseCopyButton(id: node.identifier, label: node.label)
  {
    return false
  }
  if questionSubmitIDs.contains(node.identifier) { return true }
  let normalized = normalizeGeminiActionButtonLabel(node.label)
  return !normalized.isEmpty && questionSubmitLabels.contains(normalized)
}

private func isQuestionDismissButton(_ node: QuestionNodeSnapshot) -> Bool {
  guard node.role == kAXButtonRole else { return false }
  let lowerID = node.identifier.lowercased()
  if lowerID.contains("close") || lowerID.contains("dismiss") { return true }
  let normalized = normalizeGeminiActionButtonLabel(node.label)
  return !normalized.isEmpty && questionDismissLabels.contains(normalized)
}

private func isQuestionCustomInputNode(_ node: QuestionNodeSnapshot) -> Bool {
  let combined = [node.label, node.placeholder, node.value]
    .joined(separator: " ")
    .trimmingCharacters(in: .whitespacesAndNewlines)
    .lowercased()
  if node.role == kAXTextFieldRole || node.role == kAXTextAreaRole {
    return true
  }
  if (node.role == kAXButtonRole || node.pressable),
    questionCustomInputMarkers.contains(where: { combined.contains($0) })
  {
    return true
  }
  return false
}

private func parseNumberedOptionText(_ raw: String) -> (Int, String)? {
  let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return nil }
  let range = NSRange(trimmed.startIndex..., in: trimmed)
  guard let match = numberedOptionPrefixPattern.firstMatch(in: trimmed, options: [], range: range),
    let numRange = Range(match.range(at: 1), in: trimmed),
    let bodyRange = Range(match.range(at: 2), in: trimmed),
    let number = Int(trimmed[numRange]), number >= 1, number <= 20
  else {
    return nil
  }
  let body = String(trimmed[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
  guard !body.isEmpty else { return nil }
  return (number, body)
}

func matchInteractiveQuestionCard(nodes: [QuestionNodeSnapshot]) -> InteractiveQuestionCardMatch? {
  guard !nodes.isEmpty else { return nil }
  let excludedIDs: Set<String> = [
    "copy-button", "send_button", "stop_button", "tab_stop_model_selector",
    "chat-input-mode-toggle",
  ]
  for node in nodes {
    if node.role == kAXSheetRole || node.role == kAXOutlineRole { return nil }
    if excludedIDs.contains(node.identifier)
      || node.identifier.hasPrefix("sidebar.conversation.")
      || node.identifier.hasPrefix("chat.failedTurnErr")
      || isResponseCopyButton(id: node.identifier, label: node.label)
    {
      return nil
    }
  }

  let submitNodes = nodes.filter(isQuestionSubmitButton)
  guard submitNodes.count == 1 else { return nil }
  let submitNode = submitNodes[0]

  let dismissNode = nodes.first { $0.index != submitNode.index && isQuestionDismissButton($0) }
  let customInputNode =
    nodes.first(where: {
      $0.index != submitNode.index && $0.index != dismissNode?.index
        && ($0.role == kAXTextFieldRole || $0.role == kAXTextAreaRole)
    })
    ?? nodes.first(where: {
      $0.index != submitNode.index && $0.index != dismissNode?.index
        && isQuestionCustomInputNode($0)
    })

  let reservedIndices = Set(
    [submitNode.index, dismissNode?.index, customInputNode?.index].compactMap { $0 })

  // 1. Prefer interactive option buttons/radios/rows whose text carries explicit 1..N numbering,
  // or whose immediately preceding static text is a standalone option index ("1", "2", ...).
  let interactiveRoles: Set<String> = [
    kAXButtonRole, kAXRadioButtonRole, kAXCheckBoxRole, kAXMenuItemRole,
  ]
  var options: [QuestionOptionInfo] = []
  var usedOptionNumbers: Set<Int> = []
  var optionIndices: Set<Int> = []

  func textOf(_ node: QuestionNodeSnapshot) -> String {
    let raw = !node.label.isEmpty ? node.label : node.value
    return raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  for (pos, node) in nodes.enumerated() where !reservedIndices.contains(node.index) {
    let isInteractive = interactiveRoles.contains(node.role) || node.pressable
    guard isInteractive else { continue }
    let raw = textOf(node)
    guard !raw.isEmpty else { continue }
    if let (num, body) = parseNumberedOptionText(raw), !usedOptionNumbers.contains(num) {
      usedOptionNumbers.insert(num)
      optionIndices.insert(node.index)
      options.append(QuestionOptionInfo(index: num, text: body, nodeIndex: node.index))
      continue
    }
    if pos > 0 {
      let prev = nodes[pos - 1]
      if prev.role == kAXStaticTextRole,
        let num = Int(textOf(prev)), num >= 1, num <= 20, !usedOptionNumbers.contains(num)
      {
        usedOptionNumbers.insert(num)
        optionIndices.insert(node.index)
        options.append(QuestionOptionInfo(index: num, text: raw, nodeIndex: node.index))
      }
    }
  }

  // 2. Fallback: unnumbered interactive option buttons (e.g. SwiftUI buttons between question and footer).
  if options.isEmpty {
    let candidates = nodes.filter { node in
      guard !reservedIndices.contains(node.index),
        interactiveRoles.contains(node.role),
        node.index < submitNode.index
      else { return false }
      let raw = textOf(node)
      guard raw.count >= 2, raw.count <= 400 else { return false }
      let lower = raw.lowercased()
      return !questionCustomInputMarkers.contains(where: { lower.contains($0) })
        && !questionDismissLabels.contains(normalizeGeminiActionButtonLabel(raw))
        && !questionSubmitLabels.contains(normalizeGeminiActionButtonLabel(raw))
    }
    if candidates.count >= 2 {
      for (offset, candidate) in candidates.enumerated() {
        optionIndices.insert(candidate.index)
        options.append(
          QuestionOptionInfo(index: offset + 1, text: textOf(candidate), nodeIndex: candidate.index))
      }
    }
  }

  // 3. Fallback for static numbered text rows (e.g. AXStaticText("1") + AXStaticText("Option A"))
  // when SwiftUI exposes rows as static text inside clickable groups without AXPress on the text itself.
  if options.isEmpty {
    var idx = 0
    while idx < nodes.count {
      let node = nodes[idx]
      guard !reservedIndices.contains(node.index), node.index < submitNode.index else {
        idx += 1
        continue
      }
      if node.role == kAXStaticTextRole {
        let raw = textOf(node)
        if let num = Int(raw), num >= 1, num <= 20, idx + 1 < nodes.count,
          !usedOptionNumbers.contains(num)
        {
          let next = nodes[idx + 1]
          let body = textOf(next)
          if !reservedIndices.contains(next.index),
            next.role == kAXStaticTextRole || interactiveRoles.contains(next.role),
            body.count >= 2,
            !questionCustomInputMarkers.contains(where: { body.lowercased().contains($0) })
          {
            usedOptionNumbers.insert(num)
            optionIndices.insert(next.index)
            options.append(QuestionOptionInfo(index: num, text: body, nodeIndex: next.index))
            idx += 2
            continue
          }
        } else if let (num, body) = parseNumberedOptionText(raw), !usedOptionNumbers.contains(num) {
          usedOptionNumbers.insert(num)
          optionIndices.insert(node.index)
          options.append(QuestionOptionInfo(index: num, text: body, nodeIndex: node.index))
        }
      }
      idx += 1
    }
  }

  options.sort { $0.index < $1.index }
  guard !options.isEmpty || customInputNode != nil else { return nil }

  // Extract question prompt from text nodes preceding the first option / footer.
  let firstOptionIdx = options.map(\.nodeIndex).min() ?? customInputNode?.index ?? submitNode.index
  let optionTextSet = Set(options.map(\.text))
  let ignoredHeaders: Set<String> = [
    "正在等待输入", "正在等待輸入", "waiting for input", "需要输入内容", "需要輸入內容",
    "input required", "needs input",
  ]
  var questionLines: [String] = []
  for node in nodes where node.index < firstOptionIdx {
    guard node.role == kAXHeadingRole || node.role == kAXStaticTextRole else { continue }
    let raw = (!node.value.isEmpty ? node.value : node.label)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard raw.count >= 3, raw.count <= 800 else { continue }
    let lower = raw.lowercased()
    if ignoredHeaders.contains(lower) || optionTextSet.contains(raw) || Int(raw) != nil
      || questionCustomInputMarkers.contains(where: { lower.contains($0) })
      || questionSubmitLabels.contains(normalizeGeminiActionButtonLabel(raw))
      || isKeyboardShortcutHintText(raw)
    {
      continue
    }
    if questionLines.last != raw && !questionLines.contains(raw) {
      questionLines.append(raw)
    }
  }
  let questionText: String
  if !questionLines.isEmpty {
    let joined = questionLines.prefix(3).joined(separator: "\n")
    questionText = joined.count > 600 ? String(joined.prefix(600)) + "…" : joined
  } else {
    questionText = "Gemini needs your input"
  }

  return InteractiveQuestionCardMatch(
    question: questionText,
    options: options,
    submitNodeIndex: submitNode.index,
    customInputNodeIndex: customInputNode?.index,
    dismissNodeIndex: dismissNode?.index
  )
}

struct LiveQuestionOption {
  let index: Int
  let text: String
  let element: AX
}

struct LiveInteractiveQuestionCard {
  let root: AX
  let match: InteractiveQuestionCardMatch
  let options: [LiveQuestionOption]
  let submitButton: AX
  let customInputElement: AX?
  let dismissButton: AX?
}

private func axElementSupportsPress(_ element: AX) -> Bool {
  var actionsRef: CFArray?
  guard AXUIElementCopyActionNames(element, &actionsRef) == .success,
    let actions = actionsRef as? [String]
  else { return false }
  return actions.contains(kAXPressAction)
}

private func collectQuestionSubtree(from root: AX, maxDepth: Int = 6, limit: Int = 120) -> [AX]? {
  var collected: [AX] = []
  var stack: [(AX, Int)] = [(root, 0)]
  while let (current, depth) = stack.popLast() {
    collected.append(current)
    if collected.count > limit { return nil }
    let role = current.role
    if role == kAXOutlineRole || role == kAXSheetRole { return nil }
    guard depth < maxDepth else { continue }
    // Keep buttons as leaf nodes because we aggregate child text into their snapshot label.
    if role == kAXButtonRole || role == kAXRadioButtonRole || role == kAXCheckBoxRole { continue }
    let kids = current.children
    guard !kids.isEmpty else { continue }
    for child in kids.prefix(40).reversed() {
      stack.append((child, depth + 1))
    }
  }
  return collected
}

private func questionSnapshot(_ element: AX, index: Int) -> QuestionNodeSnapshot {
  let role = element.role
  var label = element.label
  if label.isEmpty && (role == kAXButtonRole || role == kAXRadioButtonRole || role == kAXCheckBoxRole) {
    let texts = collectAXButtonTexts(from: element.children)
    if !texts.isEmpty {
      label = texts.joined(separator: " ")
    }
  }
  let value = element.text
  let placeholder = (ax(element, kAXPlaceholderValueAttribute) as? String) ?? ""
  let pressable =
    (role == kAXGroupRole || role == kAXRowRole || role == kAXCellRole)
    ? axElementSupportsPress(element) : false
  return QuestionNodeSnapshot(
    role: role,
    identifier: element.id,
    label: label,
    value: value,
    placeholder: placeholder,
    pressable: pressable,
    index: index
  )
}

private func buildLiveQuestionCard(from root: AX) -> LiveInteractiveQuestionCard? {
  guard let rawNodes = collectQuestionSubtree(from: root) else { return nil }
  let snapshots = rawNodes.enumerated().map { questionSnapshot($0.element, index: $0.offset) }
  guard let match = matchInteractiveQuestionCard(nodes: snapshots) else { return nil }
  let liveOptions = match.options.map { opt in
    LiveQuestionOption(index: opt.index, text: opt.text, element: rawNodes[opt.nodeIndex])
  }
  return LiveInteractiveQuestionCard(
    root: root,
    match: match,
    options: liveOptions,
    submitButton: rawNodes[match.submitNodeIndex],
    customInputElement: match.customInputNodeIndex.map { rawNodes[$0] },
    dismissButton: match.dismissNodeIndex.map { rawNodes[$0] }
  )
}

func findInteractiveQuestionCard(in pane: AX) -> LiveInteractiveQuestionCard? {
  // Inspect direct non-conversation children of the right pane first (bottom overlay card),
  // then descend one level into non-scroll wrapper groups if needed.
  for child in pane.children.reversed() {
    let role = child.role
    if role == kAXOutlineRole || role == kAXSheetRole { continue }
    if role == kAXScrollAreaRole {
      // Skip the main conversation history scroll area (contains AXRows).
      let hasConversationRows =
        child.children.first?.children.prefix(3).contains(where: { $0.role == kAXRowRole }) == true
      if hasConversationRows { continue }
    }
    if let card = buildLiveQuestionCard(from: child) {
      return card
    }
    if role == kAXGroupRole {
      for grand in child.children.reversed() where grand.role == kAXGroupRole || grand.role == kAXScrollAreaRole {
        if let card = buildLiveQuestionCard(from: grand) {
          return card
        }
      }
    }
  }
  return nil
}

struct AnswerQuestionReport: Encodable {
  let ok: Bool
  let job_id: String
  let conversation_id: String
  let action: String
  let question: String
  let choice: Int?
  let choice_text: String?
  let submitted_text: String?
  let dismissed: Bool
  let next_question: String?
  let next_options: [String]?
}

private func findTextInputInQuestionCard(_ cardRoot: AX) -> AX? {
  guard let nodes = collectQuestionSubtree(from: cardRoot) else { return nil }
  return nodes.first(where: { $0.role == kAXTextFieldRole || $0.role == kAXTextAreaRole })
}

func answerInteractiveQuestionCard(
  _ app: AX,
  jobID: String,
  cid: String,
  choice: Int? = nil,
  text: String? = nil,
  dismiss: Bool = false,
  expectedQuestionHash: String? = nil,
  managedRunningConversations: Set<String> = []
) throws -> AnswerQuestionReport {
  let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
  let actionCount = (dismiss ? 1 : 0) + (choice != nil ? 1 : 0) + (trimmedText?.isEmpty == false ? 1 : 0)
  try require(actionCount == 1, "Provide exactly one of choice, text, or dismiss=true.")
  try require(canDrive(app), "user_interacting")

  let start = try Screen(app)
  let original = start.current
  let leavingRunning =
    start.button("stop_button") != nil && managedRunningConversations.contains(start.current)
  let live = try select(app, cid, from: start, leavingRunning: leavingRunning)
  defer { restore(app, cid, original) }
  try require(live.current == cid, "conversation_changed")

  guard let card = findInteractiveQuestionCard(in: live.pane) else {
    throw Problem("no_pending_question_card")
  }
  let originalQuestion = card.match.question
  try require(
    ObservationAnchor.matches(expected: expectedQuestionHash, actualText: originalQuestion),
    "question_anchor_mismatch")
  var selectedChoiceText: String? = nil
  let actionName: String

  if dismiss {
    actionName = "dismiss"
    guard let closeBtn = card.dismissButton else {
      throw Problem("question_dismiss_button_missing")
    }
    closeBtn.press(1.2)
  } else if let choice {
    actionName = "choice"
    guard let opt = card.options.first(where: { $0.index == choice }) else {
      throw Problem("question_choice_out_of_range")
    }
    selectedChoiceText = opt.text
    opt.element.press(1.2)
    nap(0.25)
    // If clicking the option did not auto-submit, press the enabled Submit button with Observation Anchoring.
    if let refreshedScreen = try? Screen(app), refreshedScreen.current == cid,
      let afterClick = findInteractiveQuestionCard(in: refreshedScreen.pane),
      afterClick.match.question == originalQuestion
    {
      let _: Bool = try until(2.5, "question_submit_not_enabled") {
        guard let curScreen = try? Screen(app), curScreen.current == cid else { return nil }
        guard let cur = findInteractiveQuestionCard(in: curScreen.pane) else {
          return true
        }
        if cur.match.question != originalQuestion {
          return true
        }
        return (ax(cur.submitButton, kAXEnabledAttribute) as? Bool) == true ? true : nil
      }
      // Strict Observation Anchor before pressing Submit: NEVER press if conversation or question drifted.
      if let preSubmitScreen = try? Screen(app), preSubmitScreen.current == cid,
        let stillOpen = findInteractiveQuestionCard(in: preSubmitScreen.pane),
        stillOpen.match.question == originalQuestion,
        (ax(stillOpen.submitButton, kAXEnabledAttribute) as? Bool) == true
      {
        stillOpen.submitButton.press(1.5)
      }
    }
  } else if let answerText = trimmedText, !answerText.isEmpty {
    actionName = "text"
    var inputEl: AX? = nil
    if let direct = card.customInputElement,
      direct.role == kAXTextFieldRole || direct.role == kAXTextAreaRole
    {
      inputEl = direct
    } else if let trigger = card.customInputElement {
      trigger.press(1.2)
      nap(0.2)
      inputEl = try until(2.5, "question_custom_input_not_found") {
        guard let curScreen = try? Screen(app), curScreen.current == cid,
          let cur = findInteractiveQuestionCard(in: curScreen.pane),
          cur.match.question == originalQuestion
        else { return nil }
        return findTextInputInQuestionCard(cur.root)
      }
    } else {
      inputEl = findTextInputInQuestionCard(card.root)
    }
    guard let field = inputEl else {
      throw Problem("question_custom_input_not_found")
    }
    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    nap(0.1)
    var wrote = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, answerText as CFString) == .success
    if !wrote || field.text != answerText {
      field.press(0.8)
      nap(0.12)
      _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      wrote = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, answerText as CFString) == .success
    }
    try require(wrote && field.text == answerText, "question_input_failed")
    nap(0.15)
    let submitBtn: AX = try until(2.5, "question_submit_not_enabled") {
      guard let curScreen = try? Screen(app), curScreen.current == cid,
        let cur = findInteractiveQuestionCard(in: curScreen.pane),
        cur.match.question == originalQuestion
      else { return nil }
      return (ax(cur.submitButton, kAXEnabledAttribute) as? Bool) == true ? cur.submitButton : nil
    }
    // Strict Observation Anchor before Submit: re-verify conversation and question identity.
    guard let preScreen = try? Screen(app), preScreen.current == cid,
      let preCard = findInteractiveQuestionCard(in: preScreen.pane),
      preCard.match.question == originalQuestion
    else {
      throw Problem("observation_anchor_mismatch")
    }
    submitBtn.press(1.5)
  } else {
    throw Problem("Provide exactly one of choice, text, or dismiss=true.")
  }

  // Wait for the question card to dismiss or advance to the next question in a multi-step wizard.
  var nextQuestion: String? = nil
  var nextOptions: [String]? = nil
  let dismissed: Bool =
    (try? until(4.0, "question_submit_unconfirmed") {
      guard let curScreen = try? Screen(app), curScreen.current == cid else { return nil as Bool? }
      guard let remaining = findInteractiveQuestionCard(in: curScreen.pane) else {
        return true
      }
      if remaining.match.question != originalQuestion {
        nextQuestion = remaining.match.question
        nextOptions = remaining.match.formattedOptions
        return true
      }
      return nil as Bool?
    }) ?? false
  try require(dismissed, "question_submit_unconfirmed")

  return AnswerQuestionReport(
    ok: true,
    job_id: jobID,
    conversation_id: cid,
    action: actionName,
    question: originalQuestion,
    choice: choice,
    choice_text: selectedChoiceText,
    submitted_text: trimmedText,
    dismissed: nextQuestion == nil,
    next_question: nextQuestion,
    next_options: nextOptions
  )
}

private func extractApprovalPromptTitle(from nodes: [AnswerNode], beforeIndex anchorIdx: Int) -> String {
  let titleSearchLow = max(0, anchorIdx - 18)
  let ignoredTailTexts: Set<String> = [
    "了解详情", "瞭解詳情", "learn more", "开源许可", "開源許可", "open source licenses",
    "查看权限", "查看權限", "view permissions", "manage permissions",
    "正在等待输入", "正在等待輸入", "waiting for input",
  ]
  var candidates: [String] = []
  for idx in titleSearchLow..<anchorIdx {
    let n = nodes[idx]
    guard n.role == "AXHeading" || n.role == "AXStaticText" else { continue }
    let raw = (!n.text.isEmpty ? n.text : n.label).trimmingCharacters(in: .whitespacesAndNewlines)
    guard raw.count >= 2, raw.count <= 220 else { continue }
    let lower = raw.lowercased()
    let normalizedAction = normalizeGeminiActionButtonLabel(raw)
    if allowButtonLabels.contains(normalizedAction)
      || alwaysAllowButtonLabels.contains(normalizedAction)
      || pairedConfirmButtonLabels.contains(normalizedAction)
      || negativeButtonLabels.contains(normalizedAction)
      || ignoredTailTexts.contains(lower)
      || isKeyboardShortcutHintText(raw)
    {
      continue
    }
    if commandTitles.contains(raw) {
      return raw
    }
    candidates.append(raw)
  }
  if let question = candidates.last(where: {
    $0.contains("？") || $0.contains("?") || $0.contains("权限") || $0.contains("權限")
      || $0.contains("连接至") || $0.contains("連接至")
      || $0.lowercased().contains("allow ") || $0.lowercased().contains("grant ")
      || $0.lowercased().contains("permission") || $0.lowercased().contains("download")
      || $0.lowercased().contains("connect to ")
  }) {
    return question.count > 160 ? String(question.prefix(160)) + "…" : question
  }
  if let heading = candidates.last(where: { $0.count >= 4 && $0.count <= 120 }) {
    return heading
  }
  return "Gemini approval required"
}

private func isNonChromeInlineActionButton(_ node: AnswerNode) -> Bool {
  guard node.role == "AXButton" else { return false }
  if isResponseCopyButton(id: node.id, label: node.label)
    || node.id == "stop_button"
    || node.id == "send_button"
    || node.id == "tab_stop_model_selector"
    || node.id.hasPrefix("sidebar.")
    || node.id.contains("code-widget-copy-button")
  {
    return false
  }
  let trimmed = node.label.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty, trimmed.count <= 48 else { return false }
  let lower = trimmed.lowercased()
  let ignoredChrome: Set<String> = [
    "了解详情", "瞭解詳情", "learn more", "开源许可", "開源許可", "open source licenses",
    "查看权限", "查看權限", "view permissions", "manage permissions",
  ]
  return !ignoredChrome.contains(lower)
}

/// Detect a pending inline Gemini approval/permission/extension card (e.g., "Run command",
/// folder/app access consent, Python package download consent, desktop extension "Continue",
/// or "Allow once / Always allow" tool permission cards) inside turn tail nodes.
func detectPendingApprovalCard(in nodes: [AnswerNode]) -> String? {
  if let allowIdx = nodes.lastIndex(where: {
    isGeminiApprovalPositiveButton(role: $0.role, identifier: $0.id, label: $0.label)
  }) {
    // Never treat a turn that already emitted a completed response copy button after the button as pending.
    if !nodes[allowIdx...].contains(where: { isResponseCopyButton(id: $0.id, label: $0.label) }) {
      let allowNode = nodes[allowIdx]
      let low = max(0, allowIdx - 14)
      let high = min(nodes.count - 1, allowIdx + 14)
      let hasNearbyNegative = (low...high).contains { idx in
        idx != allowIdx
          && isGeminiNegativeButton(
            role: nodes[idx].role, identifier: nodes[idx].id, label: nodes[idx].label)
      }
      // Strong allow button IDs (tab_stop_允许/Allow/始终允许) may match alone;
      // paired confirm buttons (继续/Continue/Connect) require a nearby negative button.
      if hasNearbyNegative || isGeminiStrongAllowID(allowNode.id) {
        return extractApprovalPromptTitle(from: nodes, beforeIndex: allowIdx)
      }
    }
  }

  // Read-only fallback for future unrecognized inline consent cards that display
  // "正在等待输入 / Waiting for input" immediately after 2+ inline action buttons.
  let waitingMarkers: Set<String> = ["正在等待输入", "正在等待輸入", "waiting for input"]
  if let waitingIdx = nodes.lastIndex(where: { n in
    guard n.role == "AXStaticText" || n.role == "AXHeading" else { return false }
    let raw = (!n.text.isEmpty ? n.text : n.label).trimmingCharacters(in: .whitespacesAndNewlines)
    return waitingMarkers.contains(raw.lowercased())
  }) {
    if !nodes[waitingIdx...].contains(where: { isResponseCopyButton(id: $0.id, label: $0.label) }) {
      let searchLow = max(0, waitingIdx - 14)
      let nearbyActionButtons = (searchLow..<waitingIdx).filter {
        isNonChromeInlineActionButton(nodes[$0])
      }
      if nearbyActionButtons.count >= 2, let firstButtonIdx = nearbyActionButtons.first {
        return extractApprovalPromptTitle(from: nodes, beforeIndex: firstButtonIdx)
      }
    }
  }

  return nil
}

func normalizeProgressFragment(_ raw: String) -> String {
  let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return "" }
  // Ignore pure short ticking timers so a local clock cannot mask a stalled backend.
  if trimmed.count <= 40,
    trimmed.range(
      of: #"^(?:已思考|思考了|耗时|用时|Thinking(?: for)?|Elapsed|Running(?: for)?|Updated:?|更新时间：?)\s*\d+\s*(?:(?:秒|分钟|小时)(?:前)?$|(?:s|sec|secs|m|min|mins|h|hr|hrs)\b.*$)"#,
      options: [.regularExpression, .caseInsensitive]
    ) != nil
  {
    return ""
  }
  return trimmed
}

func computeProgressFingerprint(totalRows: Int, tailNodes: [AnswerNode]) -> UInt64 {
  var hash: UInt64 = 14695981039346656037
  func mix(_ s: String) {
    for b in s.utf8 {
      hash ^= UInt64(b)
      hash = hash &* 1099511628211
    }
    hash ^= 0x1F
    hash = hash &* 1099511628211
  }
  mix("rows:\(totalRows)")
  for node in tailNodes {
    let label = normalizeProgressFragment(node.label)
    let text = normalizeProgressFragment(node.text)
    mix(node.role)
    mix(node.id)
    mix(label)
    mix(text)
  }
  return hash
}

func shouldStopForStall(idleSeconds: Double, timeoutSeconds: Double, progressed: Bool) -> Bool {
  !progressed && idleSeconds >= max(30, timeoutSeconds)
}

private let taskLimitLabeledNumberPattern = try! NSRegularExpression(
  pattern: #"(?:上限|limit|max(?:imum)?|최대|最大)\s*[：:(\s]*(\d{1,3})"#,
  options: [.caseInsensitive]
)
private let taskLimitUnitNumberPattern = try! NSRegularExpression(
  pattern: #"(\d{1,3})\s*(?:个|個|件|개|tasks?)"#,
  options: [.caseInsensitive]
)

/// Detect Gemini's short refusal message when the official concurrent task limit (typically 15)
/// is exceeded, e.g. "当前正在运行的任务过多（上限：15 个）。请等待部分任务完成后再启动新任务。".
/// Returns the parsed numeric cap (defaulting to `Preferences.maxRunningRange.upperBound`) when matched,
/// or `nil` for normal assistant replies.
func parseGeminiTaskLimitReply(_ text: String) -> Int? {
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty, trimmed.count <= 240 else { return nil }
  guard !trimmed.contains("```"),
    !trimmed.hasPrefix("#"),
    !trimmed.hasPrefix("- "),
    !trimmed.hasPrefix("* "),
    trimmed.components(separatedBy: .newlines).count <= 2
  else { return nil }
  let lower = trimmed.lowercased()
  let markers: [String] = [
    "当前正在运行的任务过多",
    "當前正在運行的任務過多",
    "目前正在執行的任務過多",
    "目前正在執行的工作過多",
    "正在运行的任务过多",
    "正在運行的任務過多",
    "正在執行的工作過多",
    "超出任务数量上限",
    "超出任務數量上限",
    "超出工作數量上限",
    "too many tasks are currently running",
    "too many running tasks",
    "maximum number of running tasks",
    "task limit reached",
    "task limit exceeded",
    "現在実行中のタスクが多すぎます",
    "実行中のタスクが多すぎます",
    "タスク数の上限",
    "현재 실행 중인 작업이 너무 많습니다",
    "실행 중인 작업이 너무 많습니다",
  ]
  let matched =
    markers.contains { lower.contains($0) }
    || (lower.contains("too many tasks")
      && (lower.contains("limit") || lower.contains("wait for") || lower.contains("wait until")))
  guard matched else { return nil }

  let ns = trimmed as NSString
  let fullRange = NSRange(location: 0, length: ns.length)
  for regex in [taskLimitLabeledNumberPattern, taskLimitUnitNumberPattern] {
    if let hit = regex.firstMatch(in: trimmed, range: fullRange),
      hit.numberOfRanges >= 2
    {
      let rawNum = ns.substring(with: hit.range(at: 1))
      if let n = Int(rawNum), (1...50).contains(n) {
        return n
      }
    }
  }
  return Preferences.maxRunningRange.upperBound
}

/// Detect Gemini's short refusal/banner message indicating account or model quota exhaustion
/// (e.g. "你已达到当前用量上限", "You've reached your usage limit. Resets at ...").
/// Returns a concise single-line summary when matched, or `nil` for normal assistant replies.
func parseGeminiQuotaExhaustedReply(_ text: String) -> String? {
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty, trimmed.count <= 320 else { return nil }
  guard !trimmed.contains("```"),
    !trimmed.hasPrefix("#"),
    !trimmed.hasPrefix("- "),
    !trimmed.hasPrefix("* "),
    trimmed.components(separatedBy: .newlines).count <= 3
  else { return nil }
  let lower = trimmed.lowercased()
  let markers: [String] = [
    "已达到当前用量上限",
    "已达到用量上限",
    "已达到当前用量限额",
    "已达到用量限额",
    "已达到方案的用量限额",
    "已达到配额上限",
    "已达到额度上限",
    "用量已达上限",
    "额度已用完",
    "配额已用完",
    "已用完当前额度",
    "已用完当前用量",
    "已達到目前用量上限",
    "已達到用量上限",
    "已達到用量限額",
    "用量已達上限",
    "額度已用完",
    "配額已用完",
    "you've reached your usage limit",
    "you have reached your usage limit",
    "reached your usage limit",
    "usage limit reached",
    "you've reached your limit",
    "you have reached your limit",
    "daily limit reached",
    "quota exceeded",
    "out of quota",
    "exceeded your current quota",
    "rate limit exceeded",
    "利用上限に達しました",
    "使用量の上限に達しました",
    "사용 한도에 도달",
    "할당량을 초과",
  ]
  let matched =
    markers.contains { lower.contains($0) }
    || ((lower.contains("已达到") || lower.contains("已達到") || lower.contains("超出"))
      && (lower.contains("用量上限") || lower.contains("用量限额") || lower.contains("用量限額")
        || lower.contains("额度上限") || lower.contains("配额上限")))
    || (lower.contains("limit")
      && (lower.contains("resets at") || lower.contains("resets in") || lower.contains("try again at"))
      && (lower.contains("usage") || lower.contains("quota") || lower.contains("reached")))
  guard matched else { return nil }
  let singleLine =
    trimmed
    .components(separatedBy: .newlines)
    .map { $0.trimmingCharacters(in: .whitespaces) }
    .filter { !$0.isEmpty }
    .joined(separator: " ")
  return singleLine.count > 160 ? String(singleLine.prefix(160)) + "…" : singleLine
}

/// Inspect visible composer and overlay texts for a Gemini quota-exhausted banner.
func detectQuotaExhaustedBanner(in screen: Screen) -> String? {
  var candidates: [AX] = screen.controls
  for child in screen.pane.children {
    if child.role == "AXScrollArea" { continue }
    candidates.append(contentsOf: child.walk(6, limit: 80))
  }
  for node in candidates where node.role == "AXStaticText" || node.role == "AXHeading" {
    let raw = !node.text.isEmpty ? node.text : node.label
    if let summary = parseGeminiQuotaExhaustedReply(raw) {
      return summary
    }
  }
  return nil
}

func isGeminiServerErrorReply(_ text: String) -> Bool {
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty, trimmed.count <= 120 else { return false }
  let normalized = trimmed.lowercased()
  let exact: Set<String> = [
    "出了点问题。请稍后重试。",
    "出了点问题，请稍后重试。",
    "出了点问题。",
    "出了點問題。請稍後重試。",
    "出了點問題，請稍後重試。",
    "出了點問題。",
    "发生错误。请稍后重试。",
    "发生错误，请稍后重试。",
    "發生錯誤。請稍後重試。",
    "something went wrong. please try again later.",
    "something went wrong. please try again.",
    "something went wrong.",
    "an error occurred. please try again later.",
    "an error occurred. please try again.",
  ]
  return exact.contains(normalized)
}

/// Detect Gemini's fatal session-ended error card (e.g., "出了点问题 / 会话异常结束。请重试，可从之前的消息重新开始对话。" + "返回 / 重试")
/// which has neither a `chat.failedTurnErr` identifier nor a `copy-button` nor a `stop_button`.
func isGeminiSessionEndedCard(nodes: [AnswerNode]) -> Bool {
  if nodes.contains(where: { isResponseCopyButton(id: $0.id, label: $0.label) }) {
    return false
  }
  if detectPendingApprovalCard(in: nodes) != nil {
    return false
  }

  let exactTitles: Set<String> = [
    "出了点问题", "出了点问题。",
    "出了點問題", "出了點問題。",
    "something went wrong", "something went wrong.",
    "发生错误", "发生错误。",
    "發生錯誤", "發生錯誤。",
    "an error occurred", "an error occurred.",
    "問題が発生しました", "問題が発生しました。",
  ]
  let bodyMarkers: [String] = [
    "会话异常结束",
    "會話異常結束",
    "从之前的消息重新开始对话",
    "從之前的訊息重新開始對話",
    "session ended unexpectedly",
    "conversation ended unexpectedly",
    "ended unexpectedly",
    "restart the conversation",
    "start the conversation again",
    "resume from the previous message",
    "セッションが予期せず終了",
  ]
  let retryLabels: Set<String> = [
    "重试", "重試", "retry", "try again", "再試行",
  ]
  let backLabels: Set<String> = [
    "返回", "back", "go back", "戻る",
  ]

  var hasExactTitle = false
  var hasBodyMarker = false
  var hasRetryButton = false
  var hasBackButton = false

  for node in nodes {
    let rawTexts = [node.label, node.text]
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    let lowerID = node.id.lowercased()

    if node.role == "AXButton" {
      if rawTexts.contains(where: { retryLabels.contains($0.lowercased()) })
        || lowerID.contains("retry") || lowerID.contains("重试") || lowerID.contains("重試")
      {
        hasRetryButton = true
      }
      if rawTexts.contains(where: { backLabels.contains($0.lowercased()) })
        || lowerID.hasSuffix("_back") || lowerID.contains("返回")
      {
        hasBackButton = true
      }
      continue
    }

    for raw in rawTexts {
      let lower = raw.lowercased()
      if raw.count <= 60 && exactTitles.contains(lower) {
        hasExactTitle = true
      } else if raw.count <= 220 {
        let firstLine =
          raw.split(whereSeparator: \.isNewline).first
          .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
        if exactTitles.contains(firstLine) {
          hasExactTitle = true
        }
      }
      if raw.count <= 260 && bodyMarkers.contains(where: { lower.contains($0) }) {
        hasBodyMarker = true
      }
    }
  }

  return (hasExactTitle && hasBodyMarker)
    || (hasExactTitle && hasRetryButton)
    || (hasBodyMarker && hasRetryButton)
    || (hasRetryButton && hasBackButton && (hasExactTitle || hasBodyMarker))
}

private func paneOverlayAnswerNodes(_ s: Screen) -> [AnswerNode] {
  var result: [AnswerNode] = []
  for child in s.pane.children {
    if let composer = s.composer, CFEqual(child, composer) {
      continue
    }
    if child.role == "AXScrollArea" || child.role == "AXOutline" {
      continue
    }
    for n in child.walk(8, limit: 160) {
      result.append(makeAnswerNode(n))
    }
  }
  return result
}

func normalizeDraftComparisonText(_ raw: String) -> String {
  raw
    .replacingOccurrences(of: "\u{fffc}", with: "")
    .replacingOccurrences(of: "\r\n", with: "\n")
    .replacingOccurrences(of: "\r", with: "\n")
    .split(separator: "\n", omittingEmptySubsequences: false)
    .map { line -> String in
      var trimmed = Substring(line)
      while let last = trimmed.last, last == " " || last == "\t" {
        trimmed = trimmed.dropLast()
      }
      return String(trimmed)
    }
    .joined(separator: "\n")
    .trimmingCharacters(in: .whitespacesAndNewlines)
}

func shouldAutoClearReturnedDraft(composerText: String, jobPrompt: String) -> Bool {
  let draft = normalizeDraftComparisonText(composerText)
  let expected = normalizeDraftComparisonText(jobPrompt)
  return !draft.isEmpty && draft == expected
}

func findMatchingWorkerDraftPrompt(composerText: String, recentWorkerPrompts: [String]) -> String? {
  let draft = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !draft.isEmpty else { return nil }
  return recentWorkerPrompts.first {
    shouldAutoClearReturnedDraft(composerText: draft, jobPrompt: $0)
  }
}

@discardableResult
func clearExactWorkerDraft(
  _ app: AX, expectedPrompt: String, removeAttachment: Bool
) -> Bool {
  guard let live = try? Screen(app), let box = live.box else { return false }
  let existingDraft = ax(box, "AXValue") as? String ?? ""
  guard shouldAutoClearReturnedDraft(composerText: existingDraft, jobPrompt: expectedPrompt) else {
    return false
  }
  guard AXUIElementSetAttributeValue(box, "AXValue" as CFString, "" as CFString) == .success
  else {
    return false
  }
  let cleared: Bool =
    (try? until(2, "draft_clear_failed") {
      guard let cur = try? Screen(app), cur.boxText.isEmpty else {
        return nil as Bool?
      }
      return true
    }) ?? false
  guard cleared else { return false }
  if removeAttachment, let cur = try? Screen(app), containsSelection(cur) {
    for _ in 0..<8 {
      guard let liveCur = try? Screen(app), containsSelection(liveCur) else { break }
      if let preview = attachmentPreviewButtons(in: liveCur).first {
        _ = removeAttachmentPreviewButton(preview)
        nap(0.2)
      } else if let remove = liveCur.controls.first(where: { isRemoveSelectionLabel($0.label) }) {
        remove.press(0.35)
        nap(0.2)
      } else {
        break
      }
    }
    _ = try? until(3, "attachment_remove_failed") {
      guard let clean = try? Screen(app), !containsSelection(clean) else {
        return nil as Bool?
      }
      return true
    }
  }
  return true
}

@discardableResult
func tryAutoClearReturnedWorkerDraft(_ app: AX, recentWorkerPrompts: [String]) -> Bool {
  guard !recentWorkerPrompts.isEmpty, canDrive(app), let live = try? Screen(app), let box = live.box
  else {
    return false
  }
  let existingDraft = ax(box, "AXValue") as? String ?? ""
  guard
    let matched = findMatchingWorkerDraftPrompt(
      composerText: existingDraft, recentWorkerPrompts: recentWorkerPrompts)
  else {
    return false
  }
  let cleared = clearExactWorkerDraft(
    app, expectedPrompt: matched, removeAttachment: live.current == "new")
  if cleared {
    log(
      "检测到 Gemini 退回的 Worker 自身草稿（len=\(existingDraft.count)），已自动清理并恢复调度。"
    )
  }
  return cleared
}

struct ClearReport: Encodable {
  var unminimized = false
  var recoveredWindow = false
  var recoveredSelection = false
  var closedMenus = 0
  var clearedDraft = false
  var removedAttachments = 0
  var current = ""
}

// Clear only user-authorized unsent composer state; never press send or auto-approve system sheets.
func clearComposer(
  _ app: AX,
  expectedDraftHash: String? = nil,
  requirePhysicalConfirm: Bool = false,
  recentWorkerPrompts: [String] = []
) throws -> ClearReport {
  var report = ClearReport()
  let windows = geminiMainWindows(app)
  try require(windows.count == 1, "need_one_gemini_window")
  let w = windows[0]
  try require(
    w.id != "open-panel" && !w.children.contains { $0.role == "AXSheet" },
    "sheet_requires_manual_action")
  if (ax(w, "AXMinimized") as? Bool) == true {
    try require(
      AXUIElementSetAttributeValue(w, "AXMinimized" as CFString, kCFBooleanFalse) == .success,
      "unminimize_failed")
    let _: Bool = try until(3, "unminimize_failed") {
      let ws = geminiMainWindows(app)
      guard ws.count == 1,
        (ax(ws[0], "AXMinimized") as? Bool) != true
      else { return nil }
      return true
    }
    report.unminimized = true
  }
  var s: Screen
  do {
    s = try Screen(app)
  } catch let e as Problem where isAutoRecoverableWindowError(e.message) {
    // Explicit user-authorized clear_blocker may resolve sidebar/window blockers
    // (such as ambiguous_selection, collapsed sidebar, or mini mode) before clearing composer state.
    // Respect v4.0.0 observation anchoring and physical confirmation gate when armed.
    let allowOverride = !requirePhysicalConfirm && (expectedDraftHash?.isEmpty ?? true)
    let recovered = tryAutoRecoverGeminiWindowState(
      app,
      reason: e.message,
      recentWorkerPrompts: recentWorkerPrompts,
      allowComposerDraftOverride: allowOverride
    )
    guard recovered else { throw e }
    if e.message == "ambiguous_selection" {
      report.recoveredSelection = true
    } else {
      report.recoveredWindow = true
    }
    s = try Screen(app)
  }
  report.current = s.current
  for menu in s.controls where menu.role == "AXMenu" || menu.role == "AXPopover" {
    AXUIElementPerformAction(menu, "AXCancel" as CFString)
    report.closedMenus += 1
  }
  for child in s.window.children where child.role == "AXMenu" || child.role == "AXPopover" {
    AXUIElementPerformAction(child, "AXCancel" as CFString)
    report.closedMenus += 1
  }
  if let selector = s.selector, !selector.children.isEmpty {
    AXUIElementPerformAction(selector, "AXCancel" as CFString)
    for pop in selector.children where pop.role == "AXPopover" || pop.role == "AXMenu" {
      AXUIElementPerformAction(pop, "AXCancel" as CFString)
    }
    report.closedMenus += 1
  }
  if report.closedMenus > 0 {
    nap(0.25)
    s = try Screen(app)
  }
  if let activeBox = s.box {
    let existingText = ax(activeBox, "AXValue") as? String ?? ""
    if !existingText.isEmpty {
      // NOCA Observation Anchoring: if caller supplied expected_draft_sha256, refuse if draft changed.
      try require(
        ObservationAnchor.matches(expected: expectedDraftHash, actualText: existingText),
        "draft_anchor_mismatch")
      let isReturnedWorkerDraft = recentWorkerPrompts.contains {
        shouldAutoClearReturnedDraft(composerText: existingText, jobPrompt: $0)
      }
      // DeskDive Physical Confirm Gate (opt-in setting): require hardware mouse click before deleting genuine user draft.
      if requirePhysicalConfirm && !isReturnedWorkerDraft {
        let confirmed = PhysicalConfirmGate.requestConfirmation(
          title: L("确认清空 Gemini 未发送草稿？", "Confirm clearing unsent Gemini draft?"),
          detail: L(
            "远程或 MCP 请求正在尝试清空当前输入框中的真实草稿（长度 \(existingText.count) 字符，摘要 \(ObservationAnchor.shortHash(existingText))）。此弹窗无法被 MCP 或辅助功能绕过。",
            "An MCP or CLI request wants to clear an unsent user draft (\(existingText.count) chars, hash \(ObservationAnchor.shortHash(existingText))). Neither MCP nor Accessibility can bypass this gate."
          ),
          confirmLabel: L("物理点击确认清空", "Physically Click to Clear"),
          timeoutSeconds: 30
        )
        try require(confirmed, "physical_confirmation_denied")
        // Re-anchor after waiting for physical confirmation to ensure draft didn't change while modal was open.
        s = try Screen(app)
        let refreshedText = s.boxText
        try require(
          ObservationAnchor.shortHash(refreshedText) == ObservationAnchor.shortHash(existingText),
          "draft_anchor_mismatch")
      }
      guard let clearTarget = s.box else { throw Problem("draft_clear_failed") }
      try require(
        AXUIElementSetAttributeValue(clearTarget, "AXValue" as CFString, "" as CFString) == .success,
        "draft_clear_failed")
      nap(0.2)
      let _: Bool = try until(3, "draft_clear_failed") {
        guard let live = try? Screen(app), live.boxText.isEmpty else {
          return nil
        }
        return true
      }
      report.clearedDraft = true
      s = try Screen(app)
    }
  }
  for _ in 0..<8 {
    guard containsSelection(s) else { break }
    let beforeCount = totalAttachmentChipCount(s)
    if let preview = attachmentPreviewButtons(in: s).first {
      try require(removeAttachmentPreviewButton(preview), "attachment_remove_unavailable")
    } else if let remove = s.controls.first(where: { isRemoveSelectionLabel($0.label) }) {
      remove.press(0.35)
    } else {
      throw Problem("attachment_remove_unavailable")
    }
    s = try until(4, "attachment_remove_failed") {
      guard let live = try? Screen(app) else { return nil }
      return totalAttachmentChipCount(live) < beforeCount ? live : nil
    }
    report.removedAttachments += 1
  }
  removeMediaToolIfPresent(app)
  s = (try? Screen(app)) ?? s
  try s.idle(leavingRunning: s.button("stop_button") != nil)
  return report
}

struct UsageLimitItem: Codable, Equatable {
  var label: String
  var window: String
  var percent_used: Int
  var percent_remaining: Int
  var reset_text: String?
}

struct UsageSnapshot: Codable, Equatable {
  var fetched_at: Double
  var fetched_at_iso: String
  var mode: String
  var interval_s: Int
  var updated_text: String?
  var credits_remaining: Int?
  var items: [UsageLimitItem]
  var raw_texts: [String]
  var summary: String
}

struct QuotaExhaustionInfo: Equatable {
  let window: String
  let summary: String
  let resetText: String?

  var errorString: String {
    if let resetText, !resetText.isEmpty {
      return "quota_exhausted: \(summary)（\(resetText)）"
    }
    return "quota_exhausted: \(summary)"
  }
}

/// Evaluates whether a `UsageSnapshot` proves Gemini quota is currently exhausted
/// (5h or weekly window at 100% AND zero AI credits remaining).
/// Returns `nil` when credits remain (> 0), when all windows are below 100%, or when
/// the snapshot is older than `maxAgeSeconds`.
func quotaExhaustionInfo(
  from usage: UsageSnapshot?,
  nowTimestamp: Double = Date().timeIntervalSince1970,
  maxAgeSeconds: Double? = nil,
  language: AppLanguage? = nil
) -> QuotaExhaustionInfo? {
  guard let usage else { return nil }
  if let maxAgeSeconds, (nowTimestamp - usage.fetched_at) > maxAgeSeconds {
    return nil
  }
  if let credits = usage.credits_remaining, credits > 0 {
    return nil
  }
  let exhaustedItem =
    usage.items.first(where: {
      $0.window == "weekly" && ($0.percent_used >= 100 || $0.percent_remaining <= 0)
    })
    ?? usage.items.first(where: {
      $0.percent_used >= 100 || $0.percent_remaining <= 0
    })
  guard let item = exhaustedItem else { return nil }
  let windowName: String
  switch item.window {
  case "5h": windowName = L("当前(5h)", "Current(5h)", lang: language)
  case "weekly": windowName = L("每周限额", "Weekly limit", lang: language)
  default: windowName = item.label
  }
  return QuotaExhaustionInfo(
    window: item.window,
    summary: "\(windowName) \(item.percent_used)%",
    resetText: item.reset_text
  )
}

private func extractFirstInt(_ text: String) -> Int? {
  var digits = ""
  for ch in text {
    if ch.isNumber {
      digits.append(ch)
    } else if !digits.isEmpty {
      break
    }
  }
  return digits.isEmpty ? nil : Int(digits)
}

private func classifyUsageWindow(_ label: String) -> String {
  let lower = label.lowercased()
  if lower.contains("每周") || lower.contains("周限") || lower.contains("weekly") || lower.contains("week") {
    return "weekly"
  }
  if lower.contains("当前") || lower.contains("5") || lower.contains("current") || lower.contains("hour") || lower.contains("session") {
    return "5h"
  }
  return "other"
}

private func parsePercentUsed(_ line: String) -> Int? {
  let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
  guard trimmed.contains("%") else { return nil }
  let lower = trimmed.lowercased()
  guard trimmed.hasPrefix("已使用") || trimmed.hasPrefix("已用") || lower.hasSuffix("used")
    || lower.contains("% used")
  else { return nil }
  guard let n = extractFirstInt(trimmed), (0...100).contains(n) else { return nil }
  return n
}

private func isResetLine(_ line: String) -> Bool {
  let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
  return trimmed.hasPrefix("重置时间") || trimmed.hasPrefix("重設時間")
    || trimmed.lowercased().hasPrefix("resets")
}

private func isUpdatedLine(_ line: String) -> Bool {
  let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
  return trimmed.hasPrefix("更新时间") || trimmed.hasPrefix("更新時間")
    || trimmed.lowercased().hasPrefix("updated")
}

private func parseCreditsRemaining(_ line: String) -> Int? {
  let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
  let lower = trimmed.lowercased()
  guard trimmed.hasPrefix("剩余点数") || trimmed.hasPrefix("剩餘點數")
    || lower.contains("credits remaining")
  else { return nil }
  return extractFirstInt(trimmed)
}

func parseUsageSnapshot(
  texts: [String],
  mode: String,
  intervalSeconds: Int,
  nowDate: Date = Date(),
  language: AppLanguage? = nil
) throws -> UsageSnapshot {
  let cleaned = texts
    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    .filter { !$0.isEmpty }
  if cleaned.contains(where: {
    $0.contains("无法加载使用情况信息") || $0.contains("無法載入使用情況資訊")
      || $0.lowercased().contains("unable to load usage information")
  }) {
    throw Problem("usage_load_failed")
  }
  var updatedText: String?
  var creditsRemaining: Int?
  var items: [UsageLimitItem] = []

  var i = 0
  while i < cleaned.count {
    let line = cleaned[i]
    if updatedText == nil && isUpdatedLine(line) {
      updatedText = line
    } else if creditsRemaining == nil, let credits = parseCreditsRemaining(line) {
      creditsRemaining = credits
    } else if let pct = parsePercentUsed(line) {
      var label = L("用量", "Usage", lang: language)
      if i > 0 {
        let prev = cleaned[i - 1]
        if !isUpdatedLine(prev) && !isResetLine(prev) && parsePercentUsed(prev) == nil && prev.count <= 40 {
          label = prev
        }
      }
      var resetText: String?
      if i + 1 < cleaned.count && isResetLine(cleaned[i + 1]) {
        resetText = cleaned[i + 1]
        i += 1
      }
      items.append(
        UsageLimitItem(
          label: label,
          window: classifyUsageWindow(label),
          percent_used: pct,
          percent_remaining: max(0, 100 - pct),
          reset_text: resetText
        )
      )
    }
    i += 1
  }
  try require(!items.isEmpty || creditsRemaining != nil, "usage_parse_empty")

  var summaryParts: [String] = []
  for item in items {
    let shortName: String
    switch item.window {
    case "5h": shortName = L("当前(5h)", "Current(5h)", lang: language)
    case "weekly": shortName = L("每周", "Weekly", lang: language)
    default: shortName = item.label
    }
    summaryParts.append("\(shortName) \(item.percent_used)%")
  }
  if let credits = creditsRemaining, credits > 0 || summaryParts.isEmpty {
    summaryParts.append(L("点数 \(credits)", "Credits \(credits)", lang: language))
  }
  let iso = ISO8601DateFormatter()
  iso.formatOptions = [.withInternetDateTime]
  iso.timeZone = .current
  return UsageSnapshot(
    fetched_at: nowDate.timeIntervalSince1970,
    fetched_at_iso: iso.string(from: nowDate),
    mode: mode,
    interval_s: intervalSeconds,
    updated_text: updatedText,
    credits_remaining: creditsRemaining,
    items: items,
    raw_texts: cleaned,
    summary: summaryParts.joined(separator: " · ")
  )
}

let geminiSettingsTitles: Set<String> = [
  "设置", "設定", "Settings", "常规", "一般", "General", "用量限额", "用量限額", "Usage limits",
  "外观", "外觀", "Appearance", "权限", "權限", "Permissions", "快捷键", "快速鍵", "Shortcuts",
  "通知", "Notifications", "关于", "關於", "About", "关联的应用", "Connected Apps",
  "关联的文件夹", "Connected Folders", "扩展程序", "Extensions",
  "连接器", "連接器", "Connectors", "MCP", "Git", "应用", "應用", "Apps",
  "账户", "帳戶", "Account", "隐私", "隱私", "Privacy", "模型", "Models",
  "个性化", "个性化智能服务", "Personalization", "浏览器", "Browser",
  "调试", "Debug", "任务", "Tasks", "Speak to Window",
  "Gemini 的声音", "Gemini’s voice", "Gemini's voice",
  "你的虚拟形象", "Your avatar",
]

struct GeminiWindowDescriptor: Equatable {
  let title: String
  let identifier: String
  let subrole: String
  let isSettings: Bool
  let isMainChatLayout: Bool
  let width: Double
  let height: Double
}

func selectGeminiMainWindowIndices(_ windows: [GeminiWindowDescriptor]) -> [Int] {
  var standardCandidates: [Int] = []
  var openPanelIndices: [Int] = []

  for (idx, w) in windows.enumerated() {
    if w.identifier == "open-panel" {
      openPanelIndices.append(idx)
      continue
    }
    if w.isSettings { continue }
    // Ignore transient floating tooltips, popovers, and non-standard panels (e.g. 108x20 hover help tags).
    if !w.subrole.isEmpty && w.subrole != kAXStandardWindowSubrole {
      continue
    }
    if !w.isMainChatLayout && ((w.width > 0 && w.width < 260) || (w.height > 0 && w.height < 200)) {
      continue
    }
    standardCandidates.append(idx)
  }

  // If multiple standard windows remain (e.g. an unrecognized Settings tab or transient AX timeout
  // on the Settings window), prefer windows that actually expose Gemini's main conversation layout.
  // Multiple true main chat windows are all preserved so `need_one_gemini_window` still guards ambiguity.
  if standardCandidates.count > 1 {
    let layoutMatches = standardCandidates.filter { windows[$0].isMainChatLayout }
    if !layoutMatches.isEmpty {
      standardCandidates = layoutMatches
    }
  }

  return (standardCandidates + openPanelIndices).sorted()
}

func isGeminiSettingsWindowDescriptor(title: String, id: String, hasSettingsMarker: Bool) -> Bool {
  guard id != "open-panel" else { return false }
  if geminiSettingsTitles.contains(title) { return true }
  return hasSettingsMarker && !title.hasPrefix("Gemini")
}

func isUsageReloadButton(help: String, description: String, title: String) -> Bool {
  let labels = [help, description, title].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
  return labels.contains(where: { ["重新加载", "重新載入", "Reload", "Refresh", "刷新", "再読み込み"].contains($0) })
}

func isGeminiSettingsWindow(_ w: AX) -> Bool {
  let id = w.id
  guard id != "open-panel" else { return false }
  let title = ax(w, "AXTitle") as? String ?? ""
  if geminiSettingsTitles.contains(title) { return true }
  if title.hasPrefix("Gemini") { return false }
  let hasSearchField = w.walk(6, limit: 120).contains { $0.id == "settings_search_field" }
  if hasSearchField { return true }
  return findUsageTabRow(w) != nil
}

private func axWindowSize(_ w: AX) -> CGSize? {
  guard let raw = ax(w, kAXSizeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else {
    return nil
  }
  let axVal = raw as! AXValue
  guard AXValueGetType(axVal) == .cgSize else { return nil }
  var size = CGSize.zero
  guard AXValueGetValue(axVal, .cgSize, &size) else { return nil }
  return size
}

private func isGeminiMainChatWindow(_ w: AX) -> Bool {
  for group in w.children where group.role == kAXGroupRole {
    for child in group.children where child.role == kAXSplitGroupRole {
      let parts = child.children
      guard parts.count == 3, let left = parts.first else { continue }
      let leftControls = left.children
      if leftControls.contains(where: { $0.id == "sidebar_toggle" }) {
        return true
      }
      if leftControls.contains(where: {
        $0.role == kAXScrollAreaRole && $0.children.contains(where: { $0.role == kAXOutlineRole })
      }) {
        return true
      }
    }
  }
  return false
}

func geminiMainWindows(_ app: AX) -> [AX] {
  let ws = ax(app, "AXWindows") as? [AX] ?? []
  guard !ws.isEmpty else { return [] }
  // First pass: cheap metadata + settings filtering without inspecting layout unless needed.
  struct RawInfo {
    let element: AX
    let title: String
    let id: String
    let subrole: String
    let isSettings: Bool
    let width: Double
    let height: Double
  }
  let raw: [RawInfo] = ws.map { w in
    let size = axWindowSize(w)
    return RawInfo(
      element: w,
      title: ax(w, "AXTitle") as? String ?? "",
      id: w.id,
      subrole: ax(w, kAXSubroleAttribute) as? String ?? "",
      isSettings: isGeminiSettingsWindow(w),
      width: Double(size?.width ?? 0),
      height: Double(size?.height ?? 0)
    )
  }
  let needLayoutCheck = raw.filter {
    $0.id != "open-panel" && !$0.isSettings
      && ($0.subrole.isEmpty || $0.subrole == kAXStandardWindowSubrole)
  }.count > 1

  let descriptors = raw.map { info in
    let checkLayout =
      needLayoutCheck || (info.width > 0 && info.width < 260) || (info.height > 0 && info.height < 200)
    let isMain =
      (info.id != "open-panel" && !info.isSettings && checkLayout)
      ? isGeminiMainChatWindow(info.element) : false
    return GeminiWindowDescriptor(
      title: info.title,
      identifier: info.id,
      subrole: info.subrole,
      isSettings: info.isSettings,
      isMainChatLayout: isMain,
      width: info.width,
      height: info.height
    )
  }
  return selectGeminiMainWindowIndices(descriptors).map { ws[$0] }
}

// MARK: - Non-Destructive Window & View Self-Healing (Minimized / Hidden / Mini Mode / Collapsed Sidebar)

let autoRecoverableWindowErrors: Set<String> = [
  "dialog_or_minimized",
  "open_full_window",
  "open_sidebar",
  "need_one_gemini_window",
  "ambiguous_selection",
]

func isAutoRecoverableWindowError(_ code: String) -> Bool {
  autoRecoverableWindowErrors.contains(code)
}

struct WindowRecoveryPlan: Equatable {
  let allowUnhide: Bool
  let allowUnminimize: Bool
  let allowFullWindowRestore: Bool
  let allowSidebarExpand: Bool
  let allowSidebarSelectionRestore: Bool
}

/// Scope auto-recovery strictly to the detected error so transient AX hiccups during
/// `ambiguous_selection` or `open_sidebar` never invoke menu-bar window activation (`窗口 → Gemini`).
func windowRecoveryPlan(for reason: String) -> WindowRecoveryPlan {
  switch reason {
  case "dialog_or_minimized":
    return WindowRecoveryPlan(
      allowUnhide: true, allowUnminimize: true, allowFullWindowRestore: false,
      allowSidebarExpand: false, allowSidebarSelectionRestore: false)
  case "open_full_window", "need_one_gemini_window":
    return WindowRecoveryPlan(
      allowUnhide: true, allowUnminimize: true, allowFullWindowRestore: true,
      allowSidebarExpand: true, allowSidebarSelectionRestore: true)
  case "open_sidebar":
    return WindowRecoveryPlan(
      allowUnhide: false, allowUnminimize: false, allowFullWindowRestore: false,
      allowSidebarExpand: true, allowSidebarSelectionRestore: true)
  case "ambiguous_selection":
    return WindowRecoveryPlan(
      allowUnhide: false, allowUnminimize: false, allowFullWindowRestore: false,
      allowSidebarExpand: false, allowSidebarSelectionRestore: true)
  default:
    return WindowRecoveryPlan(
      allowUnhide: false, allowUnminimize: false, allowFullWindowRestore: false,
      allowSidebarExpand: false, allowSidebarSelectionRestore: false)
  }
}

func isMiniWindowExpandButton(role: String, identifier: String, label: String, help: String) -> Bool {
  guard role == kAXButtonRole else { return false }
  let lowerID = identifier.lowercased()
  if lowerID.contains("close") || lowerID.contains("minimize") || lowerID.contains("zoom")
    || lowerID.contains("fullscreen") || lowerID.contains("full_screen")
  {
    return false
  }
  if lowerID.contains("expand") || lowerID.contains("full_window") || lowerID.contains("fullwindow")
    || lowerID.contains("exit_mini") || lowerID.contains("exitmini")
    || lowerID.contains("open_main") || lowerID.contains("openmain")
  {
    return true
  }
  let combined = [label, help]
    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    .filter { !$0.isEmpty }
  let exactLabels: Set<String> = [
    "展开", "展開", "展开窗口", "展開視窗", "完整窗口", "完整視窗",
    "返回主窗口", "返回完整窗口", "退出最小化", "退出最小化模式", "退出迷你模式",
    "恢复窗口", "恢復視窗", "打开主窗口", "打開主視窗", "显示主窗口", "顯示主視窗",
    "expand", "expand window", "full window", "open full window", "main window",
    "open main window", "show main window", "exit mini mode", "exit compact mode",
    "restore window", "return to main window",
  ]
  for text in combined {
    if exactLabels.contains(text) { return true }
    if text.contains("展开主窗口") || text.contains("完整窗口") || text.contains("退出最小化")
      || text.contains("退出迷你") || text.contains("open full window")
      || text.contains("open main window") || text.contains("exit mini")
    {
      return true
    }
  }
  return false
}

func isRestoreMainWindowMenuItemTitle(_ rawTitle: String, inWindowMenu: Bool) -> Bool {
  let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return false }
  let lower = trimmed.lowercased()
  let forbidden = [
    "最小化", "minimize", "迷你", "mini mode", "compact", "设置", "設定", "settings",
    "偏好", "preferences", "关闭", "關閉", "close", "隐藏", "隱藏", "hide", "退出 gemini", "quit",
    "缩放", "zoom", "全屏", "full screen", "进入全屏幕",
  ]
  if forbidden.contains(where: { lower.contains($0) }) { return false }
  let explicitMatches: Set<String> = [
    "展开主窗口", "展開主視窗", "打开主窗口", "打開主視窗", "显示主窗口", "顯示主視窗",
    "完整窗口", "完整視窗", "主窗口", "主視窗", "退出最小化模式", "退出迷你模式",
    "main window", "open main window", "show main window", "full window",
    "open full window", "exit mini mode", "exit compact mode",
  ]
  if explicitMatches.contains(lower) { return true }
  if inWindowMenu && (trimmed == "Gemini" || lower == "gemini") {
    return true
  }
  return false
}

private func canRecoverWindow(_ app: AX) -> Bool {
  if ax(app, "AXFrontmost") as? Bool != true { return true }
  return [.keyDown, .leftMouseDown, .rightMouseDown].allSatisfy {
    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) > 1.5
  }
}

private func pressGeminiMenuItem(
  _ app: AX, menuTitles: Set<String>, matcher: (String, Bool) -> Bool
) -> Bool {
  guard let mb = asAXElement(ax(app, "AXMenuBar")) else { return false }
  for top in mb.children {
    let topTitle = (ax(top, "AXTitle") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let isWindowMenu = ["窗口", "視窗", "Window"].contains(topTitle)
    if !menuTitles.isEmpty && !menuTitles.contains(topTitle) { continue }
    for menu in top.children {
      for mi in menu.children {
        let title = ax(mi, "AXTitle") as? String ?? ""
        if matcher(title, isWindowMenu), (ax(mi, kAXEnabledAttribute) as? Bool) != false {
          mi.press(1.0)
          return true
        }
      }
    }
  }
  return false
}

enum SidebarSelectionRecoveryTarget: Equatable {
  case newChat
  case firstVisibleConversationThenNewChat
  case firstVisibleConversation
}

func chooseSidebarSelectionRecoveryTarget(
  newChatSelected: Bool,
  hasNewChatButton: Bool,
  hasVisibleConversationButton: Bool
) -> SidebarSelectionRecoveryTarget? {
  if newChatSelected {
    // Clicking an already-selected New Chat button is often a no-op during dual-selection
    // (newChat + a conversation row both selected). Break out via a visible conversation first.
    if hasVisibleConversationButton {
      return hasNewChatButton ? .firstVisibleConversationThenNewChat : .firstVisibleConversation
    }
    return hasNewChatButton ? .newChat : nil
  }
  if hasNewChatButton { return .newChat }
  return hasVisibleConversationButton ? .firstVisibleConversation : nil
}

private func tryRestoreSidebarSelection(
  _ app: AX,
  recentWorkerPrompts: [String] = [],
  allowComposerDraftOverride: Bool = false
) -> Bool {
  let windows = geminiMainWindows(app)
  guard windows.count == 1 else { return false }
  let w = windows[0]
  guard w.id != "open-panel", !w.children.contains(where: { $0.role == kAXSheetRole }),
    (ax(w, kAXMinimizedAttribute) as? Bool) != true
  else { return false }
  guard
    let split = w.children.filter({ $0.role == kAXGroupRole })
      .flatMap({ $0.children })
      .first(where: { $0.role == kAXSplitGroupRole }),
    split.children.count == 3
  else { return false }
  let left = split.children[0]
  let right = split.children[2]
  // Never switch away automatically if the user has a genuine unsent draft or active attachment.
  if !allowComposerDraftOverride, let resolved = resolveComposerPanel(in: right) {
    let text = resolved.box.text
    let isReturnedWorkerDraft =
      !text.isEmpty
      && recentWorkerPrompts.contains {
        shouldAutoClearReturnedDraft(composerText: text, jobPrompt: $0)
      }
    if !text.isEmpty && !isReturnedWorkerDraft {
      AmbiguousSelectionLogGuard.logThrottled(key: "restore_skip_draft") {
        "跳过侧边栏选中自动恢复：检测到用户输入草稿（len=\(text.count)）。"
      }
      return false
    }
    let panelControls = resolved.panel.children
    if let sendBtn = panelControls.first(where: { $0.id == "send_button" }),
      (ax(sendBtn, kAXEnabledAttribute) as? Bool) != false,
      !isReturnedWorkerDraft
    {
      AmbiguousSelectionLogGuard.logThrottled(key: "restore_skip_send_enabled") {
        "跳过侧边栏选中自动恢复：发送按钮处于可发送状态。"
      }
      return false
    }
    if panelControls.contains(where: {
      $0.role == "AXButton" && (isAttachmentPreviewLabel($0.label) || isRemoveSelectionLabel($0.label))
    }) {
      AmbiguousSelectionLogGuard.logThrottled(key: "restore_skip_attachment") {
        "跳过侧边栏选中自动恢复：输入框存在附件或目录选择芯片。"
      }
      return false
    }
  }
  let controls = left.children
  let newChat = findNewChatSidebarButton(in: controls)
  let newChatSelected = newChat?.selected == true
  let outline = controls.filter { $0.role == kAXScrollAreaRole }
    .flatMap { $0.children }
    .first { $0.role == kAXOutlineRole }
  var visibleConversationButtons: [SidebarRowButton] = []
  if let outline, let visibleRows = ax(outline, kAXVisibleRowsAttribute) as? [AX] {
    for row in visibleRows {
      if let btn = sidebarConversationButton(fromRow: row) {
        visibleConversationButtons.append(btn)
      }
    }
  }
  // Prefer an unselected visible conversation when breaking out of dual-selection so AXPress triggers a real transition.
  let chosenVisibleConv =
    visibleConversationButtons.first(where: { !$0.selected })?.element
    ?? visibleConversationButtons.first?.element

  guard
    let targetPlan = chooseSidebarSelectionRecoveryTarget(
      newChatSelected: newChatSelected,
      hasNewChatButton: newChat != nil,
      hasVisibleConversationButton: chosenVisibleConv != nil
    )
  else {
    AmbiguousSelectionLogGuard.logThrottled(key: "restore_no_target") {
      "侧边栏选中自动恢复未找到可点击目标（newChat=\(newChat != nil) visibleConvs=\(visibleConversationButtons.count)）。"
    }
    return false
  }

  func waitForScreen(_ timeout: Double) -> Bool {
    (try? until(timeout, "restore_selection_timeout") {
      (try? Screen(app, settleAmbiguousSelection: false)) != nil ? true : nil
    }) ?? false
  }

  switch targetPlan {
  case .newChat:
    newChat?.press(1.0)
    if waitForScreen(2.0) { return true }
  case .firstVisibleConversation:
    chosenVisibleConv?.press(1.0)
    if waitForScreen(2.0) { return true }
  case .firstVisibleConversationThenNewChat:
    chosenVisibleConv?.press(1.0)
    if waitForScreen(1.5) { return true }
    newChat?.press(1.0)
    if waitForScreen(1.5) { return true }
  }

  AmbiguousSelectionLogGuard.logThrottled(key: "restore_timeout") {
    "侧边栏选中自动恢复点击后仍未收敛（plan=\(targetPlan) newChatSelected=\(newChatSelected)）。"
  }
  return false
}

/// Non-destructively attempt to restore Gemini.app from accidental window minimization,
/// app hiding (`⌘H`), mini/compact mode, collapsed sidebar, or unselected/ambiguous sidebar state.
/// Never touches drafts, Send buttons, `open-panel` dialogs, or `AXSheet` dialogs unless explicitly
/// authorized by `clear_blocker`, and preserves the user's frontmost application when recovering in the background.
@discardableResult
func tryAutoRecoverGeminiWindowState(
  _ app: AX,
  reason: String,
  recentWorkerPrompts: [String] = [],
  allowComposerDraftOverride: Bool = false
) -> Bool {
  guard isAutoRecoverableWindowError(reason),
    allowComposerDraftOverride || canRecoverWindow(app)
  else { return false }
  let plan = windowRecoveryPlan(for: reason)
  let focusGuard = BackgroundFocusGuard.capture()
  defer { _ = focusGuard.restoreIfGeminiStoleFocus() }
  var didAct = false

  // 1. Unhide app if hidden with ⌘H.
  if plan.allowUnhide,
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID).first,
    running.isHidden
  {
    running.unhide()
    _ = AXUIElementSetAttributeValue(app, kAXHiddenAttribute as CFString, kCFBooleanFalse)
    nap(0.35)
    _ = focusGuard.restoreIfGeminiStoleFocus()
    didAct = true
    log("检测到 Gemini 处于隐藏状态，已自动取消隐藏恢复窗口。")
  }

  // 2. Unminimize minimized main window (only when no AXSheet or open-panel is present).
  if plan.allowUnminimize {
    let mainAfterUnhide = geminiMainWindows(app)
    if mainAfterUnhide.count == 1 {
      let w = mainAfterUnhide[0]
      if w.id != "open-panel", !w.children.contains(where: { $0.role == kAXSheetRole }),
        (ax(w, kAXMinimizedAttribute) as? Bool) == true
      {
        if AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success {
          _ = try? until(2.5, "unminimize_timeout") {
            let ws = geminiMainWindows(app)
            guard ws.count == 1, (ax(ws[0], kAXMinimizedAttribute) as? Bool) != true else {
              return nil as Bool?
            }
            return true
          }
          _ = focusGuard.restoreIfGeminiStoleFocus()
          didAct = true
          log("检测到 Gemini 主窗口被最小化，已自动还原展开。")
        }
      }
    }
  }

  // 3. Exit Gemini mini/compact/floating mode or reopen closed main window.
  // Double-check after a short pause so a single transient AX timeout never triggers menu activation.
  func checkNeedsFullWindow() -> Bool {
    let ws = geminiMainWindows(app)
    if ws.isEmpty { return true }
    if ws.count == 1 {
      let w = ws[0]
      if w.id == "open-panel" || w.children.contains(where: { $0.role == kAXSheetRole }) {
        return false
      }
      let hasSplit = w.children.filter { $0.role == kAXGroupRole }
        .flatMap { $0.children }
        .contains { $0.role == kAXSplitGroupRole }
      return !hasSplit
    }
    return false
  }

  var needsFullWindow = false
  if plan.allowFullWindowRestore && checkNeedsFullWindow() {
    nap(0.25)
    needsFullWindow = checkNeedsFullWindow()
  }

  if needsFullWindow {
    var expanded = false
    let allWindows = ax(app, "AXWindows") as? [AX] ?? []
    for w in allWindows where !isGeminiSettingsWindow(w) && w.id != "open-panel" {
      if w.children.contains(where: { $0.role == kAXSheetRole }) { continue }
      for node in w.walk(8, limit: 160) where node.role == kAXButtonRole {
        let help = ax(node, "AXHelp") as? String ?? ""
        if isMiniWindowExpandButton(role: node.role, identifier: node.id, label: node.label, help: help),
          (ax(node, kAXEnabledAttribute) as? Bool) != false
        {
          node.press(1.0)
          expanded = true
          break
        }
      }
      if expanded { break }
    }
    if !expanded {
      expanded = pressGeminiMenuItem(
        app, menuTitles: ["窗口", "視窗", "Window", "显示", "顯示", "View"],
        matcher: isRestoreMainWindowMenuItemTitle)
    }
    if !expanded && geminiMainWindows(app).isEmpty {
      expanded = pressGeminiMenuItem(
        app, menuTitles: ["文件", "檔案", "File"],
        matcher: { title, _ in
          ["新建窗口", "新增視窗", "New Window", "打开主窗口", "Open Main Window"].contains(
            title.trimmingCharacters(in: .whitespacesAndNewlines))
        })
    }
    if expanded {
      didAct = true
      _ = try? until(2.5, "expand_full_window_timeout") {
        let ws = geminiMainWindows(app)
        guard ws.count == 1,
          (ax(ws[0], kAXMinimizedAttribute) as? Bool) != true,
          ws[0].children.filter({ $0.role == kAXGroupRole })
            .flatMap({ $0.children })
            .contains(where: { $0.role == kAXSplitGroupRole })
        else { return nil as Bool? }
        return true
      }
      _ = focusGuard.restoreIfGeminiStoleFocus()
      log("检测到 Gemini 处于最小化/迷你模式，已自动尝试恢复完整主窗口。")
    }
  }

  // 4. Re-expand collapsed left sidebar if needed.
  if plan.allowSidebarExpand {
    let mainForSidebar = geminiMainWindows(app)
    if mainForSidebar.count == 1 {
      let w = mainForSidebar[0]
      if w.id != "open-panel", !w.children.contains(where: { $0.role == kAXSheetRole }),
        (ax(w, kAXMinimizedAttribute) as? Bool) != true,
        let split = w.children.filter({ $0.role == kAXGroupRole })
          .flatMap({ $0.children })
          .first(where: { $0.role == kAXSplitGroupRole }),
        split.children.count != 3
      {
        if let toggle = w.walk(8, limit: 160).first(where: {
          $0.role == kAXButtonRole
            && ($0.id == "sidebar_toggle"
              || ["显示边栏", "顯示側邊欄", "展开边栏", "Show Sidebar", "Toggle Sidebar"].contains(
                $0.label.trimmingCharacters(in: .whitespacesAndNewlines)))
        }) {
          toggle.press(1.0)
          didAct = true
          _ = try? until(2.0, "expand_sidebar_timeout") {
            let ws = geminiMainWindows(app)
            guard ws.count == 1,
              let s = ws[0].children.filter({ $0.role == kAXGroupRole })
                .flatMap({ $0.children })
                .first(where: { $0.role == kAXSplitGroupRole }),
              s.children.count == 3
            else { return nil as Bool? }
            return true
          }
          log("检测到 Gemini 左侧边栏被收起，已自动重新展开。")
        }
      }
    }
  }

  // 5. Restore sidebar selection if lost or dual-selected (e.g. returned from mini mode,
  // viewing Library/Images tab, or SwiftUI sidebar desync) without touching any unsent user draft.
  if plan.allowSidebarSelectionRestore && (try? Screen(app, settleAmbiguousSelection: false)) == nil {
    if tryRestoreSidebarSelection(
      app,
      recentWorkerPrompts: recentWorkerPrompts,
      allowComposerDraftOverride: allowComposerDraftOverride
    ) {
      didAct = true
      log("检测到 Gemini 侧栏选中状态异常，已自动切回单个有效会话/「发起新对话」恢复正常调度。")
    }
  }

  return didAct && (try? Screen(app, settleAmbiguousSelection: false)) != nil
}

struct ComposerAuditFacts: Equatable {
  let boxEmpty: Bool
  let hasAttachment: Bool
  let hasStopButton: Bool
  let hasEnabledSendButton: Bool
  let hasGenuineUserDraft: Bool
  let hasOpenPanelOrSheet: Bool
  let hasOpenMenu: Bool
}

/// Read-only inspection of Gemini's current composer & window state for queue self-audit.
/// Never mutates UI or steals focus.
func inspectComposerStateForAudit(
  _ app: AX,
  screen: Screen? = nil,
  recentWorkerPrompts: [String] = []
) -> ComposerAuditFacts {
  let windows = geminiMainWindows(app)
  let hasOpenPanelOrSheet = windows.contains { w in
    w.id == "open-panel" || w.children.contains(where: { $0.role == kAXSheetRole })
  }
  if let screen {
    let text = screen.boxText
    let boxEmpty = text.isEmpty
    let hasAttachment = containsSelection(screen)
    let hasStop = screen.button("stop_button") != nil
    let sendBtn = screen.button("send_button")
    let sendEnabled = sendBtn.map { (ax($0, kAXEnabledAttribute) as? Bool) != false } ?? false
    let isReturnedWorkerDraft =
      !boxEmpty
      && recentWorkerPrompts.contains {
        shouldAutoClearReturnedDraft(composerText: text, jobPrompt: $0)
      }
    let hasGenuineDraft = (!boxEmpty && !isReturnedWorkerDraft) || hasAttachment
    let hasOpenMenu =
      screen.controls.contains { $0.role == "AXMenu" } || (screen.selector?.children.isEmpty == false)
    return ComposerAuditFacts(
      boxEmpty: boxEmpty,
      hasAttachment: hasAttachment,
      hasStopButton: hasStop,
      hasEnabledSendButton: sendEnabled,
      hasGenuineUserDraft: hasGenuineDraft,
      hasOpenPanelOrSheet: hasOpenPanelOrSheet,
      hasOpenMenu: hasOpenMenu
    )
  }
  guard windows.count == 1,
    let split = windows[0].children.filter({ $0.role == kAXGroupRole })
      .flatMap({ $0.children })
      .first(where: { $0.role == kAXSplitGroupRole }),
    split.children.count == 3
  else {
    return ComposerAuditFacts(
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: false,
      hasEnabledSendButton: false,
      hasGenuineUserDraft: false,
      hasOpenPanelOrSheet: hasOpenPanelOrSheet,
      hasOpenMenu: false
    )
  }
  let right = split.children[2]
  guard let resolved = resolveComposerPanel(in: right) else {
    return ComposerAuditFacts(
      boxEmpty: true,
      hasAttachment: false,
      hasStopButton: false,
      hasEnabledSendButton: false,
      hasGenuineUserDraft: false,
      hasOpenPanelOrSheet: hasOpenPanelOrSheet,
      hasOpenMenu: false
    )
  }
  let text = resolved.box.text
  let boxEmpty = text.isEmpty
  let panelControls = resolved.panel.children
  let hasAttachment = panelControls.contains {
    $0.role == "AXButton" && (isAttachmentPreviewLabel($0.label) || isRemoveSelectionLabel($0.label))
  }
  let hasStop = panelControls.contains { $0.id == "stop_button" }
  let sendBtn = panelControls.first { $0.id == "send_button" }
  let sendEnabled = sendBtn.map { (ax($0, kAXEnabledAttribute) as? Bool) != false } ?? false
  let isReturnedWorkerDraft =
    !boxEmpty
    && recentWorkerPrompts.contains {
      shouldAutoClearReturnedDraft(composerText: text, jobPrompt: $0)
    }
  let hasGenuineDraft = (!boxEmpty && !isReturnedWorkerDraft) || hasAttachment
  let hasOpenMenu = panelControls.contains { $0.role == "AXMenu" }
  return ComposerAuditFacts(
    boxEmpty: boxEmpty,
    hasAttachment: hasAttachment,
    hasStopButton: hasStop,
    hasEnabledSendButton: sendEnabled,
    hasGenuineUserDraft: hasGenuineDraft,
    hasOpenPanelOrSheet: hasOpenPanelOrSheet,
    hasOpenMenu: hasOpenMenu
  )
}

/// Tier-L1 non-destructive self-healing: restores Gemini window/sidebar/New Chat or dismisses
/// stray menus ONLY when composer is strictly verified empty with no user draft, no attachment,
/// no open file dialog, and no active user interaction.
@discardableResult
func trySelfHealNonDestructiveUI(
  _ app: AX,
  reason: String,
  managedRunningConversations: Set<String> = [],
  recentWorkerPrompts: [String] = []
) -> Bool {
  guard canRecoverWindow(app), canDrive(app) else { return false }
  let focusGuard = BackgroundFocusGuard.capture()
  defer { _ = focusGuard.restoreIfGeminiStoleFocus() }

  let initialScreen = try? Screen(app)
  let facts = inspectComposerStateForAudit(
    app, screen: initialScreen, recentWorkerPrompts: recentWorkerPrompts)
  // Hard safety boundary: never touch genuine user drafts, attachments, or open dialogs.
  if facts.hasGenuineUserDraft || facts.hasAttachment || facts.hasOpenPanelOrSheet {
    return false
  }

  var didAct = false

  // 1. If Screen(app) cannot even be constructed, run full window/sidebar/selection recovery.
  if initialScreen == nil {
    if tryAutoRecoverGeminiWindowState(
      app, reason: "open_full_window", recentWorkerPrompts: recentWorkerPrompts)
    {
      didAct = true
    } else if tryRestoreSidebarSelection(app, recentWorkerPrompts: recentWorkerPrompts) {
      didAct = true
    }
  }

  // 2. If a stray AXMenu/selector popover is stuck open on an empty composer, cancel it cleanly.
  if let screen = try? Screen(app),
    screen.boxText.isEmpty,
    !containsSelection(screen)
  {
    let openMenus = screen.controls.filter { $0.role == "AXMenu" }
    for menu in openMenus {
      _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
      didAct = true
    }
    if let sel = screen.selector, !sel.children.isEmpty {
      for child in sel.children where child.role == "AXMenu" {
        _ = AXUIElementPerformAction(child, kAXCancelAction as CFString)
        didAct = true
      }
      if !sel.children.isEmpty {
        sel.press(1.0)
        didAct = true
      }
    }
    if didAct {
      nap(0.25)
    }
  }

  // 3. If still in an unexpected/phantom state with empty box, no enabled Send, and safe to leave,
  // bounce to neutral New Chat via sidebar button.
  if let screen = try? Screen(app) {
    let postFacts = inspectComposerStateForAudit(
      app, screen: screen, recentWorkerPrompts: recentWorkerPrompts)
    let canLeave = canLeaveActiveScreen(
      current: screen.current,
      hasStopButton: postFacts.hasStopButton,
      managedRunningConversations: managedRunningConversations
    )
    if postFacts.boxEmpty && !postFacts.hasAttachment && !postFacts.hasEnabledSendButton
      && !postFacts.hasGenuineUserDraft && canLeave
    {
      let currentModelUnknown = modelName(screen.selector?.label ?? "") == nil
      let needsBounce =
        reason.contains(QueueInvariantAnomaly.phantomComposerBlocker.rawValue)
        || reason.contains(QueueInvariantAnomaly.unexpectedUIState.rawValue)
        || reason.contains(QueueInvariantAnomaly.queueProgressStalled.rawValue)
        || currentModelUnknown
        || postFacts.hasOpenMenu
      if needsBounce, let newBtn = screen.newChatButton {
        newBtn.press(1.0)
        didAct = true
        _ = try? until(2.0, "self_heal_new_chat_timeout") {
          guard let s = try? Screen(app), s.current == "new" else { return nil as Bool? }
          return true
        }
        _ = focusGuard.restoreIfGeminiStoleFocus()
      }
    }
  } else if tryRestoreSidebarSelection(app, recentWorkerPrompts: recentWorkerPrompts) {
    didAct = true
    _ = focusGuard.restoreIfGeminiStoleFocus()
  }

  if didAct {
    log("队列自愈 L1（\(reason)）：已完成无损界面归位（已核验无用户草稿与附件）。")
  }
  return didAct && (try? Screen(app)) != nil
}

private func findGeminiSettingsWindow(_ app: AX, excluding knownMain: [AX] = []) -> AX? {
  let ws = ax(app, "AXWindows") as? [AX] ?? []
  for w in ws {
    if knownMain.contains(where: { CFEqual($0, w) }) { continue }
    if isGeminiSettingsWindow(w) {
      return w
    }
  }
  return nil
}

private func findUsageReloadButton(_ sw: AX) -> AX? {
  for node in sw.walk(6, limit: 160) where node.role == "AXButton" {
    let help = ax(node, "AXHelp") as? String ?? ""
    let desc = ax(node, "AXDescription") as? String ?? ""
    let title = ax(node, "AXTitle") as? String ?? ""
    if isUsageReloadButton(help: help, description: desc, title: title) {
      return node
    }
  }
  return nil
}

private func findUsageTabRow(_ sw: AX) -> AX? {
  for node in sw.walk(12, limit: 900) {
    let candidates = [
      ax(node, "AXTitle") as? String ?? "",
      ax(node, "AXDescription") as? String ?? "",
      ax(node, "AXValue") as? String ?? "",
    ]
    if candidates.contains(where: { ["用量限额", "用量限額", "Usage limits"].contains($0) }) {
      var cur: AX? = node
      for _ in 0..<4 {
        guard let elem = cur else { break }
        let r = elem.role
        if r == "AXRow" || r == "AXButton" || r == "AXRadioButton" {
          return elem
        }
        cur = asAXElement(ax(elem, "AXParent"))
      }
      return node
    }
  }
  return nil
}

func deduplicateAdjacentUsageTexts(_ texts: [String]) -> [String] {
  var out: [String] = []
  for raw in texts {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty || text == "用量限额" || text == "Usage limits" { continue }
    if out.last != text {
      out.append(text)
    }
  }
  return out
}

private func collectUsageTexts(_ sw: AX) -> [String] {
  var rawTexts: [String] = []
  for node in sw.walk(16, limit: 1500) {
    guard node.role == "AXStaticText" || node.role == "AXHeading" else { continue }
    let raw = (ax(node, "AXValue") as? String) ?? node.label
    rawTexts.append(raw)
  }
  return deduplicateAdjacentUsageTexts(rawTexts)
}

// Keep Gemini's Settings window open on Usage limits and refresh in place without closing/reopening.
func readUsageLimits(_ app: AX, mode: String, intervalSeconds: Int) throws -> UsageSnapshot {
  try require(canDrive(app), "user_interacting")
  let focusGuard = BackgroundFocusGuard.capture()
  defer { _ = focusGuard.restoreIfGeminiStoleFocus() }
  let beforeMain = geminiMainWindows(app)
  if findGeminiSettingsWindow(app, excluding: beforeMain) == nil {
    let mb = try need(asAXElement(ax(app, "AXMenuBar")), "menu_bar_missing")
    var settingsItem: AX?
    outer: for top in mb.children {
      for menu in top.children {
        for mi in menu.children {
          let t = ax(mi, "AXTitle") as? String ?? ""
          if ["设置…", "設定…", "Settings…", "Settings...", "Preferences…"].contains(t) {
            settingsItem = mi
            break outer
          }
        }
      }
    }
    try need(settingsItem, "settings_menu_missing").press(1.0)
    let _: AX = try until(3, "settings_window_missing") {
      findGeminiSettingsWindow(app, excluding: beforeMain)
    }
    // Opening Settings via AXMenuBar activates Gemini on macOS; immediately return focus to user's app.
    _ = focusGuard.restoreIfGeminiStoleFocus()
  }

  let sw = try need(
    findGeminiSettingsWindow(app, excluding: beforeMain),
    "settings_window_missing")
  let currentTitle = ax(sw, "AXTitle") as? String ?? ""
  if !["用量限额", "用量限額", "Usage limits"].contains(currentTitle) {
    let tab = try until(3, "usage_tab_missing") { findUsageTabRow(sw) }
    tab.press(1.0)
    if tab.role == "AXRow" {
      AXUIElementSetAttributeValue(tab, "AXSelected" as CFString, kCFBooleanTrue)
    }
    let _: Bool = try until(3, "usage_tab_switch_timeout") {
      guard let live = findGeminiSettingsWindow(app, excluding: beforeMain) else { return nil }
      let t = ax(live, "AXTitle") as? String ?? ""
      return ["用量限额", "用量限額", "Usage limits"].contains(t) ? true : nil
    }
  }

  let liveBeforeReload = try need(
    findGeminiSettingsWindow(app, excluding: beforeMain),
    "settings_window_missing")
  let previousUpdated = collectUsageTexts(liveBeforeReload).first(where: isUpdatedLine)
  var reloaded = false
  if let reloadBtn = findUsageReloadButton(liveBeforeReload) {
    reloadBtn.press(0.8)
    reloaded = true
    nap(0.45)
  }
  let settleDeadline = now + (reloaded ? 1.5 : 0)

  let texts: [String] = try until(6, "usage_content_timeout") {
    guard let live = findGeminiSettingsWindow(app, excluding: beforeMain) else {
      return nil
    }
    let collected = collectUsageTexts(live)
    let hasUsageContent = collected.contains(where: {
      parsePercentUsed($0) != nil
        || parseCreditsRemaining($0) != nil
        || $0.contains("无法加载使用情况信息")
        || $0.lowercased().contains("unable to load usage information")
    })
    guard hasUsageContent else { return nil }
    if reloaded {
      let currentUpdated = collected.first(where: isUpdatedLine)
      if currentUpdated != previousUpdated || now >= settleDeadline {
        return collected
      }
      return nil
    }
    return collected
  }
  return try parseUsageSnapshot(texts: texts, mode: mode, intervalSeconds: intervalSeconds)
}

enum IdleTurnDisposition: Equatable {
  case waiting
  case canceled
  case stalledStopped
}

func inspectIdleTurnDisposition(
  currentOnly: Bool,
  isCanceled: Bool,
  stopIfStalled: Bool,
  progressed: Bool
) -> IdleTurnDisposition {
  guard !currentOnly else { return .waiting }
  if isCanceled { return .canceled }
  if stopIfStalled && !progressed { return .stalledStopped }
  return .waiting
}

// A visit never sends a prompt. Only a verified ID + exact matching turn can be stopped or collected.
func inspectTurn(
  _ app: AX, _ r: Request, _ cid: String, currentOnly: Bool = false,
  allowFollowingTurns: Bool = false, managedRunningConversations: Set<String> = [],
  previousFingerprint: UInt64? = nil, stopIfStalled: Bool = false,
  allowAutoApprove: Bool = false, extraModels: [String] = [],
  recentWorkerPrompts: [String] = []
) throws -> Inspection {
  let start = try Screen(app)
  guard !currentOnly || start.current == cid else {
    throw Problem("select_matching_conversation_first")
  }
  let original = start.current
  let leavingRunning =
    start.button("stop_button") != nil && managedRunningConversations.contains(start.current)
  let live = try select(
    app, cid, from: start, leavingRunning: leavingRunning,
    recentWorkerPrompts: recentWorkerPrompts)
  defer { if !currentOnly { restore(app, cid, original) } }
  guard let prompt = r.prompt, live.current == cid else { throw Problem("conversation_changed") }
  let allRows = live.rows
  // Progressive walk: inspect only the tail 4 rows first to avoid walking tens of thousands of
  // old AX nodes on every poll; fall back to 12 rows only if the prompt is further up.
  var sampledRows = Array(allRows.suffix(4))
  var rows = sampledRows.map { $0.walk(16, limit: 2500) }
  var promptIndex = rows.lastIndex(where: { matchesPrompt($0, prompt) })
  if promptIndex == nil && allRows.count > 4 {
    sampledRows = Array(allRows.suffix(12))
    rows = sampledRows.map { $0.walk(18, limit: 8000) }
    promptIndex = rows.lastIndex(where: { matchesPrompt($0, prompt) })
  }
  guard let i = promptIndex else {
    let hasStop = live.button("stop_button") != nil
    if !currentOnly && !hasStop && canceled(r) {
      return .canceled(partialText: nil)
    }
    if !currentOnly && stopIfStalled {
      throw Problem(hasStop ? "stalled_timeout_stop_unconfirmed" : "stalled_timeout_check_gemini")
    }
    return .waiting(fingerprint: nil, hasStop: hasStop, pendingInput: nil)
  }
  let rawTail = rows.dropFirst(i + 1)
  let rawTailRoots = Array(sampledRows.dropFirst(i + 1))
  let tail: ArraySlice<[AX]>
  if allowFollowingTurns {
    tail = rawTail.prefix(while: { !isFollowingPromptRow($0) })
  } else {
    guard !rawTail.contains(where: isFollowingPromptRow) else {
      throw Problem("conversation_modified")
    }
    tail = rawTail
  }
  let tailRoots = Array(rawTailRoots.prefix(tail.count))
  let tailNodes = tail.joined().map(makeAnswerNode)
  if tail.joined().contains(where: { $0.id.hasPrefix("chat.failedTurnErr") }) {
    return .failed(
      error: "gemini_failed_turn",
      unconfirmed: true,
      partialText: extractPartialAssistantText(from: tailNodes))
  }
  var pendingInput: PendingUserInput? = nil
  if let questionCard = findInteractiveQuestionCard(in: live.pane) {
    // Interactive multiple-choice / custom-answer question card: NEVER auto-click even in YOLO mode.
    // Surface full question + options to the orchestrator so it can respond via answer_question.
    pendingInput = .question(
      questionCard.match.question,
      options: questionCard.match.formattedOptions,
      allowsCustomAnswer: questionCard.match.customInputNodeIndex != nil
    )
  } else if let pendingApproval = detectPendingApprovalCard(in: tailNodes) {
    pendingInput = .approval(pendingApproval)
    if allowAutoApprove && !currentOnly && canDrive(app),
      let rules = try? ApprovalRules.loadOrMigrate(),
      rules.autoApprovesGeminiCard(),
      let cardPrompt = findFirstGeminiPrompt(in: tailRoots)
    {
      if pressAndConfirmInlinePrompt(cardPrompt) {
        log(
          cardPrompt.kind == .permission
            ? "已自动放行在途会话中的 Gemini 权限确认卡片。"
            : "已自动放行在途会话中的 Gemini 命令确认卡片。")
        // Clicking "Continue" on a desktop extension card can immediately present Gemini's
        // in-app MCP connect consent sheet ("要关联到“Git”吗？" -> "关联"). Handle it right away.
        nap(0.35)
        _ = tryAutoApproveGeminiMCPConnectSheet(in: app)
        pendingInput = nil
        return .waiting(fingerprint: nil, hasStop: true, pendingInput: nil)
      }
    }
  }
  let fp = computeProgressFingerprint(totalRows: allRows.count, tailNodes: tailNodes)
  let progressed = previousFingerprint == nil || fp != previousFingerprint

  func clearReturnedWorkerDraft() {
    nap(0.3)
    guard let after = try? Screen(app), after.current == cid else { return }
    _ = clearExactWorkerDraft(app, expectedPrompt: prompt, removeAttachment: r.folder != nil)
  }

  func pressVerifiedStop(_ stop: AX, failureError: String) throws -> Bool {
    let confirmed = try Screen(app)
    let confirmedMatchesPrompt = confirmed.rows.suffix(12).contains {
      matchesPrompt($0.walk(18, limit: 8000), prompt)
    }
    guard confirmed.current == cid, confirmed.boxText.isEmpty, canDrive(app),
      confirmedMatchesPrompt, let button = confirmed.button("stop_button"),
      CFEqual(stop, button)
    else { return false }
    button.press()
    try until(4, failureError) {
      guard let q = try? Screen(app), q.current == cid, q.button("stop_button") == nil else {
        return nil as Bool?
      }
      return true
    }
    clearReturnedWorkerDraft()
    return true
  }

  let partialOutput = extractPartialAssistantText(from: tailNodes)
  if let stop = live.button("stop_button") {
    if !currentOnly && canceled(r) {
      if try pressVerifiedStop(stop, failureError: "stop_unconfirmed") {
        return .canceled(partialText: partialOutput)
      }
      return .waiting(fingerprint: fp, hasStop: true, pendingInput: pendingInput)
    }
    if !currentOnly && stopIfStalled && !progressed {
      if try pressVerifiedStop(stop, failureError: "stalled_timeout_stop_unconfirmed") {
        return .stalledStopped(partialText: partialOutput)
      }
      return .waiting(fingerprint: fp, hasStop: true, pendingInput: pendingInput)
    }
    return .waiting(fingerprint: fp, hasStop: true, pendingInput: pendingInput)
  }
  if pendingInput?.kind != .question && isGeminiSessionEndedCard(nodes: tailNodes) {
    return .failed(error: "gemini_session_ended", unconfirmed: false, partialText: partialOutput)
  }
  if pendingInput?.kind == .question {
    switch inspectIdleTurnDisposition(
      currentOnly: currentOnly,
      isCanceled: canceled(r),
      stopIfStalled: stopIfStalled,
      progressed: progressed
    ) {
    case .canceled:
      return .canceled(partialText: partialOutput)
    case .stalledStopped:
      return .stalledStopped(partialText: partialOutput)
    case .waiting:
      return .waiting(fingerprint: fp, hasStop: false, pendingInput: pendingInput)
    }
  }
  guard try findCompletedAnswerRow(live, prompt, allowFollowingTurns: allowFollowingTurns) != nil else {
    if pendingInput == nil && isGeminiSessionEndedCard(nodes: paneOverlayAnswerNodes(live)) {
      return .failed(error: "gemini_session_ended", unconfirmed: false, partialText: partialOutput)
    }
    switch inspectIdleTurnDisposition(
      currentOnly: currentOnly,
      isCanceled: canceled(r),
      stopIfStalled: stopIfStalled,
      progressed: progressed
    ) {
    case .canceled:
      return .canceled(partialText: partialOutput)
    case .stalledStopped:
      return .stalledStopped(partialText: partialOutput)
    case .waiting:
      return .waiting(fingerprint: fp, hasStop: false, pendingInput: pendingInput)
    }
  }
  nap(0.45)
  let final = try Screen(app)
  guard final.current == cid,
    var reply = try collectAnswer(app, final, prompt, allowFollowingTurns: allowFollowingTurns)
  else {
    return .waiting(fingerprint: fp, hasStop: false, pendingInput: pendingInput)
  }
  reply.actualModel = modelName(final.selector?.label ?? "", extraModels: extraModels)
  if let reportedLimit = parseGeminiTaskLimitReply(reply.text) {
    return .taskLimitExceeded(limit: reportedLimit)
  }
  if let quotaSummary = parseGeminiQuotaExhaustedReply(reply.text) {
    return .failed(
      error: "quota_exhausted: \(quotaSummary)", unconfirmed: false, partialText: nil)
  }
  if isGeminiServerErrorReply(reply.text) {
    throw Problem("gemini_server_error")
  }
  if r.expectImage == true && reply.images.isEmpty && reply.imageError == nil {
    reply.imageError = "image_not_found"
  }
  if r.expectVideo == true && reply.videos.isEmpty && reply.videoError == nil {
    reply.videoError = "video_not_found"
  }
  return .complete(reply)
}
