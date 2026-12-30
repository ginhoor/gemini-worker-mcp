import AppKit
import CoreGraphics
import CryptoKit
import Foundation

// MARK: - 1. Deterministic Secret Redaction & Outbound Prompt Secret Guard (Freefall-inspired)

enum SecretRedactor {
  private struct PatternRule {
    let label: String
    let regex: NSRegularExpression
    let blockOutboundPrompt: Bool
  }

  private static let rules: [PatternRule] = {
    let specs: [(String, String, Bool)] = [
      (
        "private_key",
        #"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----[\s\S]*?(?:-----END (?:[A-Z0-9 ]+ )?PRIVATE KEY-----|$)"#,
        true
      ),
      (
        "worker_master_key",
        #"\bgwk_[A-Za-z0-9_-]{16,}\b"#,
        true
      ),
      (
        "worker_token",
        #"\bgwt1\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{16,}\b"#,
        true
      ),
      (
        "worker_api_key",
        #"(?<![A-Za-z0-9])gw_sk_[a-z0-9][a-z0-9-]{1,23}_[A-Za-z0-9_-]{16,}"#,
        true
      ),
      (
        "aws_access_key",
        #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#,
        false
      ),
      (
        "github_pat",
        #"\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|gho_[A-Za-z0-9]{20,})\b"#,
        false
      ),
      (
        "ai_api_key",
        #"\b(?:sk-ant-[A-Za-z0-9_-]{20,}|sk-proj-[A-Za-z0-9_-]{20,})\b"#,
        false
      ),
      (
        "google_api_key",
        #"\bAIza[0-9A-Za-z_-]{35}\b"#,
        false
      ),
    ]
    return specs.compactMap { label, pattern, block in
      guard let rx = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
      return PatternRule(label: label, regex: rx, blockOutboundPrompt: block)
    }
  }()

  /// Scrub high-confidence secrets from runtime logs before writing to `os.Logger` or log files.
  static func redactForLogs(_ text: String) -> String {
    guard !text.isEmpty else { return text }
    var out = text
    for rule in rules {
      let range = NSRange(out.startIndex..<out.endIndex, in: out)
      if rule.regex.firstMatch(in: out, options: [], range: range) != nil {
        out = rule.regex.stringByReplacingMatches(
          in: out,
          options: [],
          range: range,
          withTemplate: "[REDACTED:\(rule.label)]"
        )
      }
    }
    return out
  }

  /// Detect highest-severity credentials (PEM private keys and Gemini Worker's own remote MCP / API Gateway keys)
  /// that must never be accidentally pasted into an outbound Gemini prompt.
  static func detectBlockedOutboundSecret(in text: String) -> String? {
    guard !text.isEmpty else { return nil }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    for rule in rules where rule.blockOutboundPrompt {
      if rule.regex.firstMatch(in: text, options: [], range: range) != nil {
        return rule.label
      }
    }
    return nil
  }
}

enum PromptDirectiveGuard {
  private static let forbiddenDirectiveRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"#\s*gemini-(?:worker|ax)\s*:\s*(?:run|end)\b"#,
    options: [.caseInsensitive]
  )

  /// Detect local script execution protocol markers (`# gemini-worker:run`, `# gemini-ax:run`, etc.)
  /// that external HTTP API Gateway callers are strictly forbidden from injecting into prompts.
  static func detectForbiddenDirective(in text: String) -> String? {
    guard !text.isEmpty, let rx = forbiddenDirectiveRegex else { return nil }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = rx.firstMatch(in: text, options: [], range: range),
      let swiftRange = Range(match.range, in: text)
    else {
      return nil
    }
    return String(text[swiftRange])
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespaces)
  }
}

