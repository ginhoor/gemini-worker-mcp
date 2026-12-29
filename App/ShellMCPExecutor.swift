import Darwin
import Foundation

final class ShellLogStore {
  static let maxLogFiles = 32
  static let maxLogAgeSeconds: TimeInterval = 24 * 60 * 60
  static let minReadLimit = 1
  static let maxReadLimit = 65_536
  static let defaultReadLimit = 12_000

  private static let logIDRegex = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_-]{1,64}$"#)

  let directory: URL
  private let lock = NSLock()
  private var counter: UInt64 = 0

  init(dataDir: URL) {
    self.directory = dataDir.appendingPathComponent("shell-logs", isDirectory: true)
  }

  private func ensureDirectory() throws {
    let fm = FileManager.default
    try fm.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
  }

  private func nextLogID() -> String {
    lock.lock()
    counter &+= 1
    let seq = counter
    lock.unlock()
    return "exec-\(getpid())-\(seq)"
  }

  private static func isValidLogID(_ logID: String) -> Bool {
    guard !logID.isEmpty else { return false }
    let range = NSRange(logID.startIndex..<logID.endIndex, in: logID)
    return logIDRegex.firstMatch(in: logID, options: [], range: range) != nil
  }

  @discardableResult
  func save(redactedText: String) throws -> (logID: String, totalChars: Int) {
    try ensureDirectory()
    let logID = nextLogID()
    let fileURL = directory.appendingPathComponent("\(logID).log")
    let data = Data(redactedText.utf8)

    let fd = Darwin.open(
      fileURL.path,
      O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC,
      0o600
    )
    guard fd >= 0 else {
      throw Problem("[LOG_WRITE_FAILED] Unable to persist shell execution log.")
    }
    _ = Darwin.fchmod(fd, 0o600)
    defer { Darwin.close(fd) }

    try data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return }
      var offset = 0
      while offset < rawBuf.count {
        let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
        if written > 0 {
          offset += written
        } else if written < 0 && errno == EINTR {
          continue
        } else {
          throw Problem("[LOG_WRITE_FAILED] Failed writing shell execution log.")
        }
      }
    }

    prune()
    return (logID, redactedText.unicodeScalars.count)
  }

  func readLog(
    logID: String,
    offset: Int = 0,
    limit: Int = ShellLogStore.defaultReadLimit
  ) throws -> (text: String, offset: Int, returned: Int, total: Int, hasMore: Bool) {
    guard Self.isValidLogID(logID) else {
      throw Problem("[INVALID_LOG_ID] Invalid log_id format.")
    }
    guard offset >= 0 else {
      throw Problem("[INVALID_PARAM] offset must be >= 0.")
    }
    guard (Self.minReadLimit...Self.maxReadLimit).contains(limit) else {
      throw Problem(
        "[INVALID_PARAM] limit must be between \(Self.minReadLimit) and \(Self.maxReadLimit)."
      )
    }

    let fileURL = directory.appendingPathComponent("\(logID).log")
    let (_, data) = try SafeAttachmentReader.readRegularFileBounded(
      path: fileURL.path,
      maxBytes: ShellMCPExecutor.maxCaptureBytes + (4 * 1024 * 1024),
      allowSecretPaths: true,
      allowEmpty: true
    )
    let full = String(decoding: data, as: UTF8.self)
    let scalars = full.unicodeScalars
    let total = scalars.count
    guard offset < total else {
      return ("", offset, 0, total, false)
    }
    let startIdx = scalars.index(scalars.startIndex, offsetBy: offset)
    let count = min(limit, total - offset)
    let endIdx = scalars.index(startIdx, offsetBy: count)
    let slice = String(scalars[startIdx..<endIdx])
    return (slice, offset, count, total, offset + count < total)
  }

  func prune(now: Date = Date()) {
    let fm = FileManager.default
    guard
      let items = try? fm.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    else { return }

    let cutoff = now.addingTimeInterval(-Self.maxLogAgeSeconds)
    var entries: [(url: URL, mtime: Date)] = []
    for url in items where url.pathExtension == "log" {
      let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
      guard vals?.isRegularFile == true else { continue }
      let mtime = vals?.contentModificationDate ?? .distantPast
      if mtime < cutoff {
        try? fm.removeItem(at: url)
      } else {
        entries.append((url, mtime))
      }
    }
    if entries.count > Self.maxLogFiles {
      entries.sort { $0.mtime > $1.mtime }
      for item in entries.dropFirst(Self.maxLogFiles) {
        try? fm.removeItem(at: item.url)
      }
    }
  }

  /// Decodes UTF-8 bytes while trimming up to 3 incomplete trailing multi-byte sequence bytes
  /// if capture stopped mid-character at the byte cap.
  static func utf8SafeDecode(_ data: Data, trimIncompleteTail: Bool) -> String {
    guard !data.isEmpty else { return "" }
    var slice = data
    if trimIncompleteTail {
      let bytes = Array(data.suffix(4))
      var contCount = 0
      var idx = bytes.count - 1
      while idx >= 0 && (bytes[idx] & 0xC0) == 0x80 {
        contCount += 1
        idx -= 1
      }
      if idx >= 0 {
        let lead = bytes[idx]
        let expectedLen: Int
        if lead < 0x80 {
          expectedLen = 1
        } else if (lead & 0xE0) == 0xC0 {
          expectedLen = 2
        } else if (lead & 0xF0) == 0xE0 {
          expectedLen = 3
        } else if (lead & 0xF8) == 0xF0 {
          expectedLen = 4
        } else {
          expectedLen = 0
        }
        if expectedLen > 1 && (1 + contCount) < expectedLen {
          slice = data.dropLast(1 + contCount)
        }
      }
    }
    return String(decoding: slice, as: UTF8.self)
  }

  static func tailScalars(_ text: String, maxChars: Int) -> (text: String, totalChars: Int, truncated: Bool) {
    let scalars = text.unicodeScalars
    let total = scalars.count
    guard total > maxChars else {
      return (text, total, false)
    }
    let startOffset = total - max(0, maxChars)
    let startIdx = scalars.index(scalars.startIndex, offsetBy: startOffset)
    return (String(scalars[startIdx...]), total, true)
  }
}

