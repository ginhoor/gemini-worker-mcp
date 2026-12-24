import AppKit
import ApplicationServices
import os

let axLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? defaultBundleID, category: "Accessibility")

let geminiBundleID = "com.google.GeminiMacOS"
let alwaysAllowButtonIDs: Set<String> = [
    "tab_stop_始终允许", "tab_stop_始終允許", "tab_stop_总是允许", "tab_stop_總是允許",
    "tab_stop_Always allow", "tab_stop_Always Allow", "tab_stop_常に許可",
]
let alwaysAllowButtonLabels: Set<String> = [
    "始终允许", "始終允許", "总是允许", "總是允許", "一直允许", "永遠允許",
    "always allow", "常に許可", "いつも許可",
]
let allowButtonIDs: Set<String> = [
    "tab_stop_允许", "tab_stop_允許", "tab_stop_Allow", "tab_stop_許可",
    "tab_stop_允许一次", "tab_stop_允許一次", "tab_stop_Allow once", "tab_stop_Allow Once",
    "tab_stop_1回だけ許可", "tab_stop_今回のみ許可",
]
let allowButtonLabels: Set<String> = [
    "允许", "允許", "allow", "許可",
    "允许一次", "允許一次", "allow once", "1回だけ許可", "今回のみ許可", "一度だけ許可",
    "允许此会话", "允許此會話", "本次会话允许", "本次會話允許", "仅本次允许", "僅本次允許",
    "allow for this session", "allow this session", "allow for session",
]
let pairedConfirmButtonIDs: Set<String> = [
    "tab_stop_继续", "tab_stop_繼續", "tab_stop_Continue", "tab_stop_続行", "tab_stop_続ける",
    "tab_stop_连接", "tab_stop_連線", "tab_stop_Connect", "tab_stop_接続",
    "tab_stop_关联", "tab_stop_關聯", "tab_stop_連結", "tab_stop_Link",
]
let pairedConfirmButtonLabels: Set<String> = [
    "继续", "繼續", "continue", "続行", "続ける",
    "连接", "連線", "connect", "接続",
    "关联", "關聯", "連結", "link",
]
private let mcpConnectSheetPositiveLabels: Set<String> = [
    "关联", "關聯", "連結", "连接", "連線", "connect", "link", "接続",
]
private let mcpConnectSheetCancelLabels: Set<String> = [
    "取消", "cancel", "キャンセル", "not now", "暂不", "暫不",
]
private let commandDenyButtonIDs: Set<String> = ["tab_stop_拒绝", "tab_stop_拒絕", "tab_stop_Deny", "tab_stop_拒否"]
private let commandDenyButtonLabels: Set<String> = ["拒绝", "拒絕", "deny", "拒否"]
let negativeButtonIDs: Set<String> = [
    "tab_stop_拒绝", "tab_stop_拒絕", "tab_stop_Deny", "tab_stop_拒否",
    "tab_stop_不允许", "tab_stop_不允許", "tab_stop_取消", "tab_stop_Cancel",
    "tab_stop_Don't allow", "tab_stop_Don’t allow", "tab_stop_Do not allow",
    "tab_stop_Disallow", "tab_stop_Decline", "tab_stop_キャンセル", "tab_stop_許可しない",
    "tab_stop_Not now", "tab_stop_暂不", "tab_stop_暫不", "tab_stop_暂时不要", "tab_stop_暫時不要",
    "tab_stop_稍后再说", "tab_stop_稍後再說", "tab_stop_今はしない", "tab_stop_後で",
]
let negativeButtonLabels: Set<String> = [
    "拒绝", "拒絕", "deny", "拒否",
    "不允许", "不允許", "don't allow", "don’t allow", "do not allow", "disallow", "decline",
    "取消", "cancel", "キャンセル", "許可しない",
    "not now", "暂不", "暫不", "暂时不要", "暫時不要", "稍后再说", "稍後再說", "今はしない", "後で",
]
let commandTitles: Set<String> = ["运行命令", "執行命令", "Run command", "コマンドを実行"]
private let inlineCommandLabels: Set<String> = ["命令", "Command", "コマンド"]
private let ignoredPermissionCardTexts: Set<String> = [
    "了解详情", "瞭解詳情", "learn more", "开源许可", "開源許可", "open source licenses",
    "查看权限", "查看權限", "view permissions", "manage permissions",
    "正在等待输入", "正在等待輸入", "waiting for input",
]
private let recentConversationRowCount = 8

private let trailingShortcutSuffixPattern = try! NSRegularExpression(
    pattern: #"(?:(?:[\s,，·•/|()]+(?:esc|escape|return|enter|(?:(?:shift|cmd|command|ctrl|control|opt|option|alt)\s*\+?\s*)+(?:return|enter|esc|escape)|[⌘⌃⌥⇧]+[↵↩⏎⎋]?|[↵↩⏎⎋]+)\)?)|(?:[⌘⌃⌥⇧]+[↵↩⏎⎋]+|[⌘⌃⌥⇧]+|[↵↩⏎⎋]+))$"#,
    options: [.caseInsensitive]
)
private let pureShortcutHintPattern = try! NSRegularExpression(
    pattern: #"^(?:esc|escape|return|enter|(?:(?:shift|cmd|command|ctrl|control|opt|option|alt)\s*\+?\s*)+(?:return|enter|esc|escape)|[\s,，·•/+⌘⌃⌥⇧↵↩⏎⎋]+)$"#,
    options: [.caseInsensitive]
)

/// Normalize an inline Gemini action button label by lowercasing and stripping trailing
/// keyboard shortcut badges (e.g., "继续 ⌘↵", "始终允许 ⇧⌘↵", "Not now Esc").
func normalizeGeminiActionButtonLabel(_ raw: String) -> String {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !text.isEmpty else { return "" }
    for _ in 0..<6 {
        let range = NSRange(text.startIndex..., in: text)
        let stripped = trailingShortcutSuffixPattern.stringByReplacingMatches(
            in: text, options: [], range: range, withTemplate: ""
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped == text { break }
        text = stripped
        if text.isEmpty { break }
    }
    return text
}

func isKeyboardShortcutHintText(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 24 else { return false }
    let range = NSRange(trimmed.startIndex..., in: trimmed)
    return pureShortcutHintPattern.firstMatch(in: trimmed, options: [], range: range) != nil
}

func isGeminiAlwaysAllowButton(role: String, identifier: String, label: String) -> Bool {
    guard role == kAXButtonRole else { return false }
    if alwaysAllowButtonIDs.contains(identifier) { return true }
    let normalized = normalizeGeminiActionButtonLabel(label)
    return !normalized.isEmpty && alwaysAllowButtonLabels.contains(normalized)
}

func isGeminiAllowButton(role: String, identifier: String, label: String) -> Bool {
    guard role == kAXButtonRole else { return false }
    if allowButtonIDs.contains(identifier) { return true }
    let normalized = normalizeGeminiActionButtonLabel(label)
    return !normalized.isEmpty && allowButtonLabels.contains(normalized)
}

func isGeminiPairedConfirmButton(role: String, identifier: String, label: String) -> Bool {
    guard role == kAXButtonRole else { return false }
    if pairedConfirmButtonIDs.contains(identifier) { return true }
    let normalized = normalizeGeminiActionButtonLabel(label)
    return !normalized.isEmpty && pairedConfirmButtonLabels.contains(normalized)
}

func isGeminiApprovalPositiveButton(role: String, identifier: String, label: String) -> Bool {
    isGeminiAlwaysAllowButton(role: role, identifier: identifier, label: label)
        || isGeminiAllowButton(role: role, identifier: identifier, label: label)
        || isGeminiPairedConfirmButton(role: role, identifier: identifier, label: label)
}

func isGeminiStrongAllowID(_ identifier: String) -> Bool {
    allowButtonIDs.contains(identifier) || alwaysAllowButtonIDs.contains(identifier)
}

func isGeminiNegativeButton(role: String, identifier: String, label: String) -> Bool {
    guard role == kAXButtonRole else { return false }
    if negativeButtonIDs.contains(identifier) { return true }
    let normalized = normalizeGeminiActionButtonLabel(label)
    return !normalized.isEmpty && negativeButtonLabels.contains(normalized)
}

func isGeminiCommandDenyButton(role: String, identifier: String, label: String) -> Bool {
    guard role == kAXButtonRole else { return false }
    if commandDenyButtonIDs.contains(identifier) { return true }
    let normalized = normalizeGeminiActionButtonLabel(label)
    return !normalized.isEmpty && commandDenyButtonLabels.contains(normalized)
}

func collectAXButtonTexts(from children: [AXUIElement], maxDepth: Int = 2, limit: Int = 8) -> [String] {
    var result: [String] = []
    var stack: [(AXUIElement, Int)] = children.prefix(limit).reversed().map { ($0, 0) }
    var visited = 0
    while let (element, depth) = stack.popLast(), visited < limit {
        visited += 1
        for attribute in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let text = axValue(element, attribute) as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    result.append(trimmed)
                    break
                }
            }
        }
        if depth < maxDepth, let next = axValue(element, kAXChildrenAttribute) as? [AXUIElement], !next.isEmpty {
            for child in next.prefix(limit).reversed() {
                stack.append((child, depth + 1))
            }
        }
    }
    return result
}
let readOnlyCommands = ["/usr/bin/true", "/bin/pwd", "/usr/bin/uname -m"]
let defaultReadOnlyCommands = Set(readOnlyCommands)
let defaultADBSDKRoots: Set<String> = ["Library/Android/sdk", "android-sdk"]

