import CryptoKit
import Darwin
import Foundation

/// Validated local file attachment read safely via O_NOFOLLOW | O_NONBLOCK bounded fd I/O.
struct ValidatedAttachment: Equatable {
  let path: String
  let mimeType: String
  let bytes: Data
  let sha256: String

  var isImage: Bool {
    mimeType.hasPrefix("image/")
  }
}

enum SafeAttachmentReader {
  static let maxAttachments = 4
  static let maxSingleBytes = 20 * 1024 * 1024
  static let maxTotalBytes = 32 * 1024 * 1024

  private static let protectedBasenames: Set<String> = [
    ".npmrc",
    ".netrc",
    ".pypirc",
    "id_rsa",
    "id_dsa",
    "id_ecdsa",
    "id_ed25519",
    "credentials.json",
    "auth.json",
    "settings.json",
    "remote-mcp.json",
    "rules.json",
    "connect-state.json",
    "queue.sqlite",
    "queue.sqlite-wal",
    "queue.sqlite-shm",
  ]

  private static let protectedExtensions: Set<String> = [
    "pem", "key", "p12", "pfx", "p8", "jks", "keystore",
  ]

  /// Returns true if a local path points to common credential, key, or worker secret files.
  static func isProtectedSecretPath(_ rawPath: String) -> Bool {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != "." else { return false }
    let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
    let segments = normalized.split(separator: "/").map(String.init)
    guard !segments.isEmpty else { return false }
    let lowerSegments = segments.map { $0.lowercased() }

    if lowerSegments.contains(".git") || lowerSegments.contains(".ssh") {
      return true
    }
    for i in 0..<(lowerSegments.count - 1) {
      if lowerSegments[i] == "library" && lowerSegments[i + 1] == "keychains" {
        return true
      }
    }

    guard let base = lowerSegments.last else { return false }
    if protectedBasenames.contains(base) {
      return true
    }
    // Block .env and .env.* except explicit templates (.env.example / .env.sample / .env.template).
    if base == ".env" || base.hasPrefix(".env.") {
      if ![".env.example", ".env.sample", ".env.template"].contains(base) {
        return true
      }
    }
    if base.contains(".private.") {
      return true
    }
    let ext = URL(fileURLWithPath: base).pathExtension.lowercased()
    if !ext.isEmpty && protectedExtensions.contains(ext) {
      return true
    }
    return false
  }

  /// Detect supported attachment MIME strictly by magic bytes (never trusting file extensions alone).
  static func detectMIME(bytes: Data) -> String? {
    let n = bytes.count
    if n >= 8 {
      let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
      if Array(bytes.prefix(8)) == pngSig { return "image/png" }
    }
    if n >= 3 {
      let jpgSig: [UInt8] = [0xFF, 0xD8, 0xFF]
      if Array(bytes.prefix(3)) == jpgSig { return "image/jpeg" }
    }
    if n >= 12 {
      let riff = String(decoding: bytes.prefix(4), as: UTF8.self)
      let webp = String(decoding: bytes.subdata(in: 8..<12), as: UTF8.self)
      if riff == "RIFF" && webp == "WEBP" { return "image/webp" }
    }
    if n >= 6 {
      let gif = String(decoding: bytes.prefix(6), as: UTF8.self)
      if gif == "GIF87a" || gif == "GIF89a" { return "image/gif" }
    }
    if n >= 5 {
      let pdf = String(decoding: bytes.prefix(5), as: UTF8.self)
      if pdf == "%PDF-" { return "application/pdf" }
    }
    return nil
  }