final class ShellAuditLogger {
  let logURL: URL
  private let lock = NSLock()
  private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()

  init(dataDir: URL? = nil, customURL: URL? = nil) {
    if let customURL {
      self.logURL = customURL
    } else if ProcessInfo.processInfo.environment["GEMINI_WORKER_DATA_DIR"] != nil, let dataDir {
      self.logURL = dataDir.appendingPathComponent("shell-mcp-audit.jsonl")
    } else {
      self.logURL = WorkerLogger.logDirectory.appendingPathComponent("shell-mcp-audit.jsonl")
    }
  }

  func record(
    tool: String,
    ok: Bool,
    exitCode: Int32? = nil,
    timedOut: Bool = false,
    cancelled: Bool = false,
    elapsedMs: Int = 0,
    totalChars: Int = 0,
    truncated: Bool = false,
    captureCapped: Bool = false,
    blockedReason: String? = nil
  ) {
    var entry: [String: Any] = [
      "ts": isoFormatter.string(from: Date()),
      "tool": tool,
      "ok": ok,
      "timed_out": timedOut,
      "cancelled": cancelled,
      "elapsed_ms": elapsedMs,
      "total_chars": totalChars,
      "truncated": truncated,
      "capture_capped": captureCapped,
    ]
    if let exitCode {
      entry["exit_code"] = Int(exitCode)
    }
    if let blockedReason, !blockedReason.isEmpty {
      entry["blocked_reason"] = SecretRedactor.redactForLogs(blockedReason)
    }
    guard
      let jsonData = try? JSONSerialization.data(
        withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes])
    else { return }
    var line = jsonData
    line.append(0x0A)

    lock.lock()
    defer { lock.unlock() }
    let parent = logURL.deletingLastPathComponent()
    try? FileManager.default.createDirectory(
      at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)

    let fd = Darwin.open(
      logURL.path,
      O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
      0o600
    )
    guard fd >= 0 else { return }
    _ = Darwin.fchmod(fd, 0o600)
    defer { Darwin.close(fd) }
    line.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return }
      var written = 0
      while written < rawBuf.count {
        let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
        if n > 0 {
          written += n
        } else if n < 0 && errno == EINTR {
          continue
        } else {
          break
        }
      }
    }
  }
}