func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else {
        return nil
    }
    return result
}

private func axChildTail(_ element: AXUIElement, limit: Int) -> [AXUIElement]? {
    var count = 0
    let attribute = kAXChildrenAttribute as CFString
    if AXUIElementGetAttributeValueCount(element, attribute, &count) == .success {
        if count == 0 { return [] }
        var result: CFArray?
        if AXUIElementCopyAttributeValues(element, attribute, max(0, count - limit), limit, &result) == .success,
           let children = result as? [AXUIElement] {
            return children
        }
    }
    guard let children = axValue(element, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
    return Array(children.suffix(limit))
}

func log(_ message: String) {
    WorkerLogger.info(message)
}

func allowsReadOnlyCommand(_ command: String?, allowed: Set<String> = defaultReadOnlyCommands) -> Bool {
    guard let command else { return false }
    if allowed.contains(command) { return true }

    let parts = diagnosticCommandParts(command)
    guard parts.count > 1 else { return false }
    return parts.allSatisfy(allowed.contains)
}

func diagnosticCommandParts(_ command: String) -> [String] {
    let separatorSpacing = CharacterSet(charactersIn: " \t")
    let separators = #"(?:&&|;)(?:[ \t]*\n)*|(?:\n[ \t]*)+"#
    return command.replacingOccurrences(of: separators, with: ";", options: .regularExpression)
        .split(separator: ";", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: separatorSpacing) }
}

func approvalCommandParts(_ command: String, sdkRoots: Set<String>) -> [String] {
    let parts = diagnosticCommandParts(command)
    var grouped: [String] = []
    var index = 0
    while index < parts.count {
        let part = parts[index]
        // Treat known SDK setup statements and their ADB operation as one unit.
        if part.hasPrefix("export "), index + 5 <= parts.count {
            let setupAndADB = parts[index..<(index + 5)].joined(separator: "\n")
            if adbConnection(setupAndADB, sdkRoots: sdkRoots) != nil ||
                adbDeviceListCommand(setupAndADB, sdkRoots: sdkRoots) != nil {
                grouped.append(setupAndADB)
                index += 5
                continue
            }
        }
        grouped.append(part)
        index += 1
    }
    return grouped
}

func canRememberCommand(_ command: String) -> Bool {
    if localDiagnosticOperation(command) != nil { return true }

    let words = command.split(separator: " ", omittingEmptySubsequences: false)
    guard words.count >= 4, words[0] == "adb", words[1] == "-s" else { return false }
    let endpoint = words[2].split(separator: ":", omittingEmptySubsequences: false)
    guard endpoint.count == 2, endpoint[1].utf8.allSatisfy({ (48...57).contains($0) }),
          let port = UInt16(endpoint[1]), port > 0 else { return false }
    let address = endpoint[0].split(separator: ".", omittingEmptySubsequences: false)
    guard address.count == 4, address.allSatisfy({ part in
        !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) } && UInt8(part) != nil
    }) else { return false }
    let arguments = Array(words.dropFirst(3))
    return arguments == ["get-state"] || arguments == ["shell", "wm", "size"] ||
        arguments == ["shell", "wm", "density"]
}

func rememberableCommandParts(_ command: String) -> [String]? {
    let parts = diagnosticCommandParts(command)
    return parts.allSatisfy(canRememberCommand) ? parts : nil
}

func isRememberedCommand(_ command: String, remembered: Set<String>, builtIns: Set<String>) -> Bool {
    guard let parts = rememberableCommandParts(command) else { return false }
    return parts.allSatisfy { remembered.contains($0) || builtIns.contains($0) }
}

// Gemini can flatten line breaks in its accessibility text.
private let adbWorkflowSeparator = #"(?:[ \t]*(?:&&|;)[ \t\n]*|[ \t\n]+)"#
private let adbSDKSetup = [
        #"export[ \t]+ANDROID_HOME="\$HOME/([A-Za-z0-9_./ -]+)""#,
        #"export[ \t]+ANDROID_USER_HOME="\$HOME/\.android""#,
        #"unset[ \t]+ANDROID_PREFS_ROOT"#,
        #"export[ \t]+PATH="\$ANDROID_HOME/platform-tools:\$PATH""#,
].joined(separator: adbWorkflowSeparator) + adbWorkflowSeparator
private let adbConnectionPattern = try! NSRegularExpression(
    pattern: "\\A[ \\t\\n]*(?:\(adbSDKSetup))?adb[ \\t]+connect[ \\t]+([0-9]{1,3}(?:\\.[0-9]{1,3}){3}):([0-9]{1,5})(?:[ \\t]*\\|\\|[ \\t]*true)?(?:\(adbWorkflowSeparator)(adb[ \\t]+devices(?:[ \\t]+(-l))?))?[ \\t\\n]*\\z"
)
private let adbDeviceListPattern = try! NSRegularExpression(
    pattern: "\\A[ \\t\\n]*(?:\(adbSDKSetup))?adb[ \\t]+devices(?:[ \\t]+(-l))?[ \\t\\n]*\\z"
)

func adbDeviceListCommand(_ command: String, sdkRoots: Set<String>) -> String? {
    guard let match = adbDeviceListPattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) else {
        return nil
    }
    if let sdkRange = Range(match.range(at: 1), in: command),
       !sdkRoots.contains(String(command[sdkRange])) { return nil }
    return match.range(at: 2).location == NSNotFound ? "adb devices" : "adb devices -l"
}

struct ADBConnection {
    let host: String
    let port: UInt16
    let devicesCommand: String?

    var commands: [String] {
        let connect = "adb connect \(host):\(port)"
        return devicesCommand.map { [connect, $0] } ?? [connect]
    }
}

func adbConnection(_ command: String, sdkRoots: Set<String> = defaultADBSDKRoots) -> ADBConnection? {
    guard let match = adbConnectionPattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
          let hostRange = Range(match.range(at: 2), in: command),
          let portRange = Range(match.range(at: 3), in: command),
          let port = UInt16(command[portRange]), port > 0, String(port) == command[portRange] else { return nil }
    if let sdkRange = Range(match.range(at: 1), in: command),
       !sdkRoots.contains(String(command[sdkRange])) { return nil }
    let host = command[hostRange]
    guard host.split(separator: ".").allSatisfy({ part in
        guard let byte = UInt8(part) else { return false }
        return String(byte) == part
    }) else { return nil }
    let devicesCommand = match.range(at: 4).location == NSNotFound ? nil :
        (match.range(at: 5).location == NSNotFound ? "adb devices" : "adb devices -l")
    return ADBConnection(host: String(host), port: port, devicesCommand: devicesCommand)
}

func adbConnectionHost(_ command: String, sdkRoots: Set<String> = defaultADBSDKRoots) -> String? {
    adbConnection(command, sdkRoots: sdkRoots)?.host
}

func isTrustedADBConnection(_ command: String, hosts: Set<String>, sdkRoots: Set<String> = defaultADBSDKRoots) -> Bool {
    guard !hosts.isEmpty else { return false }
    if let host = adbConnectionHost(command, sdkRoots: sdkRoots) { return hosts.contains(host) }
    return adbDeviceListCommand(command, sdkRoots: sdkRoots) != nil
}

struct Node {
    let element: AXUIElement
    let role: String
    let identifier: String
    let children: [AXUIElement]

    init(_ element: AXUIElement) {
        self.element = element
        let attributes = [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute]
        var result: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &result)
        let values = status == .success ? result as? [AnyObject] ?? [] : []
        role = values.count == 3 ? values[0] as? String ?? "" : ""
        identifier = values.count == 3 ? values[1] as? String ?? "" : ""
        children = values.count == 3 ? values[2] as? [AXUIElement] ?? [] : []
    }

    var label: String? {
        for attribute in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let value = axValue(element, attribute) as? String, !value.isEmpty { return value }
        }
        if role == kAXButtonRole, !children.isEmpty {
            let texts = collectAXButtonTexts(from: children)
            if !texts.isEmpty { return texts.joined(separator: " ") }
        }
        return nil
    }

    var recentChildren: ArraySlice<AXUIElement> {
        switch role {
        case kAXListRole, kAXTableRole, kAXOutlineRole:
            return children.suffix(14)
        default:
            return children[...]
        }
    }
}

enum GeminiPromptKind: String, Equatable {
    case command
    case permission
}

struct CardNodeSnapshot: Equatable {
    let role: String
    let identifier: String
    let label: String
    let value: String
    let hasChildren: Bool
    let index: Int
    let isEditable: Bool

    init(
        role: String,
        identifier: String,
        label: String,
        value: String,
        hasChildren: Bool,
        index: Int,
        isEditable: Bool = false
    ) {
        self.role = role
        self.identifier = identifier
        self.label = label
        self.value = value
        self.hasChildren = hasChildren
        self.index = index
        self.isEditable = isEditable
    }
}