enum GatewayRedactor {
  private static let spacedMacOSPathRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern:
      #"(?:~\/|\/(?:Users|Library|Applications|Volumes|private|var|tmp)\/)[^\r\n"'`<>()\[\]{}]*?(?:Application Support\/Gemini(?: Desktop)? Worker(?:\/[^\s"'`<>()\[\]{}:;,]*)*|Gemini Worker\.app(?:\/[^\s"'`<>()\[\]{}:;,]*)*)"#,
    options: []
  )
  private static let knownSpacedSegmentRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern:
      #"(?:Application Support\/Gemini(?: Desktop)? Worker|Gemini Worker\.app)(?:\/[^\s"'`<>()\[\]{}:;,]*)*"#,
    options: []
  )
  private static let hostPathRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"(?:~\/|\/(?:Users|private|var|tmp|Applications|Volumes|etc|opt|Library)\/)[^\s"'`<>()\[\]{}]*"#,
    options: []
  )

  /// Scrub both secrets and host filesystem paths (including space-containing macOS paths and caller `dataDir`)
  /// before emitting text over the HTTP API Gateway or writing `api-gateway.log`.
  static func sanitizeText(_ text: String, extraPaths: [String] = []) -> String {
    guard !text.isEmpty else { return text }
    var out = SecretRedactor.redactForLogs(text)
    let normalizedExtra = extraPaths
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .sorted { $0.count > $1.count }
    for path in normalizedExtra {
      let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
      if !trimmed.isEmpty && out.contains(trimmed) {
        out = out.replacingOccurrences(of: trimmed, with: "[REDACTED:path]")
      }
    }
    for rx in [spacedMacOSPathRegex, knownSpacedSegmentRegex, hostPathRegex].compactMap({ $0 }) {
      let range = NSRange(out.startIndex..<out.endIndex, in: out)
      if rx.firstMatch(in: out, options: [], range: range) != nil {
        out = rx.stringByReplacingMatches(
          in: out, options: [], range: range, withTemplate: "[REDACTED:path]")
      }
    }
    return out
  }
}

// MARK: - 2. Observation Anchoring (NVIDIA NOCA-inspired stale-state / TOCTOU defense)

enum ObservationAnchor {
  /// Compute a compact 16-hex-char SHA-256 observation digest for a UI artifact
  /// (e.g., draft text or interactive question text) without leaking raw text into snapshots.
  static func shortHash(_ text: String) -> String {
    let normalized = text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let digest = SHA256.hash(data: Data(normalized.utf8))
    return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  /// Validate an optional caller-supplied anchor (`expected`, >= 8 hex chars) against live UI text.
  /// Returns `true` when `expected` is nil/empty (backward-compatible) or matches the SHA-256 prefix.
  static func matches(expected: String?, actualText: String) -> Bool {
    guard let raw = expected?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return true
    }
    let clean = raw.lowercased()
    guard clean.count >= 8,
      clean.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return false }
    let normalized = actualText
      .replacingOccurrences(of: "\r\n", with: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let fullHex = SHA256.hash(data: Data(normalized.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
    return fullHex.hasPrefix(clean)
  }
}

// MARK: - 3. Double-Esc Global Emergency Kill Switch (Freefall-inspired)

/// Pure state machine detecting two modifier-free physical Esc presses within 80ms–350ms.
struct DoubleEscapeDetector {
  static let minInterval: Double = 0.08
  static let maxInterval: Double = 0.35

  private(set) var lastEscapeAt: Double?

  mutating func recordKeyDown(keyCode: UInt16, hasModifiers: Bool, at timestamp: Double) -> Bool {
    // macOS virtual keyCode 53 = Escape.
    guard keyCode == 53, !hasModifiers else {
      lastEscapeAt = nil
      return false
    }
    if let prev = lastEscapeAt {
      let delta = timestamp - prev
      if delta >= Self.minInterval && delta <= Self.maxInterval {
        lastEscapeAt = nil
        return true
      }
      // Ignore key-repeat floods (< 80ms) without resetting baseline.
      if delta < Self.minInterval {
        return false
      }
    }
    lastEscapeAt = timestamp
    return false
  }
}

/// Thread-safe emergency-stop latch checked by `until(...)` loops so any in-flight AX wait
/// aborts immediately and runs `defer` cleanup blocks (PasteboardSnapshot & focus restoration).
final class EmergencyStop {
  static let shared = EmergencyStop()

  private let lock = NSLock()
  private var _epoch: UInt64 = 0
  private var _active: Bool = false
  private var _lastTriggeredAt: Double = 0
  private var _lastReason: String?

  var epoch: UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return _epoch
  }

  var isActive: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _active
  }