final class ShellMCPExecutor {
  static let maxCaptureBytes = 20 * 1024 * 1024
  static let maxOutputCharsRange = 256...64_000

  let logStore: ShellLogStore
  let auditLogger: ShellAuditLogger

  init(dataDir: URL, auditLogURL: URL? = nil) {
    self.logStore = ShellLogStore(dataDir: dataDir)
    self.auditLogger = ShellAuditLogger(dataDir: dataDir, customURL: auditLogURL)
  }

  func hostExec(
    command: String,
    cwd: String,
    timeoutSeconds: Int?,
    maxOutputChars: Int?,
    envJSON: String?,
    config: ShellMCPConfig,
    isCancelled: () -> Bool = { false }
  ) throws -> [String: Any] {
    let startNanos = DispatchTime.now().uptimeNanoseconds
    func failAudit(_ reason: String) {
      let ms = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
      auditLogger.record(tool: "host_exec", ok: false, elapsedMs: ms, blockedReason: reason)
    }

    do {
      try ShellMCPPolicy.requireEnabled(config)
      try config.validate()
      try ShellMCPPolicy.validateCommand(command)
      let resolvedCwd = try ShellMCPPolicy.canonicalizeAndAuthorizePath(
        cwd, allowedRoots: config.allowedRoots, allowCreate: false)
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: resolvedCwd, isDirectory: &isDir), isDir.boolValue
      else {
        throw Problem("[INVALID_CWD] Working directory does not exist or is not a directory.")
      }

      let effectiveTimeout = timeoutSeconds ?? config.defaultTimeoutSeconds
      guard (1...config.maxTimeoutSeconds).contains(effectiveTimeout) else {
        throw Problem(
          "[INVALID_PARAM] timeout_seconds must be between 1 and \(config.maxTimeoutSeconds)."
        )
      }
      let effectiveMaxOutput = maxOutputChars ?? config.maxOutputChars
      guard Self.maxOutputCharsRange.contains(effectiveMaxOutput) else {
        throw Problem(
          "[INVALID_PARAM] max_output_chars must be between \(Self.maxOutputCharsRange.lowerBound) and \(Self.maxOutputCharsRange.upperBound)."
        )
      }
      let env = try ShellMCPPolicy.sanitizeEnvironment(
        defaults: config.envDefaults,
        overridesJSON: envJSON
      )

      let procResult = ProcessGroupLauncher.runSync(
        executable: "/bin/zsh",
        arguments: ["-lc", command],
        cwd: resolvedCwd,
        environment: env,
        timeout: TimeInterval(effectiveTimeout),
        maxCaptureBytes: Self.maxCaptureBytes,
        killGraceSeconds: 1.5,
        pollForCancel: true,
        isCancelled: isCancelled
      )
      if let err = procResult.launchError {
        throw Problem("[EXEC_LAUNCH_FAILED] \(err)")
      }

      let decoded = ShellLogStore.utf8SafeDecode(
        procResult.data,
        trimIncompleteTail: procResult.captureCapped
      )
      let redacted = SecretRedactor.redactForLogs(decoded)
      let saved = try logStore.save(redactedText: redacted)
      let tail = ShellLogStore.tailScalars(redacted, maxChars: effectiveMaxOutput)

      auditLogger.record(
        tool: "host_exec",
        ok: !procResult.timedOut && !procResult.cancelled && procResult.exitCode == 0,
        exitCode: procResult.exitCode,
        timedOut: procResult.timedOut,
        cancelled: procResult.cancelled,
        elapsedMs: procResult.elapsedMs,
        totalChars: tail.totalChars,
        truncated: tail.truncated,
        captureCapped: procResult.captureCapped
      )

      return [
        "exit_code": Int(procResult.exitCode),
        "timed_out": procResult.timedOut,
        "cancelled": procResult.cancelled,
        "elapsed_ms": procResult.elapsedMs,
        "log_id": saved.logID,
        "total_chars": tail.totalChars,
        "total_bytes": procResult.totalBytes,
        "returned_chars": tail.text.unicodeScalars.count,
        "truncated": tail.truncated,
        "capture_capped": procResult.captureCapped,
        "output": tail.text,
      ]
    } catch let e as Problem {
      failAudit(e.message)
      throw e
    }
  }
}