struct PromptCardMatch: Equatable {
    let kind: GeminiPromptKind
    let allowNodeIndex: Int
    let denyNodeIndex: Int
    let title: String?
    let summary: String?
}

private func selectPositiveApprovalNode(from nodes: [CardNodeSnapshot]) -> CardNodeSnapshot? {
    let positiveNodes = nodes.filter {
        isGeminiApprovalPositiveButton(role: $0.role, identifier: $0.identifier, label: $0.label)
    }
    if positiveNodes.count == 1 {
        return positiveNodes[0]
    }
    if positiveNodes.count == 2 {
        let alwaysNodes = positiveNodes.filter {
            isGeminiAlwaysAllowButton(role: $0.role, identifier: $0.identifier, label: $0.label)
        }
        let standardAllowNodes = positiveNodes.filter {
            isGeminiAllowButton(role: $0.role, identifier: $0.identifier, label: $0.label)
        }
        // When a card offers both "Allow once" and "Always allow" (e.g. Git tool permissions),
        // prefer "Always allow" so recurring tool calls do not stall again.
        if alwaysNodes.count == 1 && standardAllowNodes.count == 1 {
            return alwaysNodes[0]
        }
    }
    return nil
}

func matchGeminiPromptCard(nodes: [CardNodeSnapshot]) -> PromptCardMatch? {
    guard !nodes.isEmpty else { return nil }
    let excludedIDs: Set<String> = ["copy-button", "send_button", "stop_button", "tab_stop_model_selector"]
    for node in nodes {
        if node.role == kAXSheetRole || (node.role == kAXTextAreaRole && node.isEditable) || node.role == kAXOutlineRole {
            return nil
        }
        if excludedIDs.contains(node.identifier)
            || node.identifier.hasPrefix("sidebar.conversation.")
            || node.identifier.hasPrefix("chat.failedTurnErr")
            || isResponseCopyButton(id: node.identifier, label: node.label)
        {
            return nil
        }
    }

    let negativeNodes = nodes.filter {
        isGeminiNegativeButton(role: $0.role, identifier: $0.identifier, label: $0.label)
    }
    guard negativeNodes.count == 1,
          let allowNode = selectPositiveApprovalNode(from: nodes),
          allowNode.index != negativeNodes[0].index
    else { return nil }

    let negativeNode = negativeNodes[0]

    // 1. Standard Gemini "Run command" card.
    if isGeminiCommandDenyButton(role: negativeNode.role, identifier: negativeNode.identifier, label: negativeNode.label),
       isGeminiAllowButton(role: allowNode.role, identifier: allowNode.identifier, label: allowNode.label)
           || isGeminiAlwaysAllowButton(role: allowNode.role, identifier: allowNode.identifier, label: allowNode.label),
       let titleNode = nodes.first(where: { node in
           guard node.role == kAXHeadingRole || node.role == kAXStaticTextRole else { return false }
           let candidate = (!node.value.isEmpty ? node.value : node.label)
               .trimmingCharacters(in: .whitespacesAndNewlines)
           return commandTitles.contains(candidate)
       })
    {
        let title = (!titleNode.value.isEmpty ? titleNode.value : titleNode.label)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return PromptCardMatch(
            kind: .command,
            allowNodeIndex: allowNode.index,
            denyNodeIndex: negativeNode.index,
            title: title,
            summary: nil
        )
    }

    // 2. Inline Gemini permission/consent/extension card (folder/app access, PyPI packages,
    // desktop extension connections with Continue/Not now, tool Allow once/Always allow, etc.).
    var headingTitle: String?
    var snippets: [String] = []
    for node in nodes where node.role == kAXHeadingRole || node.role == kAXStaticTextRole {
        let raw = (!node.value.isEmpty ? node.value : node.label)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count >= 2, raw.count <= 600 else { continue }
        let lower = raw.lowercased()
        let normalizedAction = normalizeGeminiActionButtonLabel(raw)
        if allowButtonLabels.contains(normalizedAction)
            || alwaysAllowButtonLabels.contains(normalizedAction)
            || pairedConfirmButtonLabels.contains(normalizedAction)
            || negativeButtonLabels.contains(normalizedAction)
            || ignoredPermissionCardTexts.contains(lower)
            || isKeyboardShortcutHintText(raw)
        {
            continue
        }
        if node.role == kAXHeadingRole, headingTitle == nil {
            headingTitle = raw
        }
        if snippets.last != raw && !snippets.contains(raw) {
            snippets.append(raw)
        }
    }
    guard !snippets.isEmpty else { return nil }

    let title = headingTitle ?? snippets.first(where: { $0.count >= 4 }) ?? snippets[0]
    let joined = snippets.prefix(3).joined(separator: "\n")
    let summary = joined.count > 480 ? String(joined.prefix(480)) + "…" : joined
    return PromptCardMatch(
        kind: .permission,
        allowNodeIndex: allowNode.index,
        denyNodeIndex: negativeNode.index,
        title: title,
        summary: summary
    )
}

/// Strictly match Gemini's in-app MCP / local extension connection consent sheet
/// (e.g., "要关联到“Git”吗？ / 此 MCP 服务仅限在此设备上使用。 ... [取消] [关联]").
/// Never matches macOS file pickers (`AXOutline`/`AXBrowser`), generic dialogs, or system TCC sheets.
func matchGeminiMCPConnectSheet(nodes: [CardNodeSnapshot]) -> PromptCardMatch? {
    guard !nodes.isEmpty else { return nil }
    for node in nodes {
        if node.role == kAXOutlineRole || node.role == "AXBrowser" || (node.role == kAXTextAreaRole && node.isEditable) {
            return nil
        }
    }

    let positiveNodes = nodes.filter { node in
        guard node.role == kAXButtonRole else { return false }
        let normalized = normalizeGeminiActionButtonLabel(node.label)
        return !normalized.isEmpty && mcpConnectSheetPositiveLabels.contains(normalized)
    }
    let cancelNodes = nodes.filter { node in
        guard node.role == kAXButtonRole else { return false }
        let normalized = normalizeGeminiActionButtonLabel(node.label)
        return !normalized.isEmpty && mcpConnectSheetCancelLabels.contains(normalized)
    }
    guard positiveNodes.count == 1, cancelNodes.count == 1,
          positiveNodes[0].index != cancelNodes[0].index
    else { return nil }

    var headingTitle: String?
    var texts: [String] = []
    for node in nodes where node.role == kAXHeadingRole || node.role == kAXStaticTextRole {
        let raw = (!node.value.isEmpty ? node.value : node.label)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count >= 2, raw.count <= 800 else { continue }
        let normalizedAction = normalizeGeminiActionButtonLabel(raw)
        if mcpConnectSheetPositiveLabels.contains(normalizedAction)
            || mcpConnectSheetCancelLabels.contains(normalizedAction)
            || isKeyboardShortcutHintText(raw)
        {
            continue
        }
        if node.role == kAXHeadingRole, headingTitle == nil {
            headingTitle = raw
        }
        if texts.last != raw && !texts.contains(raw) {
            texts.append(raw)
        }
    }
    guard !texts.isEmpty else { return nil }

    let fullLower = texts.joined(separator: "\n").lowercased()
    let hasStrongMCPMarker =
        fullLower.contains("model context protocol")
        || fullLower.contains("mcp")
        || fullLower.contains("此设备上使用")
        || fullLower.contains("此裝置上使用")
        || fullLower.contains("only available on this device")
        || fullLower.contains("on this device")
    let hasConnectTitleAndPolicy =
        (fullLower.contains("要关联到") || fullLower.contains("要關聯到")
            || fullLower.contains("要連結到") || fullLower.contains("要连接到")
            || fullLower.contains("connect to ") || fullLower.contains("link to ")
            || fullLower.contains("に接続しますか"))
        && (fullLower.contains("google") || fullLower.contains("gemini"))
    guard hasStrongMCPMarker || hasConnectTitleAndPolicy else { return nil }

    let title = headingTitle ?? texts.first(where: { $0.count >= 4 }) ?? texts[0]
    let joined = texts.prefix(3).joined(separator: "\n")
    let summary = joined.count > 480 ? String(joined.prefix(480)) + "…" : joined
    return PromptCardMatch(
        kind: .permission,
        allowNodeIndex: positiveNodes[0].index,
        denyNodeIndex: cancelNodes[0].index,
        title: title,
        summary: summary
    )
}

struct Prompt {
    let card: AXUIElement
    let allow: AXUIElement
    let kind: GeminiPromptKind
    let title: String?
    let command: String?
    let summary: String?
    let isMCPConnectSheet: Bool

    var reviewText: String? {
        switch kind {
        case .command: return command
        case .permission: return summary ?? title
        }
    }

    private static let excludedCardContainerRoles: Set<String> = [
        kAXWindowRole, kAXSplitGroupRole, kAXOutlineRole, kAXTableRole,
        kAXListRole, kAXScrollAreaRole, kAXSheetRole,
    ]

