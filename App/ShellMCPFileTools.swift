import Darwin
import Foundation

enum ShellSearchBackend: String {
  case auto
  case rg
  case gitGrep = "git_grep"
  case swiftFallback = "swift_fallback"
}

enum ShellMCPFileTools {
  static let maxBatchFiles = 20
  static let maxBytesPerFile = 40 * 1024
  static let maxBytesPerCall = 120 * 1024
  static let maxReadableFileBytes = 20 * 1024 * 1024
  static let maxSearchLineBytes = 500
  static let maxSearchTotalBytes = 60 * 1024
  static let searchTimeoutSeconds: TimeInterval = 30
  static let maxSearchMatchesRange = 1...500
  static let defaultSearchMatches = 100
  static let maxFallbackFileBytes = 4 * 1024 * 1024

  private struct EditHunk {
    let target: String
    let replacement: String
    let expectedOccurrences: Int
  }

  /// Validates containment, blocks protected secret paths, and refuses symlink leaves.
  private static func authorizeRegularFilePath(
    _ rawPath: String,
    allowedRoots: [String]
  ) throws -> String {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("\0"),
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else {
      throw Problem("[INVALID_PATH] File path is empty or contains invalid characters.")
    }
    let expanded = (trimmed as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else {
      throw Problem("[INVALID_PATH] File path must be an absolute path or ~/path.")
    }

    if ShellMCPPolicy.isProtectedSecretPath(trimmed)
      || ShellMCPPolicy.isProtectedSecretPath(expanded)
    {
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to access protected credential or secret path.")
    }

    let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
    if ShellMCPPolicy.isProtectedSecretPath(standardized) {
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to access protected credential or secret path.")
    }

    // Check symlink target first so escapes and secret-pointing symlinks report clear errors.
    var lst = stat()
    let hasLstat = (Darwin.lstat(standardized, &lst) == 0)
    if hasLstat && (lst.st_mode & S_IFMT) == S_IFLNK {
      let resolvedTarget = URL(fileURLWithPath: standardized).resolvingSymlinksInPath().path
      if ShellMCPPolicy.isProtectedSecretPath(resolvedTarget) {
        throw Problem("[SECRET_PATH_BLOCKED] Symlink resolves to a protected credential or secret path.")
      }
      let canonicalRoots = allowedRoots.compactMap(ShellMCPPolicy.canonicalizeRoot)
      guard !canonicalRoots.isEmpty else {
        throw Problem("[SHELL_MCP_NO_ALLOWED_ROOTS] shell_mcp has no valid configured allowed_roots.")
      }
      if !canonicalRoots.contains(where: { ShellMCPPolicy.isStrictSubpath(resolvedTarget, of: $0) }) {
        throw Problem("[PATH_OUTSIDE_ALLOWED_ROOTS] Requested path is outside configured allowed_roots.")
      }
      throw Problem("[SYMLINK_REFUSED] Symlink refused for safety.")
    }

    // Validate canonicalized parent directory against allowed_roots (handles macOS /var -> /private/var).
    let parentURL = URL(fileURLWithPath: standardized).deletingLastPathComponent()
    let leafName = URL(fileURLWithPath: standardized).lastPathComponent
    let resolvedParent = try ShellMCPPolicy.canonicalizeAndAuthorizePath(
      parentURL.path, allowedRoots: allowedRoots, allowCreate: false)
    let authorizedPath = URL(fileURLWithPath: resolvedParent).appendingPathComponent(leafName).path
    if ShellMCPPolicy.isProtectedSecretPath(authorizedPath) {
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to access protected credential or secret path.")
    }
    return authorizedPath
  }

  /// Opens a regular file via single fd (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`),
  /// permitting empty files (`st_size == 0`) and returning the POSIX mode bits.
  private static func openAndReadRegularFile(
    authorizedPath: String,
    maxBytes: Int = maxReadableFileBytes
  ) throws -> (data: Data, mode: mode_t) {
    let fd = Darwin.open(authorizedPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 {
      let err = errno
      if err == ELOOP {
        throw Problem("[SYMLINK_REFUSED] Symlink refused for safety.")
      }
      throw Problem("[FILE_READ_FAILED] File not found or unreadable.")
    }
    defer { Darwin.close(fd) }

    var st = stat()
    guard Darwin.fstat(fd, &st) == 0 else {
      throw Problem("[FILE_READ_FAILED] Unable to inspect file metadata.")
    }
    guard (st.st_mode & S_IFMT) == S_IFREG else {
      throw Problem("[NOT_REGULAR_FILE] Path is not a regular file.")
    }
    if st.st_size < 0 || Int64(st.st_size) > Int64(maxBytes) {
      throw Problem("[FILE_TOO_LARGE] File exceeds maximum readable size of \(maxBytes) bytes.")
    }

    var out = Data()
    out.reserveCapacity(max(0, Int(st.st_size)))
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let n = buffer.withUnsafeMutableBytes { ptr -> Int in
        guard let base = ptr.baseAddress else { return -1 }
        return Darwin.read(fd, base, ptr.count)
      }
      if n > 0 {
        if out.count + n > maxBytes {
          throw Problem("[FILE_TOO_LARGE] File exceeds maximum readable size of \(maxBytes) bytes.")
        }
        out.append(contentsOf: buffer.prefix(n))
      } else if n == 0 {
        break
      } else {
        let err = errno
        if err == EINTR { continue }
        if err == EAGAIN || err == EWOULDBLOCK {
          throw Problem("[NOT_REGULAR_FILE] Non-blocking read aborted on special file.")
        }
        throw Problem("[FILE_READ_FAILED] Failed reading file.")
      }
    }
    return (out, st.st_mode & 0o7777)
  }

  static func readFiles(
    paths: [String],
    startLine: Int?,
    endLine: Int?,
    config: ShellMCPConfig,
    auditLogger: ShellAuditLogger? = nil
  ) throws -> [String: Any] {
    let startNanos = DispatchTime.now().uptimeNanoseconds
    func failAudit(_ reason: String) {
      let ms = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
      auditLogger?.record(tool: "read_files", ok: false, elapsedMs: ms, blockedReason: reason)
    }

    do {
      try ShellMCPPolicy.requireEnabled(config)
      guard !paths.isEmpty else {
        throw Problem("[INVALID_PARAM] paths must contain at least 1 file path.")
      }
      guard paths.count <= maxBatchFiles else {
        throw Problem("[INVALID_PARAM] At most \(maxBatchFiles) files may be read per call.")
      }
      if let s = startLine, s < 1 {
        throw Problem("[INVALID_PARAM] start_line must be >= 1.")
      }
      if let e = endLine, e < 1 {
        throw Problem("[INVALID_PARAM] end_line must be >= 1.")
      }
      if let s = startLine, let e = endLine, e < s {
        throw Problem("[INVALID_PARAM] end_line must be >= start_line.")
      }

      // Authorize all paths upfront so any security violation fails closed atomically.
      let authorizedPaths = try paths.map { raw in
        (raw: raw, resolved: try authorizeRegularFilePath(raw, allowedRoots: config.allowedRoots))
      }

      var remainingCallBytes = maxBytesPerCall
      var sections: [String] = []
      var fileSummaries: [[String: Any]] = []
      var anyTruncated = false

      for item in authorizedPaths {
        if remainingCallBytes <= 0 {
          anyTruncated = true
          sections.append("=== \(item.raw) ===\n... [call budget of \(maxBytesPerCall) bytes reached; read remaining files in another call]")
          fileSummaries.append(["path": item.raw, "truncated": true, "bytes_returned": 0])
          continue
        }

        let (data, _) = try openAndReadRegularFile(authorizedPath: item.resolved)
        if data.prefix(8192).contains(0) {
          sections.append("=== \(item.raw) ===\n[binary file omitted (\(data.count) bytes)]")
          fileSummaries.append(["path": item.raw, "binary": true, "bytes_total": data.count, "bytes_returned": 0])
          continue
        }

        let rawText = String(decoding: data, as: UTF8.self)
        let lines = rawText.isEmpty ? [] : rawText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let totalLines = lines.count

        let firstLine = startLine ?? 1
        let lastRequested = min(endLine ?? totalLines, totalLines)

        let fileBudget = min(maxBytesPerFile, remainingCallBytes)
        var outLines: [String] = []
        var usedBytes = 0
        var lastEmittedLine = firstLine - 1
        var truncatedFile = false

        if totalLines == 0 {
          outLines.append("(empty file)")
        } else if firstLine <= totalLines {
          for lineNum in firstLine...lastRequested {
            let formatted = "\(lineNum): \(lines[lineNum - 1])"
            let lineBytes = formatted.utf8.count + (outLines.isEmpty ? 0 : 1)
            if usedBytes + lineBytes > fileBudget {
              if outLines.isEmpty {
                // Always emit at least a safe prefix of the first requested line so callers make progress.
                let prefix = truncateUTF8Bytes(formatted, maxBytes: max(1, fileBudget - 3))
                outLines.append(prefix + "...")
                usedBytes += outLines[0].utf8.count
                lastEmittedLine = lineNum
              }
              truncatedFile = true
              break
            }
            outLines.append(formatted)
            usedBytes += lineBytes
            lastEmittedLine = lineNum
          }
          if !truncatedFile && lastEmittedLine < totalLines && endLine != nil && lastRequested < totalLines {
            // Explicit end_line slice finished cleanly.
          } else if truncatedFile && lastEmittedLine < totalLines {
            anyTruncated = true
          }
        }

        var body = outLines.joined(separator: "\n")
        if truncatedFile {
          let nextLine = min(totalLines, max(firstLine, lastEmittedLine) + 1)
          body += "\n... [truncated at line \(lastEmittedLine); call read_files with start_line=\(nextLine)]"
        }
        remainingCallBytes -= min(remainingCallBytes, body.utf8.count)
        sections.append("=== \(item.raw) (lines \(totalLines == 0 ? 0 : firstLine)-\(lastEmittedLine) of \(totalLines)) ===\n\(body)")
        fileSummaries.append([
          "path": item.raw,
          "total_lines": totalLines,
          "start_line": totalLines == 0 ? 0 : firstLine,
          "end_line": lastEmittedLine,
          "truncated": truncatedFile,
          "bytes_returned": body.utf8.count,
        ])
      }

      let combined = sections.joined(separator: "\n\n")
      let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
      auditLogger?.record(
        tool: "read_files",
        ok: true,
        elapsedMs: elapsedMs,
        totalChars: combined.unicodeScalars.count,
        truncated: anyTruncated
      )
      return [
        "file_count": paths.count,
        "truncated": anyTruncated,
        "files": fileSummaries,
        "output": combined,
      ]
    } catch let e as Problem {
      failAudit(e.message)
      throw e
    }
  }

  private static func parseEditHunks(
    target: String?,
    replacement: String?,
    expectedOccurrences: Int?,
    editsJSON: String?
  ) throws -> [EditHunk] {
    let hasEditsJSON = (editsJSON?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
    let hasSingleFields = (target != nil || replacement != nil || expectedOccurrences != nil)
    if hasEditsJSON && hasSingleFields {
      throw Problem(
        "[INVALID_PARAM] edits_json is mutually exclusive with target/replacement/expected_occurrences."
      )
    }

    if let editsJSON, hasEditsJSON {
      guard let data = editsJSON.data(using: .utf8),
        let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
        !arr.isEmpty
      else {
        throw Problem("[INVALID_PARAM] edits_json must be a non-empty JSON array of edit objects.")
      }
      var hunks: [EditHunk] = []
      for (idx, item) in arr.enumerated() {
        guard let tgt = item["target"] as? String, !tgt.isEmpty else {
          throw Problem("[INVALID_PARAM] edits_json[\(idx)].target must be a non-empty string.")
        }
        guard let repl = item["replacement"] as? String else {
          throw Problem("[INVALID_PARAM] edits_json[\(idx)].replacement must be a string.")
        }
        var expected = 1
        if let rawExp = item["expected_occurrences"], !(rawExp is NSNull) {
          guard CFGetTypeID(rawExp as CFTypeRef) != CFBooleanGetTypeID() else {
            throw Problem("[INVALID_PARAM] edits_json[\(idx)].expected_occurrences must be an integer.")
          }
          if let i = rawExp as? Int {
            expected = i
          } else if let d = rawExp as? Double, d.rounded() == d {
            expected = Int(d)
          } else {
            throw Problem("[INVALID_PARAM] edits_json[\(idx)].expected_occurrences must be an integer.")
          }
        }
        guard expected >= 1 else {
          throw Problem("[INVALID_PARAM] edits_json[\(idx)].expected_occurrences must be >= 1.")
        }
        hunks.append(EditHunk(target: tgt, replacement: repl, expectedOccurrences: expected))
      }
      return hunks
    }

    guard let tgt = target, !tgt.isEmpty else {
      throw Problem("[INVALID_PARAM] Either target+replacement or edits_json is required.")
    }
    guard let repl = replacement else {
      throw Problem("[INVALID_PARAM] replacement is required when target is specified.")
    }
    let expected = expectedOccurrences ?? 1
    guard expected >= 1 else {
      throw Problem("[INVALID_PARAM] expected_occurrences must be >= 1.")
    }
    return [EditHunk(target: tgt, replacement: repl, expectedOccurrences: expected)]
  }

  private static func countNonOverlappingOccurrences(of needle: String, in haystack: String) -> Int {
    guard !needle.isEmpty else { return 0 }
    var count = 0
    var searchStart = haystack.startIndex
    while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
      count += 1
      searchStart = range.upperBound
    }
    return count
  }

  static func editFile(
    path: String,
    target: String?,
    replacement: String?,
    editsJSON: String?,
    expectedOccurrences: Int?,
    config: ShellMCPConfig,
    auditLogger: ShellAuditLogger? = nil
  ) throws -> [String: Any] {
    let startNanos = DispatchTime.now().uptimeNanoseconds
    func failAudit(_ reason: String) {
      let ms = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
      auditLogger?.record(tool: "edit_file", ok: false, elapsedMs: ms, blockedReason: reason)
    }

    do {
      try ShellMCPPolicy.requireEnabled(config)
      let authorizedPath = try authorizeRegularFilePath(path, allowedRoots: config.allowedRoots)
      let hunks = try parseEditHunks(
        target: target,
        replacement: replacement,
        expectedOccurrences: expectedOccurrences,
        editsJSON: editsJSON
      )

      let (origData, origMode) = try openAndReadRegularFile(authorizedPath: authorizedPath)
      guard let origText = String(data: origData, encoding: .utf8) else {
        throw Problem("[INVALID_ENCODING] Target file is not valid UTF-8 text.")
      }

      // Apply all hunks in memory first so failures leave the file completely untouched.
      var updatedText = origText
      var totalReplacements = 0
      for (idx, hunk) in hunks.enumerated() {
        let count = countNonOverlappingOccurrences(of: hunk.target, in: updatedText)
        guard count == hunk.expectedOccurrences else {
          throw Problem(
            "[EDIT_MATCH_MISMATCH] Edit #\(idx + 1) expected \(hunk.expectedOccurrences) occurrence(s), found \(count). File unchanged."
          )
        }
        updatedText = updatedText.replacingOccurrences(of: hunk.target, with: hunk.replacement)
        totalReplacements += count
      }

      let outData = Data(updatedText.utf8)
      let parentDir = URL(fileURLWithPath: authorizedPath).deletingLastPathComponent()
      let tmpURL = parentDir.appendingPathComponent(".gemini-shell-tmp-\(UUID().uuidString)")

      let tmpFD = Darwin.open(
        tmpURL.path,
        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
        origMode
      )
      guard tmpFD >= 0 else {
        throw Problem("[FILE_WRITE_FAILED] Unable to create temporary file for atomic write.")
      }
      var tempUnlinked = false
      defer {
        if !tempUnlinked {
          _ = Darwin.unlink(tmpURL.path)
        }
      }

      _ = Darwin.fchmod(tmpFD, origMode)
      var writeErr: Int32 = 0
      outData.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        var offset = 0
        while offset < rawBuf.count {
          let n = Darwin.write(tmpFD, base.advanced(by: offset), rawBuf.count - offset)
          if n > 0 {
            offset += n
          } else if n < 0 && errno == EINTR {
            continue
          } else {
            writeErr = errno
            break
          }
        }
      }
      if writeErr == 0 && Darwin.fsync(tmpFD) != 0 {
        writeErr = errno
      }
      _ = Darwin.close(tmpFD)
      guard writeErr == 0 else {
        throw Problem("[FILE_WRITE_FAILED] Failed writing temporary file (errno \(writeErr)).")
      }
      guard Darwin.rename(tmpURL.path, authorizedPath) == 0 else {
        throw Problem("[FILE_WRITE_FAILED] Atomic rename failed (errno \(errno)).")
      }
      tempUnlinked = true

      let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
      auditLogger?.record(
        tool: "edit_file",
        ok: true,
        elapsedMs: elapsedMs,
        totalChars: updatedText.unicodeScalars.count
      )
      return [
        "path": authorizedPath,
        "edits_applied": hunks.count,
        "total_replacements": totalReplacements,
        "bytes_written": outData.count,
      ]
    } catch let e as Problem {
      failAudit(e.message)
      throw e
    }
  }