  /// Safely open and read a bounded regular file via a single fd (O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC).
  /// Prevents symlink escapes, FIFO event-loop stalls, TOCTOU swaps, and unbounded memory allocation.
  static func readRegularFileBounded(
    path rawPath: String,
    maxBytes: Int,
    allowSecretPaths: Bool = false
  ) throws -> (resolvedPath: String, data: Data) {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("\0") else {
      throw Problem("[INVALID_ATTACHMENT] File path is empty or contains invalid characters.")
    }
    for scalar in trimmed.unicodeScalars where CharacterSet.controlCharacters.contains(scalar) {
      throw Problem("[INVALID_ATTACHMENT] File path contains control characters.")
    }
    let expanded = (trimmed as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else {
      throw Problem("[INVALID_ATTACHMENT] Attachment path must be an absolute path or ~/path: \(rawPath)")
    }
    let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
    if !allowSecretPaths && (isProtectedSecretPath(trimmed) || isProtectedSecretPath(standardized)) {
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to read protected credential or secret path: \(rawPath)")
    }

    let fd = Darwin.open(standardized, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 {
      let err = errno
      if err == ELOOP {
        throw Problem("[INVALID_ATTACHMENT] Symlink refused for safety: \(rawPath)")
      }
      throw Problem("[INVALID_ATTACHMENT] File not found or unreadable: \(rawPath)")
    }
    defer { Darwin.close(fd) }

    var st = stat()
    guard Darwin.fstat(fd, &st) == 0 else {
      throw Problem("[INVALID_ATTACHMENT] Unable to inspect file metadata: \(rawPath)")
    }
    guard (st.st_mode & S_IFMT) == S_IFREG else {
      throw Problem("[INVALID_ATTACHMENT] Path is not a regular file: \(rawPath)")
    }
    if st.st_size <= 0 {
      throw Problem("[INVALID_ATTACHMENT] File is empty: \(rawPath)")
    }
    if Int64(st.st_size) > Int64(maxBytes) {
      throw Problem("[ATTACHMENT_TOO_LARGE] File exceeds maximum size of \(maxBytes) bytes: \(rawPath)")
    }

    var out = Data()
    out.reserveCapacity(Int(st.st_size))
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let n = buffer.withUnsafeMutableBytes { ptr -> Int in
        guard let base = ptr.baseAddress else { return -1 }
        return Darwin.read(fd, base, ptr.count)
      }
      if n > 0 {
        if out.count + n > maxBytes {
          throw Problem("[ATTACHMENT_TOO_LARGE] File exceeds maximum size of \(maxBytes) bytes: \(rawPath)")
        }
        out.append(contentsOf: buffer.prefix(n))
      } else if n == 0 {
        break
      } else {
        let err = errno
        if err == EINTR { continue }
        if err == EAGAIN || err == EWOULDBLOCK {
          throw Problem("[INVALID_ATTACHMENT] Non-blocking read aborted on special file: \(rawPath)")
        }
        throw Problem("[INVALID_ATTACHMENT] Failed reading file: \(rawPath)")
      }
    }
    guard !out.isEmpty else {
      throw Problem("[INVALID_ATTACHMENT] File is empty: \(rawPath)")
    }
    return (standardized, out)
  }

  static func readAttachment(
    path rawPath: String,
    remainingBudget: Int = maxTotalBytes
  ) throws -> ValidatedAttachment {
    let cap = min(maxSingleBytes, max(1, remainingBudget))
    let (resolved, data) = try readRegularFileBounded(
      path: rawPath, maxBytes: cap, allowSecretPaths: false)
    guard let mime = detectMIME(bytes: data) else {
      throw Problem(
        "[INVALID_ATTACHMENT] Unsupported file format for '\(rawPath)'. Only PNG, JPEG, WebP, GIF, and PDF are allowed."
      )
    }
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return ValidatedAttachment(path: resolved, mimeType: mime, bytes: data, sha256: digest)
  }

  static func readAttachments(paths: [String]) throws -> [ValidatedAttachment] {
    guard paths.count <= maxAttachments else {
      throw Problem("[INVALID_ATTACHMENT] At most \(maxAttachments) attachments are allowed per request.")
    }
    var remaining = maxTotalBytes
    var out: [ValidatedAttachment] = []
    for raw in paths {
      let item = try readAttachment(path: raw, remainingBudget: remaining)
      remaining -= item.bytes.count
      out.append(item)
    }
    return out
  }

  static func validatePaths(_ paths: [String]) throws -> [String] {
    try readAttachments(paths: paths).map(\.path)
  }
}

/// Returns true if a shell/tool command string references a protected secret path (e.g. .env, *.pem, id_rsa).
func commandReferencesProtectedSecretPath(_ command: String) -> Bool {
  let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`;|&()<>="))
  for rawToken in command.components(separatedBy: separators) {
    let token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: ",:"))
    guard !token.isEmpty, !token.hasPrefix("-") else { continue }
    if SafeAttachmentReader.isProtectedSecretPath(token) {
      return true
    }
  }
  return false
}