    private static func snapshot(_ node: Node, index: Int) -> CardNodeSnapshot {
        let value = axValue(node.element, kAXValueAttribute) as? String ?? ""
        let label = node.label ?? ""
        var isEditable = false
        if node.role == kAXTextAreaRole {
            var settable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(node.element, kAXValueAttribute as CFString, &settable) == .success {
                isEditable = settable.boolValue
            }
        }
        return CardNodeSnapshot(
            role: node.role,
            identifier: node.identifier,
            label: label,
            value: value,
            hasChildren: !node.children.isEmpty,
            index: index,
            isEditable: isEditable
        )
    }

    private static func collectShallowSubtree(
        from root: Node, maxDepth: Int = 4, limit: Int = 56
    ) -> [Node]? {
        var collected: [Node] = []
        var stack: [(Node, Int)] = [(root, 0)]
        while let (current, depth) = stack.popLast() {
            collected.append(current)
            if collected.count > limit { return nil }
            guard depth < maxDepth, !current.children.isEmpty else { continue }
            if current.role == kAXOutlineRole || current.role == kAXSheetRole { return nil }
            // Treat buttons as leaf controls (Node.label already aggregates child button text).
            if current.role == kAXButtonRole { continue }
            let nextChildren = current.children.prefix(24).map(Node.init)
            for child in nextChildren.reversed() {
                stack.append((child, depth + 1))
            }
        }
        return collected
    }

    init?(card: AXUIElement, children: [Node]) {
        // Fast path: match direct children (flat command or permission cards).
        let directSnapshots = children.enumerated().map { Self.snapshot($0.element, index: $0.offset) }
        if let directMatch = matchGeminiPromptCard(nodes: directSnapshots) {
            self.card = card
            self.allow = children[directMatch.allowNodeIndex].element
            self.kind = directMatch.kind
            self.title = directMatch.title
            self.isMCPConnectSheet = false
            if directMatch.kind == .command {
                self.command = Self.readCommand(from: children)
                self.summary = nil
            } else {
                self.command = nil
                self.summary = directMatch.summary
            }
            return
        }

        // Shallow nested-card fallback: handle SwiftUI VStack(text) + HStack(buttons) cards,
        // while skipping parent containers whenever a single direct child already forms a tighter card.
        let cardRole = axValue(card, kAXRoleAttribute) as? String ?? ""
        guard !Self.excludedCardContainerRoles.contains(cardRole),
              children.count >= 2, children.count <= 24
        else { return nil }

        var flattenedNodes: [Node] = []
        var flattenedSnapshots: [CardNodeSnapshot] = []
        for child in children {
            guard let subtree = Self.collectShallowSubtree(from: child, maxDepth: 4, limit: 56) else {
                return nil
            }
            let childSnapshots = subtree.enumerated().map { Self.snapshot($0.element, index: $0.offset) }
            if matchGeminiPromptCard(nodes: childSnapshots) != nil {
                // A tighter single direct child already matches; let traversal descend to it.
                return nil
            }
            for node in subtree {
                let idx = flattenedNodes.count
                flattenedNodes.append(node)
                flattenedSnapshots.append(Self.snapshot(node, index: idx))
                if flattenedNodes.count > 56 { return nil }
            }
        }

        guard let nestedMatch = matchGeminiPromptCard(nodes: flattenedSnapshots) else { return nil }
        self.card = card
        self.allow = flattenedNodes[nestedMatch.allowNodeIndex].element
        self.kind = nestedMatch.kind
        self.title = nestedMatch.title
        self.isMCPConnectSheet = false
        if nestedMatch.kind == .command {
            self.command = Self.readCommand(from: children) ?? Self.readCommand(from: flattenedNodes)
            self.summary = nil
        } else {
            self.command = nil
            self.summary = nestedMatch.summary
        }
    }

    init?(mcpConnectSheet sheet: AXUIElement) {
        let root = Node(sheet)
        guard root.role == kAXSheetRole else { return nil }
        var collected: [Node] = []
        var stack: [(Node, Int)] = [(root, 0)]
        while let (current, depth) = stack.popLast() {
            collected.append(current)
            if collected.count > 140 { return nil }
            if current.role == kAXOutlineRole || current.role == "AXBrowser" { return nil }
            guard depth < 7, !current.children.isEmpty else { continue }
            if current.role == kAXButtonRole { continue }
            let nextChildren = current.children.prefix(32).map(Node.init)
            for child in nextChildren.reversed() {
                stack.append((child, depth + 1))
            }
        }
        let snapshots = collected.enumerated().map { Self.snapshot($0.element, index: $0.offset) }
        guard let match = matchGeminiMCPConnectSheet(nodes: snapshots) else { return nil }
        self.card = sheet
        self.allow = collected[match.allowNodeIndex].element
        self.kind = match.kind
        self.title = match.title
        self.command = nil
        self.summary = match.summary
        self.isMCPConnectSheet = true
    }

    private static func readCommand(from children: [Node]) -> String? {
        let scrollAreas = children.filter { $0.role == kAXScrollAreaRole }
        if scrollAreas.count == 1 {
            let text = scrollAreas[0].children.map(Node.init).filter { $0.role == kAXStaticTextRole }
            return text.count == 1 ? text[0].label : nil
        }
        guard scrollAreas.isEmpty else { return nil }

        let markers = children.indices.filter { index in
            let node = children[index]
            guard node.role == kAXStaticTextRole, node.children.isEmpty, let label = node.label else { return false }
            return inlineCommandLabels.contains(label)
        }
        guard markers.count == 1, let marker = markers.first, children.indices.contains(marker + 1) else { return nil }
        let body = children[marker + 1]
        guard body.role == kAXStaticTextRole, body.children.isEmpty,
              let value = axValue(body.element, kAXValueAttribute) as? String, !value.isEmpty else { return nil }
        return value
    }

    func recheck(text: String) -> Prompt? {
        let current: Prompt?
        if isMCPConnectSheet {
            current = Prompt(mcpConnectSheet: card)
        } else {
            // Observation Anchoring: reject inline approval if a modal AXSheet appeared on the window.
            if let win = asAXElement(axValue(card, kAXWindowAttribute)),
               Node(win).children.contains(where: { Node($0).role == kAXSheetRole })
            {
                return nil
            }
            let children = Node(card).children.map(Node.init)
            current = Prompt(card: card, children: children)
        }
        guard let current,
              current.kind == kind,
              CFEqual(current.allow, allow),
              (axValue(current.allow, kAXEnabledAttribute) as? Bool) != false,
              let currentText = current.reviewText,
              text.utf8.elementsEqual(currentText.utf8) else { return nil }
        return current
    }

    func recheck(command: String) -> Prompt? {
        recheck(text: command)
    }
}

enum ReviewTarget {
    case geminiCard(Prompt)
    case localScript(MarkedLocalScript)
}

struct CommandReview {
    let target: ReviewTarget
    let command: String

    init(prompt: Prompt, command: String) {
        self.target = .geminiCard(prompt)
        self.command = command
    }

    init(localScript: MarkedLocalScript) {
        self.target = .localScript(localScript)
        self.command = localScript.command
    }

    var isLocalScript: Bool {
        if case .localScript = target { return true }
        return false
    }

    var isPermissionCard: Bool {
        if case .geminiCard(let prompt) = target { return prompt.kind == .permission }
        return false
    }

    var promptTitle: String? {
        if case .geminiCard(let prompt) = target { return prompt.title }
        return nil
    }

    var localScript: MarkedLocalScript? {
        if case .localScript(let script) = target { return script }
        return nil
    }

    func matches(_ other: CommandReview) -> Bool {
        switch (target, other.target) {
        case (.geminiCard(let a), .geminiCard(let b)):
            return CFEqual(a.allow, b.allow) && command.utf8.elementsEqual(other.command.utf8)
        case (.localScript(let a), .localScript(let b)):
            return a.id == b.id
        default:
            return false
        }
    }

    var displayCommand: String {
        var review = ""
        for scalar in command.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                if scalar == "\n" || scalar == "\t" {
                    review.unicodeScalars.append(scalar)
                } else {
                    review += "\\u{\(String(scalar.value, radix: 16))}"
                }
            default:
                review.unicodeScalars.append(scalar)
            }
        }
        return review
    }
}

enum ApprovalResult {
    case changed
    case pressed(AXError, dismissed: Bool)
}

private struct Conversation {
    let scrollArea: AXUIElement
    let rowContainer: AXUIElement
    let rows: [Node]
}

struct SidebarQueue {
    private var retryAfter: [String: TimeInterval] = [:]

    static func needsAttention(_ label: String) -> Bool {
        [
            "，需要注意", "，需要注意。", "，需要注意！",
            ", Needs attention", ", Needs Attention",
            "，要注意", "、要注意",
        ].contains { label.hasSuffix($0) }
    }

    static func isInProgress(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        let suffixes = [
            "，进行中", "，进行中。", ", 进行中",
            "，進行中", "，進行中。", ", 進行中",
            ", in progress", ", in progress.",
            ", running", ", running.",
            "，実行中", "、実行中", "、進行中",
            ", 진행 중", ", 실행 중",
            ", wird ausgeführt", ", en cours", ", en curso",
        ]
        return suffixes.contains { lower.hasSuffix($0) }
    }