  private static func locateExecutable(_ candidates: [String]) -> String? {
    let fm = FileManager.default
    for path in candidates where fm.isExecutableFile(atPath: path) {
      return path
    }
    return nil
  }

  static func truncateUTF8Bytes(_ text: String, maxBytes: Int) -> String {
    guard maxBytes > 0 else { return "" }
    if text.utf8.count <= maxBytes { return text }
    var out = ""
    out.reserveCapacity(min(text.count, maxBytes))
    var bytes = 0
    for scalar in text.unicodeScalars {
      let sBytes = scalar.utf8.count
      if bytes + sBytes > maxBytes { break }
      out.unicodeScalars.append(scalar)
      bytes += sBytes
    }
    return out
  }

  private static func formatMatchLine(_ raw: String) -> String {
    if raw.utf8.count <= maxSearchLineBytes {
      return raw
    }
    return truncateUTF8Bytes(raw, maxBytes: max(1, maxSearchLineBytes - 3)) + "..."
  }

  private static func extractMatchFilePath(fromLine line: String) -> String? {
    guard let colon = line.firstIndex(of: ":") else { return nil }
    return String(line[..<colon])
  }

  static func rgSearch(
    pattern: String,
    cwd: String,
    glob: String?,
    maxMatches: Int?,
    config: ShellMCPConfig,
    auditLogger: ShellAuditLogger? = nil,
    isCancelled: () -> Bool = { false },
    forcedBackend: ShellSearchBackend = .auto
  ) throws -> [String: Any] {
    let startNanos = DispatchTime.now().uptimeNanoseconds
    func failAudit(_ reason: String) {
      let ms = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
      auditLogger?.record(tool: "rg_search", ok: false, elapsedMs: ms, blockedReason: reason)
    }

    do {
      try ShellMCPPolicy.requireEnabled(config)
      guard !pattern.isEmpty, !pattern.contains("\0") else {
        throw Problem("[INVALID_PARAM] pattern must be a non-empty regex string.")
      }
      if let glob, glob.contains("\0") {
        throw Problem("[INVALID_PARAM] glob contains invalid characters.")
      }
      let effectiveMaxMatches = maxMatches ?? defaultSearchMatches
      guard maxSearchMatchesRange.contains(effectiveMaxMatches) else {
        throw Problem(
          "[INVALID_PARAM] max_matches must be between \(maxSearchMatchesRange.lowerBound) and \(maxSearchMatchesRange.upperBound)."
        )
      }
      let resolvedCwd = try ShellMCPPolicy.canonicalizeAndAuthorizePath(
        cwd, allowedRoots: config.allowedRoots, allowCreate: false)
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: resolvedCwd, isDirectory: &isDir), isDir.boolValue
      else {
        throw Problem("[INVALID_CWD] Search directory does not exist or is not a directory.")
      }
      let env = try ShellMCPPolicy.sanitizeEnvironment(defaults: config.envDefaults)

      var lines: [String] = []
      var truncated = false
      var backendUsed = "swift_fallback"
      var timedOut = false
      var cancelled = false

      func collectFromLines(_ rawLines: [String]) {
        var totalBytes = 0
        for raw in rawLines {
          if raw.isEmpty { continue }
          if let pathPart = extractMatchFilePath(fromLine: raw),
            ShellMCPPolicy.isProtectedSecretPath(pathPart)
          {
            continue
          }
          if lines.count >= effectiveMaxMatches {
            truncated = true
            break
          }
          let formatted = formatMatchLine(raw)
          let addBytes = formatted.utf8.count + (lines.isEmpty ? 0 : 1)
          if totalBytes + addBytes > maxSearchTotalBytes {
            truncated = true
            break
          }
          lines.append(formatted)
          totalBytes += addBytes
        }
      }

      var handled = false
      if forcedBackend == .auto || forcedBackend == .rg {
        if let rgPath = locateExecutable([
          "/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg",
        ]) {
          var args = [
            "--no-config",
            "--line-number",
            "--no-heading",
            "--color", "never",
            "--max-columns", String(maxSearchLineBytes),
            "--max-columns-preview",
            "--glob", "!.git",
          ]
          if let glob, !glob.isEmpty {
            args.append(contentsOf: ["--glob", glob])
          }
          args.append(contentsOf: ["--max-count", String(effectiveMaxMatches), "--", pattern, "."])

          let res = ProcessGroupLauncher.runSync(
            executable: rgPath,
            arguments: args,
            cwd: resolvedCwd,
            environment: env,
            timeout: searchTimeoutSeconds,
            maxCaptureBytes: 2 * 1024 * 1024,
            killGraceSeconds: 1.5,
            pollForCancel: true,
            isCancelled: isCancelled
          )
          timedOut = res.timedOut
          cancelled = res.cancelled
          backendUsed = "rg"
          handled = true
          if res.launchError != nil {
            handled = false
          } else if !timedOut && !cancelled && res.exitCode == 2 {
            let errText = String(decoding: res.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem("[SEARCH_FAILED] rg error: \(errText.prefix(200))")
          } else {
            let decoded = String(decoding: res.data, as: UTF8.self)
            collectFromLines(decoded.split(separator: "\n").map(String.init))
            if res.captureCapped { truncated = true }
          }
        }
      }

      if !handled && (forcedBackend == .auto || forcedBackend == .gitGrep) {
        if let gitPath = locateExecutable([
          "/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git",
        ]) {
          var args = ["-C", resolvedCwd, "grep", "-n", "-E", "--no-color", "--", pattern]
          if let glob, !glob.isEmpty {
            args.append(contentsOf: ["--", glob])
          }
          let res = ProcessGroupLauncher.runSync(
            executable: gitPath,
            arguments: args,
            cwd: resolvedCwd,
            environment: env,
            timeout: searchTimeoutSeconds,
            maxCaptureBytes: 2 * 1024 * 1024,
            killGraceSeconds: 1.5,
            pollForCancel: true,
            isCancelled: isCancelled
          )
          // Exit code 128 indicates "not a git repository" — fall through to pure Swift fallback.
          if res.launchError == nil && res.exitCode != 128 {
            timedOut = res.timedOut
            cancelled = res.cancelled
            backendUsed = "git_grep"
            handled = true
            let decoded = String(decoding: res.data, as: UTF8.self)
            collectFromLines(decoded.split(separator: "\n").map(String.init))
            if res.captureCapped { truncated = true }
          }
        }
      }

      if !handled {
        backendUsed = "swift_fallback"
        let rx: NSRegularExpression
        do {
          rx = try NSRegularExpression(pattern: pattern, options: [])
        } catch {
          throw Problem("[INVALID_PARAM] Invalid regular expression pattern: \(error.localizedDescription)")
        }

        let deadline = DispatchTime.now() + searchTimeoutSeconds
        let rootURL = URL(fileURLWithPath: resolvedCwd, isDirectory: true)
        let rootPrefix = resolvedCwd.hasSuffix("/") ? resolvedCwd : resolvedCwd + "/"
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]
        let enumerator = fm.enumerator(
          at: rootURL,
          includingPropertiesForKeys: keys,
          options: [.skipsPackageDescendants]
        )

        var totalBytes = 0
        while let fileURL = enumerator?.nextObject() as? URL {
          if isCancelled() {
            cancelled = true
            break
          }
          if DispatchTime.now() >= deadline {
            timedOut = true
            break
          }
          let vals = try? fileURL.resourceValues(forKeys: Set(keys))
          if vals?.isSymbolicLink == true { continue }
          if vals?.isDirectory == true {
            if fileURL.lastPathComponent == ".git" {
              enumerator?.skipDescendants()
            }
            continue
          }
          guard vals?.isRegularFile == true else { continue }
          let fullPath = fileURL.path
          let relPath = fullPath.hasPrefix(rootPrefix)
            ? String(fullPath.dropFirst(rootPrefix.count))
            : fileURL.lastPathComponent
          if ShellMCPPolicy.isProtectedSecretPath(relPath)
            || ShellMCPPolicy.isProtectedSecretPath(fullPath)
          {
            continue
          }
          if let glob, !glob.isEmpty {
            let matchRel = Darwin.fnmatch(glob, relPath, 0) == 0
            let matchBase = Darwin.fnmatch(glob, fileURL.lastPathComponent, 0) == 0
            if !matchRel && !matchBase { continue }
          }
          if let fileSize = vals?.fileSize, fileSize > maxFallbackFileBytes { continue }
          guard let (fileData, _) = try? openAndReadRegularFile(
            authorizedPath: fullPath, maxBytes: maxFallbackFileBytes)
          else { continue }
          if fileData.prefix(8192).contains(0) { continue }
          let text = String(decoding: fileData, as: UTF8.self)
          let fileLines = text.split(separator: "\n", omittingEmptySubsequences: false)
          for (idx, lineSub) in fileLines.enumerated() {
            let lineStr = String(lineSub)
            let range = NSRange(lineStr.startIndex..<lineStr.endIndex, in: lineStr)
            if rx.firstMatch(in: lineStr, options: [], range: range) != nil {
              if lines.count >= effectiveMaxMatches {
                truncated = true
                break
              }
              let formatted = formatMatchLine("\(relPath):\(idx + 1):\(lineStr)")
              let addBytes = formatted.utf8.count + (lines.isEmpty ? 0 : 1)
              if totalBytes + addBytes > maxSearchTotalBytes {
                truncated = true
                break
              }
              lines.append(formatted)
              totalBytes += addBytes
            }
          }
          if truncated { break }
        }
      }

      let output = lines.joined(separator: "\n")
      let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)
      auditLogger?.record(
        tool: "rg_search",
        ok: !timedOut && !cancelled,
        timedOut: timedOut,
        cancelled: cancelled,
        elapsedMs: elapsedMs,
        totalChars: output.unicodeScalars.count,
        truncated: truncated
      )
      return [
        "backend": backendUsed,
        "matches": lines.count,
        "truncated": truncated,
        "timed_out": timedOut,
        "cancelled": cancelled,
        "output": output,
      ]
    } catch let e as Problem {
      failAudit(e.message)
      throw e
    }
  }
}
