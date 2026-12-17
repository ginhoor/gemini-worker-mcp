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
    (ax(self, "AXDescription") as? String) ?? (ax(self, "AXTitle") as? String) ?? ""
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
  let end = now + timeout
  repeat {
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
}
func checkAX() throws -> AX {
  try require(AXIsProcessTrusted(), "accessibility_required")
  let p = try need(
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS").first,
    "open_gemini")
  let a = AXUIElementCreateApplication(p.processIdentifier)
  AXUIElementSetMessagingTimeout(a, 1.5)
  return a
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

@discardableResult
func restartGeminiAppGracefully() -> Bool {
  guard
    let running = NSRunningApplication.runningApplications(
      withBundleIdentifier: "com.google.GeminiMacOS"
    ).first
  else { return false }
  let oldPID = running.processIdentifier
  guard running.terminate() else { return false }
  let stopDeadline = now + 8.0
  while now < stopDeadline && !running.isTerminated {
    nap(0.25)
  }
  guard running.isTerminated else { return false }
  let proc = Process()
  proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
  proc.arguments = ["-g", "-b", "com.google.GeminiMacOS"]
  do {
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else { return false }
  } catch {
    return false
  }
  let startDeadline = now + 10.0
  while now < startDeadline {
    if let fresh = NSRunningApplication.runningApplications(
      withBundleIdentifier: "com.google.GeminiMacOS"
    ).first, fresh.processIdentifier != oldPID {
      return true
    }
    nap(0.25)
  }
  return false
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
  visibleSelectedIDs: [String]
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
  return ids.count == 1 ? ids[0] : nil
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
  let pane: AX, composer: AX, box: AX
  let outline: AX
  let newChatButton: AX?
  let current: String
  private let knownButtons: [String: AX]

  init(_ app: AX) throws {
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
    let newChat = controls.first {
      $0.role == "AXButton" && isNewChatButtonLabel($0.label)
    } ?? controls.first {
      $0.role == "AXButton" && $0.id != "sidebar_toggle" && !$0.id.hasPrefix("sidebar.conversation.")
    }
    var cached: [String: AX] = [:]
    if let newChat { cached["new"] = newChat }

    // Resolve current selection via AXSelectedRows (O(1)) without materializing off-screen rows.
    let newChatSelected = newChat?.selected == true
    var selectedRowIDs: [String] = []
    if let selectedRows = ax(outline, kAXSelectedRowsAttribute) as? [AX] {
      for row in selectedRows {
        if let btn = sidebarConversationButton(fromRow: row) {
          cached[btn.id] = btn.element
          if btn.selected { selectedRowIDs.append(btn.id) }
        }
      }
    }

    var visibleSelectedIDs: [String] = []
    if !newChatSelected && selectedRowIDs.isEmpty,
      let visibleRows = ax(outline, kAXVisibleRowsAttribute) as? [AX]
    {
      for row in visibleRows {
        if let btn = sidebarConversationButton(fromRow: row) {
          cached[btn.id] = btn.element
          if btn.selected { visibleSelectedIDs.append(btn.id) }
        }
      }
    }

    let resolvedCurrent = try need(
      resolveSidebarSelection(
        newChatSelected: newChatSelected,
        selectedRowIDs: selectedRowIDs,
        visibleSelectedIDs: visibleSelectedIDs
      ), "ambiguous_selection")

    guard let resolved = resolveComposerPanel(in: right) else {
      throw Problem("composer_not_ready")
    }
    self.outline = outline
    self.newChatButton = newChat
    self.knownButtons = cached
    self.current = resolvedCurrent
    box = resolved.box
    composer = resolved.panel
    pane = right
  }

  var sidebarRowCount: Int { axOutlineRowCount(outline) }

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
  var controls: [AX] { composer.children }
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
    try require(ax(box, "AXValue") as? String == "", "draft_present")
    try require(
      (leavingRunning || button("stop_button") == nil) && button("send_button") == nil,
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

let builtInModelNames = ["hydrogen", "neon", "carbon"]

func isNewChatButtonLabel(_ label: String) -> Bool {
  let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
  return [
    "发起新对话", "發起新對話", "新对话", "新對話",
    "New chat", "Start new chat",
    "新しいチャット", "새 채팅", "Neuer Chat", "Nouveau chat", "Nuevo chat",
  ].contains(trimmed)
}

func isThinkingSubmenuLabel(_ label: String) -> Bool {
  let lower = label.lowercased()
  return label.contains("思考等级") || label.contains("思考等級") || lower.contains("thinking")
}

func normalizeModelSlug(_ raw: String) -> String {
  var v = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  for prefix in ["gemini ", "4 ", "3 "] {
    if v.hasPrefix(prefix) {
      v = String(v.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }
  return v
}

func modelName(_ s: String, extraModels: [String] = []) -> String? {
  let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty, !isThinkingSubmenuLabel(trimmed) else { return nil }
  let v = trimmed.lowercased()
  if v.hasPrefix("自动") || v.hasPrefix("自動") || v.hasPrefix("auto") { return "auto" }
  let candidates = extraModels.map(normalizeModelSlug).filter { !$0.isEmpty } + builtInModelNames
  if let known = candidates.first(where: { v.contains($0) }) {
    return known
  }
  // Fallback for future/custom Gemini models not yet in the built-in list.
  let slug = normalizeModelSlug(trimmed)
  guard !slug.isEmpty, slug.count <= 64 else { return nil }
  return slug
}
func levelName(_ s: String) -> String? {
  let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
  let lower = trimmed.lowercased()
  for (name, cns) in [("low", ["低"]), ("medium", ["中"]), ("high", ["高"])] {
    if cns.contains(where: { trimmed.hasPrefix($0) }) || lower.hasPrefix(name) { return name }
  }
  return nil
}
func choices(_ btn: AX) -> [AX] {
  btn.children.filter { $0.role == "AXPopover" }.flatMap { $0.children }.flatMap { $0.children }
    .filter { $0.role == "AXButton" }
}
func selectModel(_ s: Screen, _ model: String, _ level: String?, extraModels: [String] = []) throws {
  let selector = try need(s.selector, "model_picker_missing")
  let wanted = normalizeModelSlug(model)
  func models() throws -> [AX] {
    selector.press()
    return try until(2, "model_menu_missing") {
      let m = choices(selector)
      return m.isEmpty ? nil : m
    }
  }
  if modelName(selector.label, extraModels: extraModels) != wanted {
    let options = try models()
    guard let option = options.first(where: {
      modelName($0.label, extraModels: extraModels) == wanted
        || normalizeModelSlug($0.label) == wanted
        || $0.label.lowercased().contains(wanted)
    }) else {
      options.first { $0.selected }?.press()
      throw Problem("model_unavailable")
    }
    option.press()
    try until(3, "model_not_applied") {
      let current = modelName(selector.label, extraModels: extraModels)
      return (current == wanted || selector.label.lowercased().contains(wanted))
        && selector.children.isEmpty ? true : nil
    }
  }
  if let level {
    for pass in 0...1 {
      let options = try models()
      guard
        let sub = options.first(where: { isThinkingSubmenuLabel($0.label) })
      else {
        options.first { $0.selected }?.press()
        throw Problem("thinking_unavailable")
      }
      sub.press()
      let levels: [AX] = try until(2, "thinking_menu_missing") {
        let c = choices(sub)
        return c.isEmpty ? nil : c
      }
      guard let option = levels.first(where: { levelName($0.label) == level }) else {
        levels.first { $0.selected }?.press()
        throw Problem("thinking_unavailable")
      }
      let already = option.selected
      option.press()
      try until(2, "thinking_menu_still_open") { selector.children.isEmpty ? true : nil }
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
func containsSelection(_ s: Screen) -> Bool {
  s.controls.contains { isRemoveSelectionLabel($0.label) }
}
func connectedFolderPath(_ item: String) -> String? {
  guard item == "~" || item.hasPrefix("~/") || item.hasPrefix("/") else { return nil }
  let path = (item as NSString).expandingTildeInPath
  let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
  return canonical == "/" ? nil : canonical
}
func attach(_ app: AX, _ s: Screen, _ path: String) throws {
  let btn = try need(folderButton(s), "folder_button_missing")
  btn.press(0.35)
  let menu: AX = try until(3, "folder_menu_missing") { s.controls.first { $0.role == "AXMenu" } }
  var matches: [AX] = []
  for item in menu.walk(5, limit: 1500) where item.role == "AXMenuItem" {
    let paths = item.children.filter { $0.role == "AXStaticText" }.map { $0.text }
    if paths.contains(where: { connectedFolderPath($0) == path }) {
      matches.append(item)
    }
  }
  guard matches.count == 1 else {
    AXUIElementPerformAction(menu, "AXCancel" as CFString)
    throw Problem(
      L(
        "folder_not_connected: Task → 文件夹 → 添加新文件夹，首次授权后移除草稿中的选择，再重试",
        "folder_not_connected: In Gemini (Task → Folder → Add new folder), authorize the directory once, remove the draft chip, then retry"
      ))
  }
  matches[0].press()
  AXUIElementPerformAction(menu, "AXCancel" as CFString)
  let _: Bool = try until(3, "folder_not_applied") { () -> Bool? in
    guard let live = try? Screen(app), hasFolder(live, path),
      !live.controls.contains(where: { $0.role == "AXMenu" })
    else { return nil }
    return true
  }
}
func hasFolder(_ s: Screen, _ path: String) -> Bool {
  let name = URL(fileURLWithPath: path).lastPathComponent
  return containsSelection(s) && s.controls.contains { $0.role == "AXButton" && $0.label == name }
}
func select(_ app: AX, _ target: String, from s: Screen, leavingRunning: Bool = false) throws
  -> Screen
{
  if target == s.current {
    if target == "new" && containsSelection(s) {
      try s.idle(leavingRunning: leavingRunning)
      try require(canDrive(app), "user_interacting")
      guard let remove = s.controls.first(where: { isRemoveSelectionLabel($0.label) }) else {
        throw Problem("attachment_remove_unavailable")
      }
      remove.press(0.35)
      return try until(4, "attachment_remove_failed") {
        guard let clean = try? Screen(app), clean.current == "new", !containsSelection(clean)
        else { return nil }
        return clean
      }
    }
    return s
  }
  try s.idle(leavingRunning: leavingRunning)
  try require(canDrive(app), "user_interacting")
  try require(!containsSelection(s) || s.current != "new", "existing_attachment")
  for attempt in 0...1 {
    let live = attempt == 0 ? s : ((try? Screen(app)) ?? s)
    if live.current == target { return live }
    if attempt > 0 {
      try live.idle(leavingRunning: leavingRunning)
      try require(canDrive(app), "user_interacting")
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

private func isFollowingPromptRow(_ row: [AX]) -> Bool {
  let nodes = row.map { AnswerNode(role: $0.role, id: $0.id, label: $0.label, text: $0.text) }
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
  let tailAnswerNodes = tail.joined().map {
    AnswerNode(role: $0.role, id: $0.id, label: $0.label, text: $0.text)
  }
  if detectPendingApprovalCard(in: tailAnswerNodes) != nil {
    return nil
  }
  if s.button("stop_button") == nil {
    if isGeminiSessionEndedCard(nodes: tailAnswerNodes) {
      throw Problem("gemini_session_ended")
    }
  }
  guard s.button("stop_button") == nil,
    let row = tail.last(where: { nodes in
      nodes.contains(where: { isResponseCopyButton(id: $0.id, label: $0.label) })
        || !GeminiImageCapture.cards(in: nodes).isEmpty
    })
  else { return nil }
  return row
}

// Read-only check used for followup verification and fallback extraction without touching the pasteboard.
func answer(_ s: Screen, _ prompt: String, allowFollowingTurns: Bool = false) throws -> String? {
  guard let row = try findCompletedAnswerRow(s, prompt, allowFollowingTurns: allowFollowingTurns) else {
    return nil
  }
  let answerNodes = row.map { AnswerNode(role: $0.role, id: $0.id, label: $0.label, text: $0.text) }
  if !GeminiImageCapture.cards(in: row).isEmpty { return extractAnswerText(from: answerNodes) ?? "" }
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

// Collect Markdown and images independently. A completed image-only turn is valid.
func collectAnswer(_ app: AX, _ s: Screen, _ prompt: String, allowFollowingTurns: Bool = false)
  throws -> CollectedReply?
{
  guard let row = try findCompletedAnswerRow(s, prompt, allowFollowingTurns: allowFollowingTurns),
    let root = row.first else { return nil }
  let cards = GeminiImageCapture.cards(in: row)
  let copy = row.last(where: { isResponseCopyButton(id: $0.id, label: $0.label) })
  func fallbackText() -> String? {
    let nodes = row.map { AnswerNode(role: $0.role, id: $0.id, label: $0.label, text: $0.text) }
    return extractAnswerText(from: nodes)
  }
  if cards.isEmpty {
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
  GeminiImageCapture.collect(cards, root: root, into: &reply) {
    guard let live = try? Screen(app), live.current == s.current, live.button("stop_button") == nil
    else { return false }
    return live.rows.contains { CFEqual($0, root) }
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
    guard live.current == cid, live.box.text.isEmpty else { return false }
    if let back = try? select(app, original, from: live, leavingRunning: true),
      back.current == original
    {
      return true
    }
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
    if tryAutoClearReturnedWorkerDraft(app, recentWorkerPrompts: recentWorkerPrompts) {
      let cleaned = try Screen(app)
      try require(cleaned.current == screen.current, "context_changed")
      try cleaned.idle(leavingRunning: leavingRunning)
      return cleaned
    }
    throw e
  }
}

func dispatchTurn(
  _ r: Request, _ app: AX, _ start: Screen, leavingRunning: Bool = false,
  extraModels: [String] = [],
  recentWorkerPrompts: [String] = [],
  sending: () throws -> Void
) throws
  -> String
{
  let prompt = try need(r.prompt, "prompt_required")
  try require(canDrive(app), "user_interacting")
  let readyStart = try ensureIdleScreen(
    app, start, leavingRunning: leavingRunning, recentWorkerPrompts: recentWorkerPrompts)
  let mode = try need(r.mode, "mode_required")
  let model = normalizeModelSlug(try need(r.model, "model_required"))
  let dest = r.conversation ?? "new"
  var s = try select(app, dest, from: readyStart, leavingRunning: leavingRunning)
  s = try ensureIdleScreen(app, s, recentWorkerPrompts: recentWorkerPrompts)
  let existing: Set<String> = dest == "new" ? s.visibleConversationIDs() : []
  if dest == "new" {
    try require(!containsSelection(s), "existing_attachment")
    if s.mode != mode {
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
    try selectModel(s, model, r.thinking, extraModels: extraModels)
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
  func validate(_ screen: Screen) throws {
    try require(screen.current == dest && (dest != "new" || screen.mode == mode), "context_changed")
    let currentLabel = screen.selector?.label ?? ""
    let currentModel = modelName(currentLabel, extraModels: extraModels)
    try require(
      currentModel == model || currentLabel.lowercased().contains(model), "model_changed")
    if let f = r.folder {
      try require(hasFolder(screen, f), "folder_changed")
    } else {
      try require(!containsSelection(screen), "unexpected_attachment")
    }
    try require(!canceled(r), "canceled_before_send")
  }
  s = try Screen(app)
  s = try ensureIdleScreen(app, s, recentWorkerPrompts: recentWorkerPrompts)
  try validate(s)
  let before = s.rows.count
  var wrotePrompt = false
  var didPressSend = false
  defer {
    if wrotePrompt && !didPressSend {
      clearExactWorkerDraft(
        app, expectedPrompt: prompt, removeAttachment: dest == "new" && r.folder != nil)
    }
  }
  try require(
    AXUIElementSetAttributeValue(s.box, "AXValue" as CFString, prompt as CFString) == .success,
    "input_failed")
  wrotePrompt = true
  nap()
  let ready: Screen = try until(3, "cannot_verify_input") {
    guard let screen = try? Screen(app), screen.box.text == prompt,
      screen.button("send_button") != nil
    else { return nil }
    return screen
  }
  try validate(ready)
  let send = try need(ready.button("send_button"), "send_missing")
  try require(ax(send, "AXEnabled") as? Bool == true && ready.box.text == prompt, "send_not_ready")
  try require(canDrive(app), "user_interacting")
  try sending()
  didPressSend = true
  send.press()
  nap(0.35)
  let active: Screen = try until(16, "send_unconfirmed_do_not_resend") {
    guard let live = try? Screen(app), live.current != "new",
      dest == "new" ? !existing.contains(live.current) : live.current == dest,
      live.box.text.isEmpty, live.rows.count > before || live.button("stop_button") != nil,
      matchesPrompt(latest(live), prompt)
    else { return nil }
    return live
  }
  return active.current
}

enum Inspection {
  case waiting(fingerprint: UInt64?, hasStop: Bool, awaitingApproval: String? = nil)
  case canceled
  case stalledStopped
  case complete(CollectedReply)
}

/// Detect a pending inline Gemini approval/permission card (e.g., "Run command",
/// folder/app access consent, or Python package download consent) inside turn tail nodes.
func detectPendingApprovalCard(in nodes: [AnswerNode]) -> String? {
  guard
    let allowIdx = nodes.lastIndex(where: {
      isGeminiAllowButton(role: $0.role, identifier: $0.id, label: $0.label)
    })
  else { return nil }
  // Never treat a turn that already emitted a completed response copy button after the button as pending.
  if nodes[allowIdx...].contains(where: { isResponseCopyButton(id: $0.id, label: $0.label) }) {
    return nil
  }
  let allowNode = nodes[allowIdx]
  let low = max(0, allowIdx - 14)
  let high = min(nodes.count - 1, allowIdx + 14)
  let hasNearbyNegative = (low...high).contains { idx in
    idx != allowIdx
      && isGeminiNegativeButton(
        role: nodes[idx].role, identifier: nodes[idx].id, label: nodes[idx].label)
  }
  guard hasNearbyNegative || allowButtonIDs.contains(allowNode.id) else { return nil }

  let titleSearchLow = max(0, allowIdx - 18)
  let ignoredTailTexts: Set<String> = [
    "了解详情", "瞭解詳情", "learn more", "开源许可", "開源許可", "open source licenses",
    "正在等待输入", "正在等待輸入", "waiting for input",
  ]
  var candidates: [String] = []
  for idx in titleSearchLow..<allowIdx {
    let n = nodes[idx]
    guard n.role == "AXHeading" || n.role == "AXStaticText" else { continue }
    let raw = (!n.text.isEmpty ? n.text : n.label).trimmingCharacters(in: .whitespacesAndNewlines)
    guard raw.count >= 2, raw.count <= 220 else { continue }
    let lower = raw.lowercased()
    if allowButtonLabels.contains(lower) || negativeButtonLabels.contains(lower)
      || ignoredTailTexts.contains(lower)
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
      || $0.lowercased().contains("allow ") || $0.lowercased().contains("grant ")
      || $0.lowercased().contains("permission") || $0.lowercased().contains("download")
  }) {
    return question.count > 160 ? String(question.prefix(160)) + "…" : question
  }
  if let heading = candidates.last(where: { $0.count >= 4 && $0.count <= 120 }) {
    return heading
  }
  return "Gemini approval required"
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
    if CFEqual(child, s.composer) || child.role == "AXScrollArea" || child.role == "AXOutline" {
      continue
    }
    for n in child.walk(8, limit: 160) {
      result.append(AnswerNode(role: n.role, id: n.id, label: n.label, text: n.text))
    }
  }
  return result
}

func shouldAutoClearReturnedDraft(composerText: String, jobPrompt: String) -> Bool {
  let draft = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
  let expected = jobPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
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
  guard let live = try? Screen(app) else { return false }
  let existingDraft = ax(live.box, "AXValue") as? String ?? ""
  guard shouldAutoClearReturnedDraft(composerText: existingDraft, jobPrompt: expectedPrompt) else {
    return false
  }
  guard AXUIElementSetAttributeValue(live.box, "AXValue" as CFString, "" as CFString) == .success
  else {
    return false
  }
  let cleared: Bool =
    (try? until(2, "draft_clear_failed") {
      guard let cur = try? Screen(app), (ax(cur.box, "AXValue") as? String ?? "").isEmpty else {
        return nil as Bool?
      }
      return true
    }) ?? false
  guard cleared else { return false }
  if removeAttachment, let cur = try? Screen(app), containsSelection(cur),
    let remove = cur.controls.first(where: { isRemoveSelectionLabel($0.label) })
  {
    remove.press(0.35)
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
  guard !recentWorkerPrompts.isEmpty, canDrive(app), let live = try? Screen(app) else {
    return false
  }
  let existingDraft = ax(live.box, "AXValue") as? String ?? ""
  guard
    let matched = findMatchingWorkerDraftPrompt(
      composerText: existingDraft, recentWorkerPrompts: recentWorkerPrompts)
  else {
    return false
  }
  return clearExactWorkerDraft(
    app, expectedPrompt: matched, removeAttachment: live.current == "new")
}

struct ClearReport: Encodable {
  var unminimized = false
  var closedMenus = 0
  var clearedDraft = false
  var removedAttachments = 0
  var current = ""
}

// Clear only user-authorized unsent composer state; never press send or auto-approve system sheets.
func clearComposer(_ app: AX) throws -> ClearReport {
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
  var s = try Screen(app)
  report.current = s.current
  for menu in s.controls where menu.role == "AXMenu" {
    AXUIElementPerformAction(menu, "AXCancel" as CFString)
    report.closedMenus += 1
  }
  if let selector = s.selector, !selector.children.isEmpty {
    AXUIElementPerformAction(selector, "AXCancel" as CFString)
    for pop in selector.children where pop.role == "AXPopover" {
      AXUIElementPerformAction(pop, "AXCancel" as CFString)
    }
    report.closedMenus += 1
  }
  if report.closedMenus > 0 {
    nap(0.25)
    s = try Screen(app)
  }
  let existingText = ax(s.box, "AXValue") as? String ?? ""
  if !existingText.isEmpty {
    try require(
      AXUIElementSetAttributeValue(s.box, "AXValue" as CFString, "" as CFString) == .success,
      "draft_clear_failed")
    nap(0.2)
    let _: Bool = try until(3, "draft_clear_failed") {
      guard let live = try? Screen(app), (ax(live.box, "AXValue") as? String ?? "").isEmpty else {
        return nil
      }
      return true
    }
    report.clearedDraft = true
    s = try Screen(app)
  }
  for _ in 0..<5 {
    guard containsSelection(s) else { break }
    guard let remove = s.controls.first(where: { isRemoveSelectionLabel($0.label) }) else {
      throw Problem("attachment_remove_unavailable")
    }
    let beforeCount = s.controls.filter { isRemoveSelectionLabel($0.label) }.count
    remove.press(0.35)
    s = try until(4, "attachment_remove_failed") {
      guard let live = try? Screen(app) else { return nil }
      let afterCount = live.controls.filter { isRemoveSelectionLabel($0.label) }.count
      return afterCount < beforeCount ? live : nil
    }
    report.removedAttachments += 1
  }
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
  "个性化", "个性化智能服务", "Personalization", "浏览器", "Browser",
  "调试", "Debug", "任务", "Tasks", "Speak to Window",
  "Gemini 的声音", "Gemini’s voice", "Gemini's voice",
  "你的虚拟形象", "Your avatar",
]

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

func geminiMainWindows(_ app: AX) -> [AX] {
  let ws = ax(app, "AXWindows") as? [AX] ?? []
  return ws.filter { !isGeminiSettingsWindow($0) }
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
  allowAutoApprove: Bool = false
) throws -> Inspection {
  let start = try Screen(app)
  guard !currentOnly || start.current == cid else {
    throw Problem("select_matching_conversation_first")
  }
  let original = start.current
  let leavingRunning =
    start.button("stop_button") != nil && managedRunningConversations.contains(start.current)
  let live = try select(app, cid, from: start, leavingRunning: leavingRunning)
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
      return .canceled
    }
    if !currentOnly && stopIfStalled {
      throw Problem(hasStop ? "stalled_timeout_stop_unconfirmed" : "stalled_timeout_check_gemini")
    }
    return .waiting(fingerprint: nil, hasStop: hasStop, awaitingApproval: nil)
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
  if tail.joined().contains(where: { $0.id.hasPrefix("chat.failedTurnErr") }) {
    throw Problem("gemini_failed_turn")
  }
  let tailNodes = tail.joined().map {
    AnswerNode(role: $0.role, id: $0.id, label: $0.label, text: $0.text)
  }
  var pendingApproval = detectPendingApprovalCard(in: tailNodes)
  if pendingApproval != nil && allowAutoApprove && !currentOnly && canDrive(app),
    let rules = try? ApprovalRules.loadOrMigrate(), rules.allowsEverything,
    let cardPrompt = findFirstGeminiPrompt(in: tailRoots),
    let reviewText = cardPrompt.reviewText,
    rules.autoApprovesUnderYolo(reviewText, isLocalScript: false)
  {
    if pressAndConfirmInlinePrompt(cardPrompt, expectedText: reviewText) {
      log(
        cardPrompt.kind == .permission
          ? "已自动放行在途会话中的 Gemini 权限确认卡片。"
          : "已自动放行在途会话中的 Gemini 命令确认卡片。")
      pendingApproval = nil
      return .waiting(fingerprint: nil, hasStop: true, awaitingApproval: nil)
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
    guard confirmed.current == cid, confirmed.box.text.isEmpty, canDrive(app),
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

  if let stop = live.button("stop_button") {
    if !currentOnly && canceled(r) {
      if try pressVerifiedStop(stop, failureError: "stop_unconfirmed") {
        return .canceled
      }
      return .waiting(fingerprint: fp, hasStop: true, awaitingApproval: pendingApproval)
    }
    if !currentOnly && stopIfStalled && !progressed {
      if try pressVerifiedStop(stop, failureError: "stalled_timeout_stop_unconfirmed") {
        return .stalledStopped
      }
      return .waiting(fingerprint: fp, hasStop: true, awaitingApproval: pendingApproval)
    }
    return .waiting(fingerprint: fp, hasStop: true, awaitingApproval: pendingApproval)
  }
  if isGeminiSessionEndedCard(nodes: tailNodes) {
    throw Problem("gemini_session_ended")
  }
  guard try findCompletedAnswerRow(live, prompt, allowFollowingTurns: allowFollowingTurns) != nil else {
    if pendingApproval == nil && isGeminiSessionEndedCard(nodes: paneOverlayAnswerNodes(live)) {
      throw Problem("gemini_session_ended")
    }
    switch inspectIdleTurnDisposition(
      currentOnly: currentOnly,
      isCanceled: canceled(r),
      stopIfStalled: stopIfStalled,
      progressed: progressed
    ) {
    case .canceled:
      return .canceled
    case .stalledStopped:
      return .stalledStopped
    case .waiting:
      return .waiting(fingerprint: fp, hasStop: false, awaitingApproval: pendingApproval)
    }
  }
  nap(0.45)
  let final = try Screen(app)
  guard final.current == cid,
    var reply = try collectAnswer(app, final, prompt, allowFollowingTurns: allowFollowingTurns)
  else {
    return .waiting(fingerprint: fp, hasStop: false, awaitingApproval: pendingApproval)
  }
  if isGeminiServerErrorReply(reply.text) {
    throw Problem("gemini_server_error")
  }
  if r.expectImage == true && reply.images.isEmpty && reply.imageError == nil {
    reply.imageError = "image_not_found"
  }
  return .complete(reply)
}