    static func isActiveTask(_ label: String) -> Bool {
        isInProgress(label) || needsAttention(label)
    }

    mutating func next(_ ids: [String], now: TimeInterval, excluding visible: Set<String> = []) -> String? {
        let pending = Set(ids)
        retryAfter = retryAfter.filter { pending.contains($0.key) }
        return ids.filter { !visible.contains($0) && (retryAfter[$0] ?? 0) <= now }
            .min { (retryAfter[$0] ?? 0) < (retryAfter[$1] ?? 0) }
    }

    mutating func deferVisit(_ id: String, until: TimeInterval) {
        retryAfter[id] = until
    }
}

func shouldTriggerSidebarSweep(
    backgroundEnabled: Bool,
    scanInProgress: Bool,
    now: TimeInterval,
    lastSweepCompleted: TimeInterval,
    minInterval: TimeInterval
) -> Bool {
    backgroundEnabled && !scanInProgress && (now - lastSweepCompleted) >= minInterval
}

private struct Sidebar {
    let window: AXUIElement
    let buttons: [String: AXUIElement]
    let selected: String
    let pending: [String]
    static let newChat = "new"

    private static func locate(in window: AXUIElement) -> (newChat: AXUIElement?, outline: AXUIElement)? {
        // Search only the sidebar, never buttons inside a model response.
        // Never wrap AXOutline in Node.init (which eagerly fetches all AXChildren).
        let groups = Node(window).children.map(Node.init).filter { $0.role == kAXGroupRole }
        guard let split = groups.flatMap({ $0.children }).map(Node.init).first(where: { $0.role == kAXSplitGroupRole }),
              let left = split.children.first.map(Node.init), left.role == kAXGroupRole else { return nil }
        let controls = left.children.map(Node.init)
        guard controls.contains(where: { $0.identifier == "sidebar_toggle" }),
              let outline = controls.filter({ $0.role == kAXScrollAreaRole })
                .flatMap({ $0.children })
                .first(where: { (axValue($0, kAXRoleAttribute) as? String) == kAXOutlineRole }) else { return nil }
        let newChatCandidate = controls.first(where: {
            $0.role == kAXButtonRole && isNewChatButtonLabel($0.label ?? "")
        }) ?? controls.first(where: {
            $0.role == kAXButtonRole && $0.identifier != "sidebar_toggle" && !$0.identifier.hasPrefix("sidebar.conversation.")
        })
        return (newChatCandidate?.element, outline)
    }