  var lastReason: String? {
    lock.lock()
    defer { lock.unlock() }
    return _lastReason
  }

  func isTripped(since capturedEpoch: UInt64) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return _epoch != capturedEpoch
  }

  @discardableResult
  func trigger(reason: String = "double_esc_kill_switch", writePauseFile: Bool = true) -> UInt64 {
    lock.lock()
    _epoch &+= 1
    _active = true
    _lastTriggeredAt = Date().timeIntervalSince1970
    _lastReason = reason
    let nextEpoch = _epoch
    lock.unlock()

    if writePauseFile {
      try? FileManager.default.createDirectory(
        at: WorkerPaths.data, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try? Data().write(to: WorkerPaths.paused, options: .atomic)
      QueueNotify.postQueueChanged()
    }
    log("紧急急停已触发（\(reason)）：已暂停派单并中止当前 AX 操作。")
    return nextEpoch
  }

  func clear() {
    lock.lock()
    _active = false
    _lastReason = nil
    lock.unlock()
  }
}

/// Passive global & local Esc key monitor (never consumes events, requires zero extra TCC permissions).
final class GlobalEscapeMonitor {
  private var globalToken: Any?
  private var localToken: Any?
  private var detector = DoubleEscapeDetector()
  private let isEnabled: () -> Bool
  private let onTrigger: () -> Void

  init(isEnabled: @escaping () -> Bool, onTrigger: @escaping () -> Void) {
    self.isEnabled = isEnabled
    self.onTrigger = onTrigger
  }

  deinit {
    stop()
  }

  func start() {
    stop()
    globalToken = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
      self?.handle(event)
    }
    localToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      self?.handle(event)
      return event  // Passive observer: never swallow Esc from any window.
    }
  }

  func stop() {
    if let globalToken { NSEvent.removeMonitor(globalToken) }
    if let localToken { NSEvent.removeMonitor(localToken) }
    globalToken = nil
    localToken = nil
  }

  private func handle(_ event: NSEvent) {
    guard isEnabled() else { return }
    // Require genuine hardware HID Esc press (reject synthetic CGEventPost presses).
    if let cg = event.cgEvent {
      let sourcePID = cg.getIntegerValueField(.eventSourceUnixProcessID)
      if sourcePID != 0 { return }
    }
    let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if detector.recordKeyDown(keyCode: event.keyCode, hasModifiers: !mods.isEmpty, at: event.timestamp) {
      EmergencyStop.shared.trigger(reason: "double_esc_kill_switch", writePauseFile: true)
      onTrigger()
    }
  }
}

// MARK: - 4. Hardware-Bound Local Physical Confirmation Gate (DeskDive-inspired)

enum PhysicalEventVerifier {
  /// Pure verification logic rejecting synthetic `CGEventPost` clicks and `AXPress` (non-mouse / PID != 0).
  static func isGenuineHardwareClick(isLeftMouseUp: Bool, sourcePID: Int64) -> Bool {
    isLeftMouseUp && sourcePID == 0
  }

  static func isGenuinePhysicalClick(_ event: NSEvent?) -> Bool {
    guard let event else { return false }
    guard event.type == .leftMouseUp else { return false }
    guard let cg = event.cgEvent else { return false }
    let sourcePID = cg.getIntegerValueField(.eventSourceUnixProcessID)
    return isGenuineHardwareClick(isLeftMouseUp: true, sourcePID: sourcePID)
  }
}

/// Custom NSButton that refuses Accessibility `AXPress` and synthetic `CGEventPost` clicks,
/// requiring a genuine physical hardware mouse click on the local Mac display.
final class PhysicalGateButton: NSButton {
  var onGenuinePhysicalConfirm: (() -> Void)?

  override func accessibilityPerformPress() -> Bool {
    // Hard architectural block: neither Accessibility API nor MCP can press this button.
    return false
  }

  override func mouseUp(with event: NSEvent) {
    let pt = convert(event.locationInWindow, from: nil)
    guard bounds.contains(pt) else {
      super.mouseUp(with: event)
      return
    }
    if PhysicalEventVerifier.isGenuinePhysicalClick(event) {
      onGenuinePhysicalConfirm?()
    } else {
      log("物理确认门禁拦截了一次非硬件事件源点击尝试。")
      NSSound.beep()
    }
  }

