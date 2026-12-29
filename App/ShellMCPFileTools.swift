import Darwin
import Foundation

enum ShellSearchBackend: String {
  case auto
  case rg
  case gitGrep = "git_grep"
  case swiftFallback = "swift_fallback"
}

private final class EditFileLockTable {
  static let shared = EditFileLockTable()
  private let tableLock = NSLock()
  private var locks: [String: NSLock] = [:]

  func withLock<T>(for canonicalPath: String, _ body: () throws -> T) rethrows -> T {
    tableLock.lock()
    let fileLock: NSLock
    if let existing = locks[canonicalPath] {
      fileLock = existing
    } else {
      fileLock = NSLock()
      locks[canonicalPath] = fileLock
    }
    tableLock.unlock()

    fileLock.lock()
    defer { fileLock.unlock() }
    return try body()
  }
}

enum ShellMCPFileTools {
  static let maxBatchFiles = 20
  static let maxBytesPerFile = 40 * 1024
  static let maxBytesPerCall = 120 * 1024
  static let maxReadableFileBytes = 20 * 1024 * 1024
  static let maxEditableFileBytes = 20 * 1024 * 1024
  static let maxEditHunks = 64
  static let maxSingleReplacementBytes = 4 * 1024 * 1024
  static let maxSearchPatternBytes = 1024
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

  private struct FileSnapshotMeta: Equatable {
    let dev: dev_t
    let ino: ino_t
    let size: off_t
    let mtimeSec: Int
    let mtimeNsec: Int

    init(_ st: stat) {
      self.dev = st.st_dev
      self.ino = st.st_ino
      self.size = st.st_size
      self.mtimeSec = st.st_mtimespec.tv_sec
      self.mtimeNsec = st.st_mtimespec.tv_nsec
    }
  }

  /// Opens a regular file relative to a pinned parent directory descriptor using
  /// `openat(parentFD, leafName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)`.
  private static func openAndReadRegularFile(
    parentFD: Int32,
    leafName: String,
    maxBytes: Int = maxReadableFileBytes,
    captureACL: Bool = false
  ) throws -> (data: Data, meta: FileSnapshotMeta, mode: mode_t, acl: acl_t?) {
    let fd = Darwin.openat(parentFD, leafName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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

    var acl: acl_t? = nil
    if captureACL {
      errno = 0
      if let fetched = Darwin.acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
        acl = fetched
      } else {
        let err = errno
        // ENOENT means no extended ACL is attached on macOS; any other error fails closed.
        if err != 0 && err != ENOENT {
          throw Problem("[ACL_READ_FAILED] Unable to inspect existing file ACL metadata (errno \(err)).")
        }
      }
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
          if let acl { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
          throw Problem("[FILE_TOO_LARGE] File exceeds maximum readable size of \(maxBytes) bytes.")
        }
        out.append(contentsOf: buffer.prefix(n))
      } else if n == 0 {
        break
      } else {
        let err = errno
        if err == EINTR { continue }
        if let acl { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
        if err == EAGAIN || err == EWOULDBLOCK {
          throw Problem("[NOT_REGULAR_FILE] Non-blocking read aborted on special file.")
        }
        throw Problem("[FILE_READ_FAILED] Failed reading file.")
      }
    }
    return (out, FileSnapshotMeta(st), st.st_mode & 0o7777, acl)
  }