    static func selectedID(in window: AXUIElement) -> String? {
        guard let located = locate(in: window) else { return nil }
        let newChatSelected = located.newChat.map { axValue($0, kAXSelectedAttribute) as? Bool == true } ?? false
        var selectedRowIDs: [String] = []
        var selectedRowFallbackIDs: [String] = []
        if let selectedRows = axValue(located.outline, kAXSelectedRowsAttribute) as? [AXUIElement] {
            for row in selectedRows {
                if let btn = sidebarConversationButton(fromRow: row) {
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
           let visibleRows = axValue(located.outline, kAXVisibleRowsAttribute) as? [AXUIElement] {
            for row in visibleRows {
                if let idx = axValue(row, kAXIndexAttribute) as? Int {
                    visitedVisibleIndices.insert(idx)
                }
                if let btn = sidebarConversationButton(fromRow: row), btn.selected {
                    visibleSelectedIDs.append(btn.id)
                }
            }
        }
        var offscreenSelectedIDs: [String] = []
        if !newChatSelected && selectedRowIDs.isEmpty && visibleSelectedIDs.isEmpty && selectedRowFallbackIDs.isEmpty {
            offscreenSelectedIDs = findOffscreenSelectedConversationButtons(
                in: located.outline, skippingIndices: visitedVisibleIndices
            ).map(\.id)
        }
        return resolveSidebarSelection(
            newChatSelected: newChatSelected,
            selectedRowIDs: selectedRowIDs,
            visibleSelectedIDs: visibleSelectedIDs,
            selectedRowFallbackIDs: selectedRowFallbackIDs,
            offscreenSelectedIDs: offscreenSelectedIDs
        )
    }

    static func button(for id: String, in window: AXUIElement) -> AXUIElement? {
        guard let located = locate(in: window) else { return nil }
        if id == Self.newChat { return located.newChat }
        if let selectedRows = axValue(located.outline, kAXSelectedRowsAttribute) as? [AXUIElement] {
            for row in selectedRows {
                if let btn = sidebarConversationButton(fromRow: row), btn.id == id {
                    return btn.element
                }
            }
        }
        if let visibleRows = axValue(located.outline, kAXVisibleRowsAttribute) as? [AXUIElement] {
            for row in visibleRows {
                if let btn = sidebarConversationButton(fromRow: row), btn.id == id {
                    return btn.element
                }
            }
        }
        return nil
    }

    init?(_ window: AXUIElement) {
        guard let located = Self.locate(in: window) else { return nil }
        var buttons: [String: AXUIElement] = [:]
        var selectedRowIDs: [String] = []
        var selectedRowFallbackIDs: [String] = []
        var visibleSelectedIDs: [String] = []
        var visitedVisibleIndices = Set<Int>()
        var pending: [String] = []
        let newChatSelected = located.newChat.map { axValue($0, kAXSelectedAttribute) as? Bool == true } ?? false
        if let newChat = located.newChat {
            buttons[Self.newChat] = newChat
        }

        // Resolve current selection via AXSelectedRows (O(1)) so off-screen selected chats still resolve cleanly.
        if let selectedRows = axValue(located.outline, kAXSelectedRowsAttribute) as? [AXUIElement] {
            for row in selectedRows {
                guard let btn = sidebarConversationButton(fromRow: row, includeDescription: true) else { continue }
                buttons[btn.id] = btn.element
                if btn.selected {
                    selectedRowIDs.append(btn.id)
                } else {
                    selectedRowFallbackIDs.append(btn.id)
                }
            }
        }

        // Inspect only materialized visible rows (AXVisibleRows) to avoid off-screen SwiftUI row churn.
        if let visibleRows = axValue(located.outline, kAXVisibleRowsAttribute) as? [AXUIElement] {
            for row in visibleRows {
                if let idx = axValue(row, kAXIndexAttribute) as? Int {
                    visitedVisibleIndices.insert(idx)
                }
                guard let btn = sidebarConversationButton(fromRow: row, includeDescription: true) else { continue }
                let isNew = buttons[btn.id] == nil
                if isNew { buttons[btn.id] = btn.element }
                if btn.selected { visibleSelectedIDs.append(btn.id) }
                if let label = btn.description, SidebarQueue.needsAttention(label), !pending.contains(btn.id) {
                    pending.append(btn.id)
                }
            }
        }

        var offscreenSelectedIDs: [String] = []
        if !newChatSelected && selectedRowIDs.isEmpty && visibleSelectedIDs.isEmpty && selectedRowFallbackIDs.isEmpty {
            let offscreen = findOffscreenSelectedConversationButtons(
                in: located.outline, skippingIndices: visitedVisibleIndices)
            for btn in offscreen {
                if buttons[btn.id] == nil { buttons[btn.id] = btn.element }
                offscreenSelectedIDs.append(btn.id)
            }
        }

        guard let resolvedSelected = resolveSidebarSelection(
            newChatSelected: newChatSelected,
            selectedRowIDs: selectedRowIDs,
            visibleSelectedIDs: visibleSelectedIDs,
            selectedRowFallbackIDs: selectedRowFallbackIDs,
            offscreenSelectedIDs: offscreenSelectedIDs
        ) else { return nil }
        self.window = window
        self.buttons = buttons
        self.selected = resolvedSelected
        self.pending = pending
    }
}

func axReconnectRetryDelay(attempt: Int) -> TimeInterval? {
    switch attempt {
    case 0: return 1.0
    case 1: return 2.0
    case 2: return 4.0
    case 3: return 8.0
    default: return nil
    }
}

func shouldRetryAXObserverRegistration(registeredCount: Int, expectedCount: Int) -> Bool {
    registeredCount < expectedCount
}

func findGeminiMCPConnectSheet(in window: AXUIElement) -> Prompt? {
    guard let children = axValue(window, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
    for child in children where (axValue(child, kAXRoleAttribute) as? String) == kAXSheetRole {
        if let prompt = Prompt(mcpConnectSheet: child) {
            return prompt
        }
    }
    return nil
}

func findGeminiMCPConnectSheet(inApplication app: AXUIElement) -> Prompt? {
    for window in geminiMainWindows(app) {
        if let prompt = findGeminiMCPConnectSheet(in: window) {
            return prompt
        }
    }
    return nil
}

@discardableResult
func tryAutoApproveGeminiMCPConnectSheet(in app: AXUIElement) -> Bool {
    guard canDrive(app),
          let rules = try? ApprovalRules.loadOrMigrate(), rules.allowsEverything,
          let sheetPrompt = findGeminiMCPConnectSheet(inApplication: app),
          let reviewText = sheetPrompt.reviewText,
          rules.autoApprovesUnderYolo(reviewText, isLocalScript: false)
    else { return false }
    if pressAndConfirmInlinePrompt(sheetPrompt, expectedText: reviewText) {
        log("已自动确认 Gemini 本地 MCP 扩展关联弹窗（关联）。")
        return true
    }
    return false
}

func findFirstGeminiPrompt(in rows: [AXUIElement], maxBudgetPerRow: Int = 72) -> Prompt? {
    let branches: Set<String> = [kAXRowRole, kAXCellRole, kAXGroupRole, kAXScrollAreaRole, kAXListRole]
    let deadline = ProcessInfo.processInfo.systemUptime + 0.8
    for rowElement in rows.reversed() {
        var stack = [Node(rowElement)]
        for _ in 0..<maxBudgetPerRow {
            guard ProcessInfo.processInfo.systemUptime < deadline, let node = stack.popLast() else { break }
            guard !node.children.isEmpty else { continue }
            let children = node.children.suffix(24).map(Node.init)
            if let prompt = Prompt(card: node.element, children: children) {
                return prompt
            }
            stack.append(contentsOf: children.filter { child in
                branches.contains(child.role) && !child.children.isEmpty
            })
        }
    }
    return nil
}

@discardableResult
func pressAndConfirmInlinePrompt(_ prompt: Prompt, expectedText: String) -> Bool {
    guard let confirmed = prompt.recheck(text: expectedText),
          (axValue(confirmed.allow, kAXEnabledAttribute) as? Bool) == true
    else { return false }
    AXUIElementSetMessagingTimeout(confirmed.allow, 2)
    let result = AXUIElementPerformAction(confirmed.allow, kAXPressAction as CFString)
    guard result == .success || result == .cannotComplete else { return false }
    for _ in 0..<6 {
        var roleRef: CFTypeRef?
        let allowState = AXUIElementCopyAttributeValue(confirmed.allow, kAXRoleAttribute as CFString, &roleRef)
        if allowState == .invalidUIElement || confirmed.recheck(text: expectedText) == nil {
            return true
        }
        Thread.sleep(forTimeInterval: 0.12)
    }
    return false
}

final class Monitor {
    static var backgroundEnabled: Bool {
        get { !UserDefaults.standard.bool(forKey: "disableBackgroundVisits") }
        set { UserDefaults.standard.set(!newValue, forKey: "disableBackgroundVisits") }
    }
    private let application: AXUIElement
    private let autoAllowReadOnly: Bool
    private let onPrompts: ((Int, [CommandReview]) -> Void)?
    private var observer: AXObserver?
    private var watched: [AXUIElement] = []
    private var handled: [AXUIElement] = []
    private var pressed: [CommandReview] = []
    private var cachedReplyScripts: [String: [MarkedLocalScript]] = [:]
    private static let inspectedRepliesKey = "inspectedMarkedReplyHashes"
    private var inspectedReplyHashes: [String] = UserDefaults.standard.stringArray(forKey: inspectedRepliesKey) ?? []
    private let work = DesktopQueue.shared
    private var scanScheduled = false
    private var rescanRequested = false
    private var lastScanUptime: TimeInterval = 0
    private let minScanInterval: TimeInterval = 0.85
    private var lastSweepCompletedUptime: TimeInterval = -100
    private let minSweepInterval: TimeInterval = 12.0
    private var initial = true
    private var sidebarTimer: Timer?
    private var sweepRequested = false
    private var sidebarQueue = SidebarQueue()
    private(set) var registeredAppNotificationCount = 0
    /// Only scan replies for `# gemini-worker:run` marked local scripts when explicitly enabled in ApprovalRules,
    /// avoiding unnecessary background clipboard touches on ordinary replies mentioning that marker.
    var readScriptsEnabled: Bool = false

    init(
        pid: pid_t,
        autoAllowReadOnly: Bool,
        readScriptsEnabled: Bool = false,
        onPrompts: ((Int, [CommandReview]) -> Void)? = nil
    ) {
        self.application = AXUIElementCreateApplication(pid)
        self.autoAllowReadOnly = autoAllowReadOnly
        self.readScriptsEnabled = readScriptsEnabled
        self.onPrompts = onPrompts
        AXUIElementSetMessagingTimeout(application, 0.5)
    }

    deinit { stopObserving() }

    func stopObserving() {
        sidebarTimer?.invalidate()
        sidebarTimer = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    static let appNotifications = [
        kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
        kAXFocusedUIElementChangedNotification, kAXLayoutChangedNotification, kAXCreatedNotification,
    ]
    static var expectedAppNotificationCount: Int { appNotifications.count }

    func observe(pid: pid_t) -> Bool {
        var result: AXObserver?
        let status = AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            Unmanaged<Monitor>.fromOpaque(context).takeUnretainedValue().scheduleScan()
        }, &result)
        guard status == .success, let result else {
            log("创建 AXObserver 失败（\(status.rawValue)）")
            return false
        }
        observer = result
        if onPrompts != nil {
            let timer = Timer(timeInterval: minSweepInterval, repeats: true) { [weak self] _ in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if shouldTriggerSidebarSweep(
                    backgroundEnabled: Self.backgroundEnabled,
                    scanInProgress: self.scanScheduled,
                    now: now,
                    lastSweepCompleted: self.lastSweepCompletedUptime,
                    minInterval: self.minSweepInterval
                ) {
                    self.sweepRequested = true
                    self.scheduleScan()
                } else if !self.scanScheduled, (now - self.lastScanUptime) >= self.minSweepInterval {
                    // Fallback foreground poll in case Gemini drops an AX layout notification.
                    self.scheduleScan()
                }
            }
            timer.tolerance = 2.0
            RunLoop.main.add(timer, forMode: .common)
            sidebarTimer = timer
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(result), .commonModes)
        let supported = Self.appNotifications.filter {
            AXObserverAddNotification(result, application, $0 as CFString, context) == .success
        }
        registeredAppNotificationCount = supported.count
        log("已连接 Gemini（PID \(pid)），应用级 AX 通知 \(supported.count)/\(Self.expectedAppNotificationCount) 项。")
        return true
    }

    func scheduleScan(immediate: Bool = false) {
        guard !scanScheduled else {
            rescanRequested = true
            return
        }
        scanScheduled = true
        let elapsed = ProcessInfo.processInfo.systemUptime - lastScanUptime
        let delay = immediate ? 0 : max(0, minScanInterval - elapsed)
        let trigger: () -> Void = { [weak self] in
            guard let self else { return }
            let sweep = self.sweepRequested
            self.sweepRequested = false
            self.lastScanUptime = ProcessInfo.processInfo.systemUptime
            self.work.async {
                self.scan()
                if sweep { self.visitPendingConversation() }
                DispatchQueue.main.async {
                    let finished = ProcessInfo.processInfo.systemUptime
                    self.lastScanUptime = finished
                    if sweep { self.lastSweepCompletedUptime = finished }
                    self.scanScheduled = false
                    if self.rescanRequested {
                        self.rescanRequested = false
                        self.scheduleScan()
                    }
                }
            }
        }
        if delay > 0.01 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: trigger)
        } else {
            DispatchQueue.main.async(execute: trigger)
        }
    }

    private let containerNotifications = [kAXLayoutChangedNotification, kAXRowCountChangedNotification,
                                          kAXValueChangedNotification, kAXCreatedNotification,
                                          kAXSelectedChildrenChangedNotification, kAXUIElementDestroyedNotification]
    private let observableRoles: Set<String> = [kAXWindowRole, kAXListRole, kAXTableRole, kAXScrollAreaRole, kAXSplitGroupRole]

    private func findConversation(in window: Node) -> Conversation? {
        let branches: Set<String> = [kAXWindowRole, kAXGroupRole, kAXSplitGroupRole, kAXScrollAreaRole]
        let rowContainers: Set<String> = [kAXGroupRole, kAXListRole, kAXTableRole]
        var stack = [window]
        var emptyConversation: Conversation?
        for _ in 0..<40 {
            guard let node = stack.popLast() else { break }
            if node.role == kAXScrollAreaRole {
                for contents in node.children {
                    guard let role = axValue(contents, kAXRoleAttribute) as? String, rowContainers.contains(role),
                          let children = axChildTail(contents, limit: recentConversationRowCount + 1) else { continue }
                    let items = children.map(Node.init)
                    let rows = items.filter { $0.role == kAXRowRole }
                    let candidate = Conversation(scrollArea: node.element, rowContainer: contents, rows: rows)
                    if items.isEmpty {
                        emptyConversation = emptyConversation ?? candidate
                    } else if !rows.isEmpty && items.allSatisfy({ $0.role == kAXRowRole || $0.role == kAXColumnRole }) {
                        return candidate
                    }
                }
                continue
            }
            let candidates: [AXUIElement]
            if node.role == kAXSplitGroupRole, let rightPane = node.children.last {
                candidates = [rightPane]
            } else {
                candidates = Array(node.children.suffix(12))
            }
            stack.append(contentsOf: candidates.map(Node.init).filter {
                branches.contains($0.role) && !$0.children.isEmpty
            })
        }
        return emptyConversation
    }

    private func markedScript(in node: Node) -> MarkedLocalScript? {
        guard node.role == kAXStaticTextRole || node.role == kAXTextAreaRole else { return nil }
        guard let text = (axValue(node.element, kAXValueAttribute) as? String) ?? node.label,
              containsMarkedLocalScriptTag(text) else { return nil }
        return extractMarkedLocalScript(from: text)
    }

    private func runOnMain<T>(_ block: () -> T) -> T {
        if Thread.isMainThread { return block() }
        return DispatchQueue.main.sync(execute: block)
    }

    private func copyMarkdownFromReplyButton(_ copyButton: AXUIElement) -> String? {
        let pb = NSPasteboard.general
        let snapshot = PasteboardSnapshot.capture(pb)
        var copiedCount: Int?
        defer {
            if let copiedCount {
                _ = snapshot.restore(ifChangeCountEquals: copiedCount, to: pb)
            }
        }
        let beforePress = runOnMain { pb.changeCount }
        AXUIElementSetMessagingTimeout(copyButton, 1.5)
        let status = AXUIElementPerformAction(copyButton, kAXPressAction as CFString)
        guard status == .success || status == .cannotComplete else {
            axLog.notice("copy-button AXPress failed: \(status.rawValue, privacy: .public)")
            return nil
        }
        for _ in 0..<15 {
            Thread.sleep(forTimeInterval: 0.05)
            let current: (Int, String?) = runOnMain { (pb.changeCount, pb.string(forType: .string)) }
            if current.0 != beforePress {
                copiedCount = current.0
                if let text = current.1, !text.isEmpty {
                    return text
                }
            }
        }
        return nil
    }

    private func recordInspectedReply(_ replyID: String) {
        guard onPrompts != nil, !inspectedReplyHashes.contains(replyID) else { return }
        inspectedReplyHashes.append(replyID)
        if inspectedReplyHashes.count > 100 {
            inspectedReplyHashes = Array(inspectedReplyHashes.suffix(100))
        }
        UserDefaults.standard.set(inspectedReplyHashes, forKey: Self.inspectedRepliesKey)
    }

    private func findRecentItems(in conversation: Conversation, watching containers: inout [AXUIElement],
                                 readScripts: Bool = true) -> (prompt: Prompt?, scripts: [MarkedLocalScript]) {
        let branches: Set<String> = [kAXRowRole, kAXCellRole, kAXGroupRole, kAXScrollAreaRole, kAXListRole]
        containers.append(conversation.scrollArea)
        containers.append(conversation.rowContainer)
        let deadline = ProcessInfo.processInfo.systemUptime + 1.2
        var foundPrompt: Prompt?
        var scripts: [MarkedLocalScript] = []
        var seenScriptIDs: Set<String> = []
        for (offset, row) in conversation.rows.reversed().enumerated() {
            let watchRow = offset < 5
            var remainingWatches = 6
            var stack = [row]
            let budget = watchRow ? 72 : 24
            var markedReplyText: String?
            var copyResponseButton: AXUIElement?
            for _ in 0..<budget {
                guard ProcessInfo.processInfo.systemUptime < deadline, let node = stack.popLast() else { break }
                if watchRow, remainingWatches > 0 {
                    containers.append(node.element)
                    remainingWatches -= 1
                }
                if watchRow && readScripts {
                    if let script = markedScript(in: node), seenScriptIDs.insert(script.id).inserted {
                        scripts.append(script)
                    }
                    if node.role == kAXButtonRole {
                        if node.identifier == "copy-button" {
                            copyResponseButton = node.element
                        } else if node.identifier.contains("code-widget-copy-button"),
                                  let label = node.label, containsMarkedLocalScriptTag(label) {
                            markedReplyText = label
                        }
                    }
                }
                guard !node.children.isEmpty else { continue }
                let children = node.children.suffix(watchRow ? 24 : 14).map(Node.init)
                if foundPrompt == nil, let prompt = Prompt(card: node.element, children: children) {
                    containers.append(node.element)
                    foundPrompt = prompt
                }
                stack.append(contentsOf: children.filter { child in
                    if watchRow && (child.role == kAXStaticTextRole || child.role == kAXTextAreaRole || child.role == kAXButtonRole) {
                        return true
                    }
                    return branches.contains(child.role) && (watchRow || !child.children.isEmpty)
                })
            }
            if watchRow, let replyText = markedReplyText, let copyButton = copyResponseButton {
                let replyID = localScriptHash(replyText)
                if let cached = cachedReplyScripts[replyID] {
                    for script in cached where seenScriptIDs.insert(script.id).inserted {
                        scripts.append(script)
                    }
                } else if onPrompts == nil || !inspectedReplyHashes.contains(replyID) {
                    if let markdown = copyMarkdownFromReplyButton(copyButton) {
                        recordInspectedReply(replyID)
                        let extracted = extractMarkedLocalScripts(fromMarkdown: markdown)
                        cachedReplyScripts[replyID] = extracted
                        if onPrompts == nil {
                            let sample = markdown.replacingOccurrences(of: "\n", with: "\\n").prefix(140)
                            log("copy-button 提取成功，共找到 \(extracted.count) 条标记脚本，内容前段：\(sample)")
                        }
                        for script in extracted where seenScriptIDs.insert(script.id).inserted {
                            scripts.append(script)
                        }
                    } else if onPrompts == nil {
                        log("copy-button AXPress 未获取到剪贴板内容。")
                    }
                }
            }
            if foundPrompt != nil && offset >= 4 { break }
        }
        return (foundPrompt, scripts)
    }

    private func findPrompts() -> (windowCount: Int, containers: [AXUIElement], prompts: [Prompt], scripts: [MarkedLocalScript]) {
        let windows = geminiMainWindows(application)
        var containers: [AXUIElement] = []
        var prompts: [Prompt] = []
        var scripts: [MarkedLocalScript] = []
        var seenScriptIDs: Set<String> = []
        for window in windows {
            if let sheetPrompt = findGeminiMCPConnectSheet(in: window) {
                containers.append(window)
                containers.append(sheetPrompt.card)
                prompts.append(sheetPrompt)
                continue
            }
            let root = Node(window)
            if let conversation = findConversation(in: root) {
                containers.append(window)
                let found = findRecentItems(
                    in: conversation, watching: &containers, readScripts: readScriptsEnabled)
                if let prompt = found.prompt {
                    prompts.append(prompt)
                }
                for script in found.scripts where seenScriptIDs.insert(script.id).inserted {
                    scripts.append(script)
                }
                continue
            }
            // Some Gemini screens (e.g. New Chat start page) don't expose the conversation as a scroll area of rows.
            // Never descend into the sidebar pane or any AXOutline to avoid materializing off-screen rows.
            let started = ProcessInfo.processInfo.systemUptime
            var stack = [root]
            var remaining = 220
            while let node = stack.popLast(), remaining > 0,
                  ProcessInfo.processInfo.systemUptime - started < 1.2 {
                remaining -= 1
                if let script = markedScript(in: node), seenScriptIDs.insert(script.id).inserted {
                    scripts.append(script)
                }
                guard !node.children.isEmpty else { continue }
                if observableRoles.contains(node.role) || node.children.count > 12 {
                    containers.append(node.element)
                }
                let rawChildren: [AXUIElement]
                if node.role == kAXSplitGroupRole, let rightPane = node.children.last {
                    rawChildren = [rightPane]
                } else {
                    rawChildren = Array(node.recentChildren)
                }
                // Gemini appends new conversation rows after the history.
                let children = rawChildren.compactMap { child -> Node? in
                    guard (axValue(child, kAXRoleAttribute) as? String) != kAXOutlineRole else { return nil }
                    return Node(child)
                }
                if let prompt = Prompt(card: node.element, children: children) {
                    prompts.append(prompt)
                    containers.append(node.element)
                    break
                }
                stack.append(contentsOf: children.filter { !$0.children.isEmpty || $0.role == kAXStaticTextRole || $0.role == kAXTextAreaRole })
            }
        }
        return (windows.count, containers, prompts, scripts)
    }

    func scan() {
        let (windowCount, containers, prompts, scripts) = findPrompts()
        if initial {
            log("已扫描 \(windowCount) 个 Gemini 窗口，找到 \(prompts.count) 张确认卡片。")
            initial = false
        }
        handled = handled.filter { button in prompts.contains { CFEqual($0.allow, button) } }
        var reviews: [CommandReview] = []
        var cardCount = 0
        for prompt in prompts {
            let wasHandled = handled.contains { CFEqual($0, prompt.allow) }
            if !wasHandled, prompt.kind == .command, autoAllowReadOnly, let command = prompt.command,
               allowsReadOnlyCommand(command), let current = prompt.recheck(command: command),
               (axValue(current.allow, kAXEnabledAttribute) as? Bool) == true {
                handled.append(current.allow)
                let result = AXUIElementPerformAction(current.allow, kAXPressAction as CFString)
                if result == .success {
                    log("已向 Gemini 发送「允许」：\(command)")
                    continue
                }
                log("AXPress 返回 \(result.rawValue)，请在 Gemini 中核对状态。")
            } else if !wasHandled {
                handled.append(prompt.allow)
                log(prompt.kind == .permission
                    ? "Gemini 有一条内嵌权限确认请求等待处理。"
                    : "Gemini 有一条运行命令等待处理。")
            }

            cardCount += 1
            if let reviewText = prompt.reviewText {
                reviews.append(CommandReview(prompt: prompt, command: reviewText))
            }
        }
        for script in scripts {
            reviews.append(CommandReview(localScript: script))
        }
        if let onPrompts {
            let readableCards = reviews.filter { !$0.isLocalScript }.count
            if cardCount > readableCards {
                axLog.notice("Gemini command card found without readable command text")
            }
            DispatchQueue.main.async { onPrompts(cardCount, reviews) }
        }
        updateSubscriptions(containers)
    }

    private func emptyComposer(_ window: AXUIElement) -> Bool {
        let groups = Node(window).children.map(Node.init).filter { $0.role == kAXGroupRole }
        guard let split = groups.flatMap({ $0.children }).map(Node.init).first(where: { $0.role == kAXSplitGroupRole }),
              let right = split.children.last else { return false }
        if findInteractiveQuestionCard(in: right) != nil { return true }
        guard let resolved = resolveComposerPanel(in: right) else { return false }
        return axValue(resolved.box, kAXValueAttribute) as? String == ""
    }

    private func visitPendingConversation() {
        guard Self.backgroundEnabled, (try? ApprovalRules.loadOrMigrate())?.allowsEverything == true else { return }
        let windows = geminiMainWindows(application)
        let sidebars = windows.compactMap(Sidebar.init)
        let visible = Set(sidebars.map(\.selected))
        let pending = sidebars.flatMap(\.pending)
        let now = ProcessInfo.processInfo.systemUptime
        guard let id = sidebarQueue.next(pending, now: now, excluding: visible),
              let source = sidebars.reversed().first(where: {
                  $0.pending.contains(id) && emptyComposer($0.window)
              }), let target = source.buttons[id] else { return }
        let window = source.window
        let original = source.selected
        if let conversation = findConversation(in: Node(window)) {
            var ignored: [AXUIElement] = []
            if findRecentItems(in: conversation, watching: &ignored, readScripts: false).prompt != nil { return }
        }
        guard canSwitch(window), Sidebar.selectedID(in: window) == original else { return }
        let focusGuard = BackgroundFocusGuard.capture()
        defer { _ = focusGuard.restoreIfGeminiStoleFocus() }
        // Moderate retry backoff (15s instead of 90s) so transient switch races recover quickly.
        sidebarQueue.deferVisit(id, until: now + 15)
        // AXPress can report invalidUIElement even on a successful sidebar switch.
        // Check the new selection rather than retrying the click.
        AXUIElementPerformAction(target, kAXPressAction as CFString)
        defer {
            if Sidebar.selectedID(in: window) == id,
               let previous = Sidebar.button(for: original, in: window) ?? source.buttons[original],
               canSwitch(window), emptyComposer(window) {
                AXUIElementPerformAction(previous, kAXPressAction as CFString)
                for _ in 0..<8 {
                    Thread.sleep(forTimeInterval: 0.1)
                    if let restored = Sidebar.selectedID(in: window), restored != id { break }
                }
                // Never strand Gemini in an unselected/ambiguous sidebar state after restoring off-screen original.
                if Sidebar.selectedID(in: window) == nil, canSwitch(window), emptyComposer(window) {
                    if let fallback = Sidebar.button(for: id, in: window) ?? Sidebar.button(for: Sidebar.newChat, in: window) {
                        AXUIElementPerformAction(fallback, kAXPressAction as CFString)
                    }
                }
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            guard canSwitch(window) else { return }
            guard let currentID = Sidebar.selectedID(in: window) else { continue }
            if currentID == original { continue }
            guard currentID == id else { return }
            if let split = Node(window).children.map(Node.init).filter({ $0.role == kAXGroupRole })
                .flatMap(\.children).map(Node.init).first(where: { $0.role == kAXSplitGroupRole }),
               let rightPane = split.children.last,
               findInteractiveQuestionCard(in: rightPane) != nil {
                // Interactive multiple-choice question cards are never auto-clicked; back off 45s.
                sidebarQueue.deferVisit(id, until: now + 45)
                return
            }
            guard let conversation = findConversation(in: Node(window)) else { continue }
            if hasFailedTurn(conversation) {
                sidebarQueue.deferVisit(id, until: .infinity)
                return
            }
            var ignored: [AXUIElement] = []
            guard let prompt = findRecentItems(in: conversation, watching: &ignored, readScripts: false).prompt,
                  let reviewText = prompt.reviewText else { continue }
            guard Self.backgroundEnabled, let rules = try? ApprovalRules.loadOrMigrate(),
                  rules.autoApprovesUnderYolo(reviewText, isLocalScript: false),
                  canSwitch(window), Sidebar.selectedID(in: window) == id,
                  let confirmed = prompt.recheck(text: reviewText) else { return }
            let result = pressReviewedPrompt(CommandReview(prompt: confirmed, command: reviewText))
            if case .pressed(_, dismissed: true) = result {
                sidebarQueue.deferVisit(id, until: now + 5)
                axLog.notice("Background approval card dismissed")
                log(confirmed.kind == .permission
                    ? "已自动放行后台会话中的 Gemini 权限确认卡片。"
                    : "已自动放行后台会话中的 Gemini 命令确认卡片。")
                Thread.sleep(forTimeInterval: 0.35)
                _ = tryAutoApproveGeminiMCPConnectSheet(in: application)
                // If additional red-flag conversations are still waiting, follow up quickly instead of waiting 12s.
                if pending.contains(where: { $0 != id && !visible.contains($0) }) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        guard let self, Self.backgroundEnabled else { return }
                        self.sweepRequested = true
                        self.scheduleScan()
                    }
                }
            }
            return
        }
    }