  override func performClick(_ sender: Any?) {
    // Reject programmatic clicks.
  }
}

/// Floating fail-closed confirmation HUD with a 30-second countdown.
/// Cannot be bypassed by MCP, Accessibility `AXPress`, or synthetic `CGEventPost`.
enum PhysicalConfirmGate {
  static func requestConfirmation(
    title: String,
    detail: String,
    confirmLabel: String,
    timeoutSeconds: Int = 30
  ) -> Bool {
    // If running in a headless/test process without an active GUI run loop, fail closed immediately.
    guard NSApp != nil, Bundle.main.bundleURL.pathExtension == "app" else {
      return false
    }
    let sem = DispatchSemaphore(value: 0)
    var approved = false

    DispatchQueue.main.async {
      let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 420, height: 196),
        styleMask: [.titled, .nonactivatingPanel, .hudWindow],
        backing: .buffered,
        defer: false
      )
      panel.title = L("Gemini Worker · 本地物理确认门禁", "Gemini Worker · Physical Confirm Gate")
      panel.isFloatingPanel = true
      panel.level = .floating
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      panel.hidesOnDeactivate = false
      panel.center()

      var finished = false
      var remaining = max(5, timeoutSeconds)
      var countdownTimer: Timer?

      func finish(_ ok: Bool) {
        guard !finished else { return }
        finished = true
        countdownTimer?.invalidate()
        countdownTimer = nil
        approved = ok
        panel.orderOut(nil)
        sem.signal()
      }

      let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 196))

      let titleLbl = NSTextField(labelWithString: title)
      titleLbl.font = NSFont.boldSystemFont(ofSize: 14)
      titleLbl.frame = NSRect(x: 20, y: 152, width: 380, height: 24)
      content.addSubview(titleLbl)

      let detailLbl = NSTextField(wrappingLabelWithString: detail)
      detailLbl.font = NSFont.systemFont(ofSize: 12)
      detailLbl.textColor = .secondaryLabelColor
      detailLbl.frame = NSRect(x: 20, y: 74, width: 380, height: 72)
      content.addSubview(detailLbl)

      let timerLbl = NSTextField(
        labelWithString: L(
          "请用物理鼠标点击确认（\(remaining)s 后自动拒绝）",
          "Click with a physical mouse to confirm (auto-denies in \(remaining)s)"))
      timerLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      timerLbl.textColor = .tertiaryLabelColor
      timerLbl.frame = NSRect(x: 20, y: 50, width: 380, height: 18)
      content.addSubview(timerLbl)

      let cancelBtn = NSButton(title: L("取消", "Cancel"), target: nil, action: nil)
      cancelBtn.bezelStyle = .rounded
      cancelBtn.frame = NSRect(x: 20, y: 14, width: 100, height: 28)
      let cancelProxy = BlockActionTarget { finish(false) }
      cancelBtn.target = cancelProxy
      cancelBtn.action = #selector(BlockActionTarget.invoke)
      objc_setAssociatedObject(panel, "cancelProxy", cancelProxy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
      content.addSubview(cancelBtn)

      let confirmBtn = PhysicalGateButton(title: confirmLabel, target: nil, action: nil)
      confirmBtn.bezelStyle = .rounded
      confirmBtn.contentTintColor = .systemRed
      confirmBtn.frame = NSRect(x: 210, y: 14, width: 190, height: 28)
      confirmBtn.onGenuinePhysicalConfirm = { finish(true) }
      content.addSubview(confirmBtn)

      panel.contentView = content
      panel.orderFrontRegardless()

      countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
        remaining -= 1
        if remaining <= 0 {
          finish(false)
        } else {
          timerLbl.stringValue = L(
            "请用物理鼠标点击确认（\(remaining)s 后自动拒绝）",
            "Click with a physical mouse to confirm (auto-denies in \(remaining)s)")
        }
      }
    }

    _ = sem.wait(timeout: .now() + Double(max(5, timeoutSeconds) + 3))
    return approved
  }
}

private final class BlockActionTarget: NSObject {
  let block: () -> Void
  init(_ block: @escaping () -> Void) { self.block = block }
  @objc func invoke() { block() }
}