  static func readFiles(
    paths: [String],
    startLine: Int?,
    endLine: Int?,
    lineCharOffset: Int? = nil,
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
      let initialCharOffset = lineCharOffset ?? 0
      if initialCharOffset < 0 {
        throw Problem("[INVALID_PARAM] line_char_offset must be >= 0.")
      }

      // Pin all parent directory descriptors upfront so any security violation fails closed atomically.
      var pinned: [(raw: String, parentFD: Int32, leafName: String)] = []
      defer {
        for item in pinned { Darwin.close(item.parentFD) }
      }
      for raw in paths {
        let auth = try ShellMCPPolicy.openVerifiedParentFDForFile(
          raw, allowedRoots: config.allowedRoots)
        pinned.append((raw: raw, parentFD: auth.parentFD, leafName: auth.leafName))
      }

      var remainingCallBytes = maxBytesPerCall
      var sections: [String] = []
      var fileSummaries: [[String: Any]] = []
      var anyTruncated = false

      for item in pinned {
        if remainingCallBytes <= 0 {
          anyTruncated = true
          sections.append(
            "=== \(item.raw) ===\n... [call budget of \(maxBytesPerCall) bytes reached; read remaining files in another call]"
          )
          fileSummaries.append(["path": item.raw, "truncated": true, "bytes_returned": 0])
          continue
        }

        let (data, _, _, _) = try openAndReadRegularFile(
          parentFD: item.parentFD, leafName: item.leafName)
        if data.prefix(8192).contains(0) {
          sections.append("=== \(item.raw) ===\n[binary file omitted (\(data.count) bytes)]")
          fileSummaries.append([
            "path": item.raw, "binary": true, "bytes_total": data.count, "bytes_returned": 0,
          ])
          continue
        }

        // Apply high-confidence deterministic redaction BEFORE line slicing/rendering.
        // Preserves ordinary code identifiers such as `let token = CancelToken()`.
        let rawText = SecretRedactor.redactForLogs(String(decoding: data, as: UTF8.self))
        let lines =
          rawText.isEmpty
          ? []
          : rawText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let totalLines = lines.count

        let firstLine = startLine ?? 1
        let lastRequested = min(endLine ?? totalLines, totalLines)

        let fileBudget = min(maxBytesPerFile, remainingCallBytes)
        var outLines: [String] = []
        var usedBytes = 0
        var lastEmittedLine = firstLine - 1
        var truncatedFile = false
        var midLineTruncated = false
        var nextLineCharOffset: Int? = nil

        if totalLines == 0 {
          outLines.append("(empty file)")
        } else if firstLine <= totalLines {
          for lineNum in firstLine...lastRequested {
            let lineRaw = lines[lineNum - 1]
            let lineOffset = (lineNum == firstLine) ? initialCharOffset : 0
            let lineScalars = lineRaw.unicodeScalars
            let effectiveContent: String
            if lineOffset > 0 {
              if lineOffset >= lineScalars.count {
                effectiveContent = ""
              } else {
                let startIdx = lineScalars.index(lineScalars.startIndex, offsetBy: lineOffset)
                effectiveContent = String(lineScalars[startIdx...])
              }
            } else {
              effectiveContent = lineRaw
            }
            let prefixLabel =
              lineOffset > 0 ? "\(lineNum) (offset \(lineOffset)): " : "\(lineNum): "
            let formatted = prefixLabel + effectiveContent
            let lineBytes = formatted.utf8.count + (outLines.isEmpty ? 0 : 1)
            if usedBytes + lineBytes > fileBudget {
              if outLines.isEmpty {
                let contentBudget = max(1, fileBudget - prefixLabel.utf8.count - 3)
                let slice = truncateUTF8Bytes(effectiveContent, maxBytes: contentBudget)
                let emittedScalars = slice.unicodeScalars.count
                outLines.append(prefixLabel + slice + "...")
                usedBytes += outLines[0].utf8.count
                lastEmittedLine = lineNum
                midLineTruncated = true
                nextLineCharOffset = lineOffset + emittedScalars
              }
              truncatedFile = true
              break
            }
            outLines.append(formatted)
            usedBytes += lineBytes
            lastEmittedLine = lineNum
          }
          if truncatedFile {
            anyTruncated = true
          }
        }

        var body = outLines.joined(separator: "\n")
        if truncatedFile {
          if midLineTruncated, let nextOffset = nextLineCharOffset {
            body +=
              "\n... [truncated mid-line at \(usedBytes) bytes; call read_files with start_line=\(lastEmittedLine) and line_char_offset=\(nextOffset) to continue this line]"
          } else {
            let nextLine = min(totalLines, max(firstLine, lastEmittedLine) + 1)
            body +=
              "\n... [truncated at line \(lastEmittedLine); call read_files with start_line=\(nextLine)]"
          }
        }
        remainingCallBytes -= min(remainingCallBytes, body.utf8.count)
        sections.append(
          "=== \(item.raw) (lines \(totalLines == 0 ? 0 : firstLine)-\(lastEmittedLine) of \(totalLines)) ===\n\(body)"
        )
        var summary: [String: Any] = [
          "path": item.raw,
          "total_lines": totalLines,
          "start_line": totalLines == 0 ? 0 : firstLine,
          "end_line": lastEmittedLine,
          "truncated": truncatedFile,
          "mid_line_truncated": midLineTruncated,
          "bytes_returned": body.utf8.count,
        ]
        if let nextLineCharOffset {
          summary["next_line_char_offset"] = nextLineCharOffset
        }
        fileSummaries.append(summary)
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
      guard arr.count <= maxEditHunks else {
        throw Problem("[EDIT_LIMIT_EXCEEDED] At most \(maxEditHunks) edits are allowed per call.")
      }
      var hunks: [EditHunk] = []
      for (idx, item) in arr.enumerated() {
        guard let tgt = item["target"] as? String, !tgt.isEmpty else {
          throw Problem("[INVALID_PARAM] edits_json[\(idx)].target must be a non-empty string.")
        }
        guard let repl = item["replacement"] as? String else {
          throw Problem("[INVALID_PARAM] edits_json[\(idx)].replacement must be a string.")
        }
        guard repl.utf8.count <= maxSingleReplacementBytes else {
          throw Problem(
            "[EDIT_SIZE_LIMIT_EXCEEDED] edits_json[\(idx)].replacement exceeds \(maxSingleReplacementBytes) bytes."
          )
        }
        var expected = 1
        if let rawExp = item["expected_occurrences"], !(rawExp is NSNull) {
          guard let parsed = ShellMCPPolicy.exactInt(rawExp) else {
            throw Problem(
              "[INVALID_PARAM] edits_json[\(idx)].expected_occurrences must be an exact integer."
            )
          }
          expected = parsed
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
    guard repl.utf8.count <= maxSingleReplacementBytes else {
      throw Problem(
        "[EDIT_SIZE_LIMIT_EXCEEDED] replacement exceeds \(maxSingleReplacementBytes) bytes."
      )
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
      let (parentFD, leafName, authorizedPath) = try ShellMCPPolicy.openVerifiedParentFDForFile(
        path, allowedRoots: config.allowedRoots)
      defer { Darwin.close(parentFD) }

      let hunks = try parseEditHunks(
        target: target,
        replacement: replacement,
        expectedOccurrences: expectedOccurrences,
        editsJSON: editsJSON
      )

      return try EditFileLockTable.shared.withLock(for: authorizedPath) {
        let (origData, origMeta, origMode, origACL) = try openAndReadRegularFile(
          parentFD: parentFD,
          leafName: leafName,
          maxBytes: maxEditableFileBytes,
          captureACL: true
        )
        defer {
          if let origACL { Darwin.acl_free(UnsafeMutableRawPointer(origACL)) }
        }

        guard let origText = String(data: origData, encoding: .utf8) else {
          throw Problem("[INVALID_ENCODING] Target file is not valid UTF-8 text.")
        }

        // Apply all hunks in memory with checked byte-size caps before allocating replacements.
        var updatedText = origText
        var currentBytes = origData.count
        var totalReplacements = 0
        for (idx, hunk) in hunks.enumerated() {
          let count = countNonOverlappingOccurrences(of: hunk.target, in: updatedText)
          guard count == hunk.expectedOccurrences else {
            throw Problem(
              "[EDIT_MATCH_MISMATCH] Edit #\(idx + 1) expected \(hunk.expectedOccurrences) occurrence(s), found \(count). File unchanged."
            )
          }
          let deltaPerMatch = hunk.replacement.utf8.count - hunk.target.utf8.count
          let (totalDelta, mulOverflow) = deltaPerMatch.multipliedReportingOverflow(by: count)
          let (nextBytes, addOverflow) = currentBytes.addingReportingOverflow(totalDelta)
          guard !mulOverflow, !addOverflow, nextBytes >= 0, nextBytes <= maxEditableFileBytes else {
            throw Problem(
              "[EDIT_SIZE_LIMIT_EXCEEDED] Edit #\(idx + 1) would exceed maximum file size of \(maxEditableFileBytes) bytes. File unchanged."
            )
          }
          updatedText = updatedText.replacingOccurrences(of: hunk.target, with: hunk.replacement)
          currentBytes = nextBytes
          totalReplacements += count
        }

        let outData = Data(updatedText.utf8)
        guard outData.count <= maxEditableFileBytes else {
          throw Problem(
            "[EDIT_SIZE_LIMIT_EXCEEDED] Resulting file exceeds maximum size of \(maxEditableFileBytes) bytes. File unchanged."
          )
        }

        let tmpName = ".gemini-shell-tmp-\(UUID().uuidString)"
        let tmpFD = Darwin.openat(
          parentFD,
          tmpName,
          O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
          origMode
        )
        guard tmpFD >= 0 else {
          throw Problem("[FILE_WRITE_FAILED] Unable to create temporary file for atomic write.")
        }
        var tempUnlinked = false
        defer {
          if !tempUnlinked {
            _ = Darwin.unlinkat(parentFD, tmpName, 0)
          }
        }

        guard Darwin.fchmod(tmpFD, origMode) == 0 else {
          _ = Darwin.close(tmpFD)
          throw Problem("[FILE_WRITE_FAILED] Unable to preserve file POSIX permissions (errno \(errno)).")
        }
        if let origACL {
          guard Darwin.acl_set_fd_np(tmpFD, origACL, ACL_TYPE_EXTENDED) == 0 else {
            let err = errno
            _ = Darwin.close(tmpFD)
            throw Problem("[ACL_PRESERVE_FAILED] Unable to preserve file ACL metadata (errno \(err)).")
          }
        }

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

        // Re-verify target file metadata before atomic rename to catch concurrent external modifications.
        var checkStat = stat()
        guard Darwin.fstatat(parentFD, leafName, &checkStat, AT_SYMLINK_NOFOLLOW) == 0,
          (checkStat.st_mode & S_IFMT) == S_IFREG,
          FileSnapshotMeta(checkStat) == origMeta
        else {
          throw Problem("[EDIT_CONFLICT] File was modified externally during edit. Retry edit.")
        }

        guard Darwin.renameat(parentFD, tmpName, parentFD, leafName) == 0 else {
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
      }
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

  private static func validateSearchGlob(_ glob: String?) throws -> String? {
    guard let glob, !glob.isEmpty else { return nil }
    guard !glob.contains("\0") else {
      throw Problem("[INVALID_PARAM] glob contains invalid characters.")
    }
    guard !glob.hasPrefix("/") else {
      throw Problem("[INVALID_PARAM] glob must be relative to cwd.")
    }
    guard !glob.contains(":(") else {
      throw Problem("[INVALID_PARAM] git magic pathspecs are not allowed in glob.")
    }
    let normalized = glob.replacingOccurrences(of: "\\", with: "/")
    let parts = normalized.split(separator: "/")
    if parts.contains("..") {
      throw Problem("[INVALID_PARAM] glob must not contain '..' traversal segments.")
    }
    return glob
  }

  private struct ParsedSearchRecord {
    let rawFilename: String
    let lineNumber: Int
    let content: String
  }

  /// Parses raw byte output NUL-first so forged newlines inside filenames (e.g. `.aws/prefix\nApp/a.swift`)
  /// can NEVER discard the protected prefix and spoof authorization.
  /// - `gitDualNul == true`: `filename \0 lineNumber \0 content \n` (`git grep -n -E -z`)
  /// - `gitDualNul == false`: `filename \0 lineNumber : content \n` (`rg --null -n`)
  private static func parseSearchRecords(
    data: Data,
    gitDualNul: Bool
  ) -> [ParsedSearchRecord] {
    guard !data.isEmpty else { return [] }
    let bytes = Array(data)
    let total = bytes.count
    var pos = 0
    var records: [ParsedSearchRecord] = []

    while pos < total {
      // Find first NUL separating filename.
      guard let firstNul = bytes[pos..<total].firstIndex(of: 0) else { break }
      let nameSlice = bytes[pos..<firstNul]
      // Find line-number terminator (`\0` for git grep -z, `:` for rg --null -n).
      let lineNumStart = firstNul + 1
      guard lineNumStart < total else { break }
      let sepByte: UInt8 = gitDualNul ? 0 : 0x3A  // ':'
      guard let lineNumEnd = bytes[lineNumStart..<total].firstIndex(of: sepByte) else { break }
      let lineNumSlice = bytes[lineNumStart..<lineNumEnd]
      let contentStart = lineNumEnd + 1
      let lineEnd = bytes[contentStart..<total].firstIndex(of: 0x0A) ?? total
      let contentSlice = bytes[contentStart..<lineEnd]
      pos = lineEnd < total ? lineEnd + 1 : total

      // Reject filenames containing CR/LF so line-oriented output cannot be forged.
      if nameSlice.contains(0x0A) || nameSlice.contains(0x0D) {
        continue
      }
      // Verify line number is strictly ASCII digits.
      guard !lineNumSlice.isEmpty, lineNumSlice.allSatisfy({ (48...57).contains($0) }),
        let lineNum = Int(String(decoding: lineNumSlice, as: UTF8.self)),
        lineNum >= 1
      else {
        continue
      }
      let rawFilename = String(decoding: nameSlice, as: UTF8.self)
      let content = String(decoding: contentSlice, as: UTF8.self)
      records.append(ParsedSearchRecord(rawFilename: rawFilename, lineNumber: lineNum, content: content))
    }
    return records
  }

  private static let pemBeginRegex = try! NSRegularExpression(
    pattern: #"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----"#
  )
  private static let pemEndRegex = try! NSRegularExpression(
    pattern: #"-----END (?:[A-Z0-9 ]+ )?PRIVATE KEY-----"#
  )

  enum PEMCacheEntry {
    case ranges([ClosedRange<Int>])
    case unreadable
  }

  /// Stream-scans `resolvedFull` in 64 KiB chunks (O(1) memory, up to `maxReadableFileBytes` = 20 MiB)
  /// to compute 1-based line ranges covered by multiline PEM private key blocks.
  /// Returns `nil` and caches `.unreadable` on any open/type/size/read error so callers fail closed.
  static func pemLineRanges(
    for resolvedFull: String,
    allowedRoots: [String],
    cache: inout [String: PEMCacheEntry]
  ) -> [ClosedRange<Int>]? {
    if let cached = cache[resolvedFull] {
      switch cached {
      case .ranges(let r): return r
      case .unreadable: return nil
      }
    }

    guard
      let (parentFD, leafName, _) = try? ShellMCPPolicy.openVerifiedParentFDForFile(
        resolvedFull, allowedRoots: allowedRoots)
    else {
      cache[resolvedFull] = .unreadable
      return nil
    }
    defer { Darwin.close(parentFD) }

    let fd = Darwin.openat(parentFD, leafName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else {
      cache[resolvedFull] = .unreadable
      return nil
    }
    defer { Darwin.close(fd) }

    var st = stat()
    guard Darwin.fstat(fd, &st) == 0,
      (st.st_mode & S_IFMT) == S_IFREG,
      st.st_size >= 0,
      Int64(st.st_size) <= Int64(maxReadableFileBytes)
    else {
      cache[resolvedFull] = .unreadable
      return nil
    }

    var ranges: [ClosedRange<Int>] = []
    var blockStart: Int? = nil
    var lineNum = 1
    var totalRead = 0
    var lineHasBegin = false
    var lineHasEnd = false
    var carry = [UInt8]()
    carry.reserveCapacity(256)
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    let markerCap = 128

    func inspectChunkForPEMMarker(_ bytes: ArraySlice<UInt8>) {
      if bytes.isEmpty { return }
      let s = String(decoding: bytes, as: UTF8.self)
      guard s.contains("PRIVATE KEY-----") else { return }
      let range = NSRange(s.startIndex..<s.endIndex, in: s)
      if pemBeginRegex.firstMatch(in: s, options: [], range: range) != nil {
        lineHasBegin = true
      }
      if pemEndRegex.firstMatch(in: s, options: [], range: range) != nil {
        lineHasEnd = true
      }
    }

    func finishLine() {
      if !carry.isEmpty {
        inspectChunkForPEMMarker(carry[...])
        carry.removeAll(keepingCapacity: true)
      }
      if blockStart == nil {
        if lineHasBegin {
          if lineHasEnd {
            ranges.append(lineNum...lineNum)
          } else {
            blockStart = lineNum
          }
        }
      } else if lineHasEnd {
        ranges.append(blockStart!...lineNum)
        blockStart = nil
      }
      lineHasBegin = false
      lineHasEnd = false
    }

    while true {
      let n = buffer.withUnsafeMutableBytes { ptr -> Int in
        guard let base = ptr.baseAddress else { return -1 }
        return Darwin.read(fd, base, ptr.count)
      }
      if n > 0 {
        totalRead += n
        if totalRead > maxReadableFileBytes {
          cache[resolvedFull] = .unreadable
          return nil
        }
        var sliceStart = 0
        while sliceStart < n {
          if let nlIdx = buffer[sliceStart..<n].firstIndex(of: 0x0A) {
            let segment = buffer[sliceStart..<nlIdx]
            if carry.count + segment.count <= 4096 {
              carry.append(contentsOf: segment)
            } else {
              // Keep bounded rolling overlap so markers spanning arbitrary offsets are never missed.
              let combined = carry + segment
              inspectChunkForPEMMarker(combined[...])
              carry = Array(combined.suffix(markerCap))
            }
            finishLine()
            lineNum += 1
            sliceStart = nlIdx + 1
          } else {
            let segment = buffer[sliceStart..<n]
            if carry.count + segment.count <= 4096 {
              carry.append(contentsOf: segment)
            } else {
              let combined = carry + segment
              inspectChunkForPEMMarker(combined[...])
              carry = Array(combined.suffix(markerCap))
            }
            break
          }
        }
      } else if n == 0 {
        break
      } else {
        let err = errno
        if err == EINTR { continue }
        cache[resolvedFull] = .unreadable
        return nil
      }
    }

    if !carry.isEmpty || lineHasBegin || lineHasEnd {
      finishLine()
    }
    if let openStart = blockStart {
      ranges.append(openStart...max(openStart, lineNum))
    }

    cache[resolvedFull] = .ranges(ranges)
    return ranges
  }

  /// Verifies matched path against `allowed_roots`, `lstat` non-symlink, and secret policy,
  /// then redacts both single-line secrets and multiline PEM private-key bodies before truncation.
  /// Fails closed (suppresses the match) if PEM context cannot be verified safely.
  private static func authorizeAndFormatMatch(
    record: ParsedSearchRecord,
    searchRoot: String,
    canonicalRoots: [String],
    allowedRoots: [String],
    pemCache: inout [String: PEMCacheEntry]
  ) -> String? {
    let cleanedRel =
      record.rawFilename.hasPrefix("./")
      ? String(record.rawFilename.dropFirst(2))
      : record.rawFilename
    guard !cleanedRel.isEmpty,
      !cleanedRel.hasPrefix("/"),
      !cleanedRel.split(separator: "/").contains("..")
    else { return nil }

    let fullPath = URL(fileURLWithPath: searchRoot)
      .appendingPathComponent(cleanedRel).standardizedFileURL.path
    if ShellMCPPolicy.isProtectedSecretPath(cleanedRel)
      || ShellMCPPolicy.isProtectedSecretPath(fullPath)
    {
      return nil
    }

    var lst = stat()
    guard Darwin.lstat(fullPath, &lst) == 0,
      (lst.st_mode & S_IFMT) == S_IFREG
    else {
      return nil
    }

    guard let resolvedFull = ShellMCPPolicy.posixRealpath(fullPath),
      canonicalRoots.contains(where: { ShellMCPPolicy.isStrictSubpath(resolvedFull, of: $0) }),
      !ShellMCPPolicy.isProtectedSecretPath(resolvedFull)
    else {
      return nil
    }

    // Fail closed if PEM line ranges cannot be inspected safely (e.g. >20 MiB or unreadable).
    guard let pemRanges = pemLineRanges(for: resolvedFull, allowedRoots: allowedRoots, cache: &pemCache)
    else {
      return nil
    }
    let redactedContent: String
    if pemRanges.contains(where: { $0.contains(record.lineNumber) }) {
      redactedContent = "[REDACTED:private_key]"
    } else {
      redactedContent = SecretRedactor.redactForLogs(record.content)
    }
    return formatMatchLine("\(cleanedRel):\(record.lineNumber):\(redactedContent)")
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
      guard pattern.utf8.count <= maxSearchPatternBytes else {
        throw Problem("[INVALID_PARAM] pattern exceeds maximum length of \(maxSearchPatternBytes) bytes.")
      }
      let safeGlob = try validateSearchGlob(glob)
      let effectiveMaxMatches = maxMatches ?? defaultSearchMatches
      guard maxSearchMatchesRange.contains(effectiveMaxMatches) else {
        throw Problem(
          "[INVALID_PARAM] max_matches must be between \(maxSearchMatchesRange.lowerBound) and \(maxSearchMatchesRange.upperBound)."
        )
      }
      // Pin search cwd and reject protected secret directories before launching any backend.
      let (cwdFD, resolvedCwd, _) = try ShellMCPPolicy.openVerifiedDirectoryFD(
        for: cwd, allowedRoots: config.allowedRoots, rejectSecretPaths: true)
      defer { Darwin.close(cwdFD) }

      let canonicalRoots = config.allowedRoots.compactMap(ShellMCPPolicy.canonicalizeRoot)
      let baseEnv = try ShellMCPPolicy.sanitizeEnvironment(defaults: config.envDefaults)

      var lines: [String] = []
      var totalBytes = 0
      var truncated = false
      var backendUsed = "swift_fallback"
      var timedOut = false
      var cancelled = false

      var pemCache: [String: PEMCacheEntry] = [:]

      func collectFromData(_ rawData: Data, gitDualNul: Bool) {
        let records = parseSearchRecords(data: rawData, gitDualNul: gitDualNul)
        for record in records {
          guard
            let formatted = authorizeAndFormatMatch(
              record: record,
              searchRoot: resolvedCwd,
              canonicalRoots: canonicalRoots,
              allowedRoots: config.allowedRoots,
              pemCache: &pemCache
            )
          else {
            continue
          }
          if lines.count >= effectiveMaxMatches {
            truncated = true
            break
          }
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
            "--null",
            "--color", "never",
            "--max-columns", String(maxSearchLineBytes),
            "--max-columns-preview",
            "--glob", "!.git",
          ]
          if let safeGlob {
            args.append(contentsOf: ["--glob", safeGlob])
          }
          args.append(contentsOf: ["--max-count", String(effectiveMaxMatches), "--", pattern, "."])

          let res = ProcessGroupLauncher.runSync(
            executable: rgPath,
            arguments: args,
            cwd: resolvedCwd,
            cwdFD: cwdFD,
            environment: baseEnv,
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
            // Never echo raw merged stdout/stderr lines on exit code 2 (may contain secret matches).
            throw Problem("[SEARCH_FAILED] rg reported a search or pattern error (exit 2).")
          } else {
            collectFromData(res.data, gitDualNul: false)
            if res.captureCapped { truncated = true }
          }
        }
      }

      if !handled && (forcedBackend == .auto || forcedBackend == .gitGrep) {
        if let gitPath = locateExecutable([
          "/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git",
        ]) {
          let gitEnv = ShellMCPPolicy.stripGitEnvOverrides(from: baseEnv)
          // Omit `-C` so Git relies strictly on the pinned cwdFD passed via fchdir.
          var args = [
            "-c", "core.fsmonitor=false",
            "grep", "-n", "-E", "-z", "--no-color", "--", pattern,
          ]
          if let safeGlob {
            args.append(contentsOf: ["--", safeGlob])
          }
          let res = ProcessGroupLauncher.runSync(
            executable: gitPath,
            arguments: args,
            cwd: nil,
            cwdFD: cwdFD,
            environment: gitEnv,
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
            collectFromData(res.data, gitDualNul: true)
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
          throw Problem(
            "[INVALID_PARAM] Invalid regular expression pattern: \(error.localizedDescription)"
          )
        }

        let deadline = DispatchTime.now() + searchTimeoutSeconds
        let rootURL = URL(fileURLWithPath: resolvedCwd, isDirectory: true)
        let rootPrefix = resolvedCwd.hasSuffix("/") ? resolvedCwd : resolvedCwd + "/"
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
          .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey,
        ]
        let enumerator = fm.enumerator(
          at: rootURL,
          includingPropertiesForKeys: keys,
          options: [.skipsPackageDescendants]
        )

        var lineCounter = 0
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
          let relPath =
            fullPath.hasPrefix(rootPrefix)
            ? String(fullPath.dropFirst(rootPrefix.count))
            : fileURL.lastPathComponent
          if ShellMCPPolicy.isProtectedSecretPath(relPath)
            || ShellMCPPolicy.isProtectedSecretPath(fullPath)
          {
            continue
          }
          if let safeGlob {
            let matchRel = Darwin.fnmatch(safeGlob, relPath, 0) == 0
            let matchBase = Darwin.fnmatch(safeGlob, fileURL.lastPathComponent, 0) == 0
            if !matchRel && !matchBase { continue }
          }
          if let fileSize = vals?.fileSize, fileSize > maxFallbackFileBytes { continue }

          guard
            let (parentFD, leafName, _) = try? ShellMCPPolicy.openVerifiedParentFDForFile(
              fullPath, allowedRoots: config.allowedRoots)
          else { continue }
          let readTuple = try? openAndReadRegularFile(
            parentFD: parentFD, leafName: leafName, maxBytes: maxFallbackFileBytes)
          Darwin.close(parentFD)
          guard let (fileData, _, _, _) = readTuple else { continue }
          if fileData.prefix(8192).contains(0) { continue }

          let text = SecretRedactor.redactForLogs(String(decoding: fileData, as: UTF8.self))
          let fileLines = text.split(separator: "\n", omittingEmptySubsequences: false)
          for (idx, lineSub) in fileLines.enumerated() {
            lineCounter &+= 1
            if (lineCounter & 63) == 0 {
              if isCancelled() {
                cancelled = true
                break
              }
              if DispatchTime.now() >= deadline {
                timedOut = true
                break
              }
            }
            let lineStr = String(lineSub)
            let range = NSRange(lineStr.startIndex..<lineStr.endIndex, in: lineStr)
            var matched = false
            // Use `.reportProgress` so pathological backtracking regexes (e.g. `(A+)+B`)
            // observe cancellation and deadlines immediately instead of hanging forever.
            rx.enumerateMatches(in: lineStr, options: [.reportProgress], range: range) {
              match, flags, stop in
              if isCancelled() {
                cancelled = true
                stop.pointee = true
                return
              }
              if DispatchTime.now() >= deadline {
                timedOut = true
                stop.pointee = true
                return
              }
              if match != nil && !flags.contains(.progress) {
                matched = true
                stop.pointee = true
              }
            }
            if timedOut || cancelled { break }
            if matched {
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
          if truncated || timedOut || cancelled { break }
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