    private func hasFailedTurn(_ conversation: Conversation) -> Bool {
        var stack = Array(conversation.rows.suffix(4))
        for _ in 0..<36 {
            guard let node = stack.popLast() else { break }
            if node.identifier.hasPrefix("chat.failedTurnErr") { return true }
            stack.append(contentsOf: node.children.suffix(12).map(Node.init))
        }
        return false
    }

    private func canSwitch(_ window: AXUIElement) -> Bool {
        guard !Node(window).children.contains(where: { axValue($0, kAXRoleAttribute) as? String == kAXSheetRole }) else { return false }
        if axValue(application, kAXFrontmostAttribute) as? Bool == true {
            return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) > 5 &&
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown) > 5
        }
        return true
    }

    private func pressReviewedPrompt(_ review: CommandReview) -> ApprovalResult {
        guard case .geminiCard(let prompt) = review.target else { return .changed }
        let current: Prompt
        if let original = prompt.recheck(command: review.command) {
            current = original
        } else {
            let latest = findPrompts().prompts.filter {
                CFEqual($0.card, prompt.card) ||
                    (CFEqual($0.allow, prompt.allow))
            }
            guard latest.count == 1, let refreshed = latest.first?.recheck(command: review.command) else {
                axLog.notice("Review target changed before AXPress")
                return .changed
            }
            current = refreshed
        }
        let attempt = CommandReview(prompt: current, command: review.command)
        guard !pressed.contains(where: attempt.matches) else { return .changed }
        guard (axValue(current.allow, kAXEnabledAttribute) as? Bool) == true else {
            axLog.notice("Allow button unavailable before AXPress")
            return .pressed(.invalidUIElement, dismissed: false)
        }
        AXUIElementSetMessagingTimeout(current.allow, 2)
        let result = AXUIElementPerformAction(current.allow, kAXPressAction as CFString)
        axLog.notice("AXPress returned \(result.rawValue, privacy: .public)")
        guard result == .success || result == .cannotComplete else {
            return .pressed(result, dismissed: false)
        }
        pressed = Array(pressed.suffix(63)) + [attempt]
        for _ in 0..<6 {
            var roleRef: CFTypeRef?
            let allowState = AXUIElementCopyAttributeValue(current.allow, kAXRoleAttribute as CFString, &roleRef)
            if allowState == .invalidUIElement || current.recheck(text: review.command) == nil {
                axLog.notice("Approved card dismissed")
                return .pressed(result, dismissed: true)
            }
            Thread.sleep(forTimeInterval: 0.12)
        }
        return .pressed(result, dismissed: false)
    }

    func approveReview(_ review: CommandReview, completion: @escaping (ApprovalResult) -> Void) {
        work.async {
            let result = self.pressReviewedPrompt(review)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func updateSubscriptions(_ containers: [AXUIElement]) {
        guard let observer else { return }
        var uniqueContainers: [AXUIElement] = []
        for container in containers where !uniqueContainers.contains(where: { CFEqual($0, container) }) {
            uniqueContainers.append(container)
        }
        for old in watched where !uniqueContainers.contains(where: { CFEqual(old, $0) }) {
            for event in containerNotifications {
                AXObserverRemoveNotification(observer, old, event as CFString)
            }
        }
        for element in uniqueContainers where !watched.contains(where: { CFEqual(element, $0) }) {
            for event in containerNotifications {
                AXObserverAddNotification(observer, element, event as CFString, context)
            }
        }
        watched = uniqueContainers
    }
}
