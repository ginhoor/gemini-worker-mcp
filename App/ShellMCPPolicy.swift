import Darwin
import Foundation

struct ShellMCPConfig: Codable, Equatable {
  static let defaultTimeoutSeconds = 180
  static let defaultMaxTimeoutSeconds = 600
  static let defaultMaxOutputChars = 12_000
  static let maxTimeoutSecondsRange = 1...3600
  static let maxOutputCharsRange = 256...64_000

  var enabled: Bool = false
  var allowedRoots: [String] = []
  var envDefaults: [String: String] = [:]
  var defaultTimeoutSeconds: Int = ShellMCPConfig.defaultTimeoutSeconds
  var maxTimeoutSeconds: Int = ShellMCPConfig.defaultMaxTimeoutSeconds
  var maxOutputChars: Int = ShellMCPConfig.defaultMaxOutputChars
  var injectRoutingHint: Bool = false

  enum CodingKeys: String, CodingKey {
    case enabled
    case allowedRoots = "allowed_roots"
    case envDefaults = "env_defaults"
    case defaultTimeoutSeconds = "default_timeout_seconds"
    case maxTimeoutSeconds = "max_timeout_seconds"
    case maxOutputChars = "max_output_chars"
    case injectRoutingHint = "inject_routing_hint"
  }

  init(
    enabled: Bool = false,
    allowedRoots: [String] = [],
    envDefaults: [String: String] = [:],
    defaultTimeoutSeconds: Int = ShellMCPConfig.defaultTimeoutSeconds,
    maxTimeoutSeconds: Int = ShellMCPConfig.defaultMaxTimeoutSeconds,
    maxOutputChars: Int = ShellMCPConfig.defaultMaxOutputChars,
    injectRoutingHint: Bool = false
  ) {
    self.enabled = enabled
    self.allowedRoots = allowedRoots
    self.envDefaults = envDefaults
    self.defaultTimeoutSeconds = defaultTimeoutSeconds
    self.maxTimeoutSeconds = maxTimeoutSeconds
    self.maxOutputChars = maxOutputChars
    self.injectRoutingHint = injectRoutingHint
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
    allowedRoots = try container.decodeIfPresent([String].self, forKey: .allowedRoots) ?? []
    envDefaults = try container.decodeIfPresent([String: String].self, forKey: .envDefaults) ?? [:]
    defaultTimeoutSeconds =
      try container.decodeIfPresent(Int.self, forKey: .defaultTimeoutSeconds)
      ?? Self.defaultTimeoutSeconds
    maxTimeoutSeconds =
      try container.decodeIfPresent(Int.self, forKey: .maxTimeoutSeconds)
      ?? Self.defaultMaxTimeoutSeconds
    maxOutputChars =
      try container.decodeIfPresent(Int.self, forKey: .maxOutputChars) ?? Self.defaultMaxOutputChars
    injectRoutingHint =
      try container.decodeIfPresent(Bool.self, forKey: .injectRoutingHint) ?? false
  }

  static func fromJSONDictionary(_ dict: [String: Any]?) -> ShellMCPConfig {
    guard let dict else { return ShellMCPConfig() }
    let enabled = ShellMCPPolicy.strictBool(dict["enabled"]) ?? false
    var roots: [String] = []
    if let rawRoots = dict["allowed_roots"] as? [Any] {
      for item in rawRoots {
        if let s = item as? String {
          let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty { roots.append(trimmed) }
        }
      }
    }
    var envDefaults: [String: String] = [:]
    if let rawEnv = dict["env_defaults"] as? [String: Any] {
      for (k, v) in rawEnv {
        if let s = v as? String {
          envDefaults[k] = s
        }
      }
    }
    let defaultTimeout = ShellMCPPolicy.exactInt(dict["default_timeout_seconds"]) ?? defaultTimeoutSeconds
    let maxTimeout = ShellMCPPolicy.exactInt(dict["max_timeout_seconds"]) ?? defaultMaxTimeoutSeconds
    let maxOutput = ShellMCPPolicy.exactInt(dict["max_output_chars"]) ?? defaultMaxOutputChars
    let injectHint = ShellMCPPolicy.strictBool(dict["inject_routing_hint"]) ?? false
    return ShellMCPConfig(
      enabled: enabled,
      allowedRoots: roots,
      envDefaults: envDefaults,
      defaultTimeoutSeconds: defaultTimeout,
      maxTimeoutSeconds: maxTimeout,
      maxOutputChars: maxOutput,
      injectRoutingHint: injectHint
    )
  }

  func toJSONDictionary() -> [String: Any] {
    [
      "enabled": enabled,
      "allowed_roots": allowedRoots,
      "env_defaults": envDefaults,
      "default_timeout_seconds": defaultTimeoutSeconds,
      "max_timeout_seconds": maxTimeoutSeconds,
      "max_output_chars": maxOutputChars,
      "inject_routing_hint": injectRoutingHint,
    ]
  }

  /// Fail-closed loader: missing, unreadable, or malformed settings always return disabled defaults.
  static func load(from configURL: URL) -> ShellMCPConfig {
    guard let data = try? Data(contentsOf: configURL),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return ShellMCPConfig()
    }
    return fromJSONDictionary(json["shell_mcp"] as? [String: Any])
  }

  func validate() throws {
    guard Self.maxTimeoutSecondsRange.contains(maxTimeoutSeconds) else {
      throw Problem(
        "[SHELL_MCP_CONFIG_INVALID] max_timeout_seconds must be within \(Self.maxTimeoutSecondsRange.lowerBound)...\(Self.maxTimeoutSecondsRange.upperBound)."
      )
    }
    guard Self.maxTimeoutSecondsRange.contains(defaultTimeoutSeconds),
      defaultTimeoutSeconds <= maxTimeoutSeconds
    else {
      throw Problem(
        "[SHELL_MCP_CONFIG_INVALID] default_timeout_seconds must be within 1...\(maxTimeoutSeconds)."
      )
    }
    guard Self.maxOutputCharsRange.contains(maxOutputChars) else {
      throw Problem(
        "[SHELL_MCP_CONFIG_INVALID] max_output_chars must be within \(Self.maxOutputCharsRange.lowerBound)...\(Self.maxOutputCharsRange.upperBound)."
      )
    }
    for root in allowedRoots {
      let trimmed = root.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, !trimmed.contains("\0"),
        !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else {
        throw Problem("[SHELL_MCP_CONFIG_INVALID] allowed_roots contains an invalid path entry.")
      }
      let expanded = (trimmed as NSString).expandingTildeInPath
      guard expanded.hasPrefix("/") else {
        throw Problem("[SHELL_MCP_CONFIG_INVALID] allowed_roots entries must be absolute or ~/ paths.")
      }
      let resolved = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
      guard resolved != "/" else {
        throw Problem("[SHELL_MCP_CONFIG_INVALID] Filesystem root '/' cannot be added to allowed_roots.")
      }
    }
    for key in envDefaults.keys {
      try ShellMCPPolicy.validateEnvKey(key)
    }
  }
}

enum ShellMCPPolicy {
  private static let envKeyRegex = try! NSRegularExpression(pattern: #"^[A-Za-z_][A-Za-z0-9_]*$"#)

  private static let dangerousEnvExactKeys: Set<String> = [
    "HOME",
    "BASH_ENV",
    "ENV",
    "ZDOTDIR",
    "FPATH",
    "IFS",
    "PROMPT_COMMAND",
    "PYTHONSTARTUP",
    "PYTHONPATH",
    "NODE_OPTIONS",
    "PERL5OPT",
    "RUBYOPT",
    "GIT_SSH_COMMAND",
    "GIT_ASKPASS",
    "GIT_EXEC_PATH",
    "GIT_EXTERNAL_DIFF",
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "PATH",
  ]

  private static let dangerousEnvPrefixes: [String] = [
    "DYLD_",
    "LD_",
    "BASH_FUNC_",
  ]

  private static let protectedDirectorySegments: Set<String> = [
    ".git",
    ".ssh",
    ".aws",
    ".kube",
    ".docker",
    ".gnupg",
  ]

  private struct BlockedCommandRule {
    let label: String
    let regex: NSRegularExpression
  }

  /// Shared command start boundary covering line starts, newlines, `;`, `&`, `|`, `(`, `{`, `$(`,
  /// backticks, optional `VAR=val` assignments, and common wrapper executables.
  private static let cmdStart =
    #"(?:(?:^|[\r\n;&|({]|\$\(|`)\s*)(?:(?:[A-Za-z_][A-Za-z0-9_]*=[^\s;&|()]*\s+)*)(?:(?:(?:/usr/bin/|/bin/)?(?:env|command|builtin|exec|nohup|nice|timeout)\s+(?:[^\r\n;&|()]+\s+)?)?)"#
  private static let cmdEnd = #"(?:\s|$|[\r\n;&|)}`'"])"#

  private static let blockedCommandRules: [BlockedCommandRule] = {
    let specs: [(String, String)] = [
      ("sudo", "\(cmdStart)(?:/usr/bin/)?sudo\(cmdEnd)"),
      ("su", "\(cmdStart)(?:/usr/bin/)?su\(cmdEnd)"),
      ("doas", "\(cmdStart)(?:/usr/local/bin/|/opt/homebrew/bin/)?doas\(cmdEnd)"),
      ("git push", #"\bgit\b(?:\s+-[^\r\n;|&()]+)*\s+push\b"#),
      ("git reset --hard", #"\bgit\b[^\r\n;|&()]*\breset\b[^\r\n;|&()]*--hard\b"#),
      ("git clean -f", #"\bgit\b[^\r\n;|&()]*\bclean\b[^\r\n;|&()]*(?:-[a-zA-Z]*f[a-zA-Z]*\b|--force\b)"#),
      ("mkfs", #"\bmkfs(?:\.[a-z0-9]+)?\b"#),
      ("dd if=", #"\bdd\b[^\r\n;|&()]*\bif="#),
      ("shutdown", "\(cmdStart)(?:/sbin/|/usr/sbin/)?shutdown\(cmdEnd)"),
      ("reboot", "\(cmdStart)(?:/sbin/|/usr/sbin/)?reboot\(cmdEnd)"),
      ("launchctl unload", #"\blaunchctl\s+(?:unload|bootout|remove)\b"#),
      (
        "security keychain access",
        #"\bsecurity\s+(?:-[a-zA-Z0-9-]+\s+)*(?:find-generic-password|find-internet-password|dump-keychain|export)\b"#
      ),
      (
        "curl|sh",
        #"\b(?:curl|wget)\b[^\r\n;]*\|\s*(?:(?:/bin/|/usr/bin/)?(?:ba|z|da|k)?sh)\b"#
      ),
    ]
    return specs.compactMap { label, pattern in
      guard
        let rx = try? NSRegularExpression(
          pattern: pattern, options: [.caseInsensitive, .anchorsMatchLines])
      else {
        return nil
      }
      return BlockedCommandRule(label: label, regex: rx)
    }
  }()

  private static let rmRecursiveForceRegex = try! NSRegularExpression(
    pattern:
      #"\brm\b[^\r\n;|&()]*(?:-[a-zA-Z]*r[a-zA-Z]*f[a-zA-Z]*|-[a-zA-Z]*f[a-zA-Z]*r[a-zA-Z]*|(?:-r\b|--recursive\b)[^\r\n;|&()]*(?:-f\b|--force\b)|(?:-f\b|--force\b)[^\r\n;|&()]*(?:-r\b|--recursive\b))[^\r\n;|&()]*\s+['"]?/(?:\*|['"]|\s|$|[\r\n;&|)}])"#,
    options: [.caseInsensitive, .anchorsMatchLines]
  )

  /// Strict CFBoolean check preventing NSNumber bridging (`1 as? Bool == true`).
  static func strictBool(_ value: Any?) -> Bool? {
    guard let value else { return nil }
    guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
    return value as? Bool
  }

  /// Non-trapping exact integer conversion rejecting booleans, NaN, Infinity, `1e100`,
  /// and rounded-up `Double(Int.max)`.
  static func exactInt(_ value: Any?) -> Int? {
    guard let value, strictBool(value) == nil else { return nil }
    if let i = value as? Int {
      return i
    }
    if let d = value as? Double {
      guard d.isFinite else { return nil }
      return Int(exactly: d)
    }
    if let num = value as? NSNumber {
      let type = String(cString: num.objCType)
      if type == "d" || type == "f" {
        let d = num.doubleValue
        guard d.isFinite else { return nil }
        return Int(exactly: d)
      }
      if let i = Int(exactly: num.int64Value) {
        return i
      }
    }
    return nil
  }

  /// Checks opt-in enabled flag, non-empty allowed_roots, and full config validity (strict fail-closed).
  static func requireEnabled(_ config: ShellMCPConfig) throws {
    guard config.enabled else {
      throw Problem(
        "[SHELL_MCP_DISABLED] shell_mcp is disabled by default. Enable shell_mcp.enabled in Settings or settings.json."
      )
    }
    guard !config.allowedRoots.isEmpty else {
      throw Problem(
        "[SHELL_MCP_NO_ALLOWED_ROOTS] shell_mcp has no configured allowed_roots. Add one or more workspace directories in Settings or settings.json."
      )
    }
    try config.validate()
  }

  /// Delegates to `SafeAttachmentReader.isProtectedSecretPath` and blocks sensitive credential/app dirs.
  static func isProtectedSecretPath(_ rawPath: String) -> Bool {
    if SafeAttachmentReader.isProtectedSecretPath(rawPath) {
      return true
    }
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
    let segments = normalized.split(separator: "/").map { $0.lowercased() }
    guard !segments.isEmpty else { return false }

    for seg in segments {
      if protectedDirectorySegments.contains(seg) {
        return true
      }
      if seg == "com.google.geminimacos" || seg.hasPrefix("com.google.geminimacos.") {
        return true
      }
    }

    if segments.count >= 2 {
      for i in 0..<(segments.count - 1) {
        if segments[i] == "library" && (segments[i + 1] == "cookies" || segments[i + 1] == "keychains") {
          return true
        }
      }
    }
    if segments.count >= 3 {
      for i in 0..<(segments.count - 2) {
        if segments[i] == "library"
          && segments[i + 1] == "logs"
          && segments[i + 2] == "gemini worker"
        {
          return true
        }
      }
    }
    if segments.count >= 4 {
      for i in 0..<(segments.count - 3) {
        if segments[i] == "library"
          && segments[i + 1] == "application support"
          && (segments[i + 2] == "gemini worker" || segments[i + 2] == "gemini desktop worker")
        {
          return true
        }
      }
    }
    return false
  }

  static func canonicalizeRoot(_ rawRoot: String) -> String? {
    let trimmed = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("\0"),
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    let expanded = (trimmed as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else { return nil }
    let resolved = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
    guard resolved != "/" else { return nil }
    return resolved
  }

  static func isStrictSubpath(_ child: String, of parent: String) -> Bool {
    if child == parent { return true }
    let prefix = parent.hasSuffix("/") ? parent : parent + "/"
    return child.hasPrefix(prefix)
  }

  /// Resolves symlinks on `rawPath` (or nearest existing ancestor when `allowCreate` is true)
  /// and verifies strict containment within `allowedRoots`.
  /// Never includes any configured `allowed_roots` paths in error messages.
  static func canonicalizeAndAuthorizePath(
    _ rawPath: String,
    allowedRoots: [String],
    allowCreate: Bool = false
  ) throws -> String {
    let canonicalRoots = allowedRoots.compactMap(canonicalizeRoot)
    guard !canonicalRoots.isEmpty else {
      throw Problem(
        "[SHELL_MCP_NO_ALLOWED_ROOTS] shell_mcp has no valid configured allowed_roots."
      )
    }
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("\0"),
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else {
      throw Problem("[INVALID_PATH] Path is empty or contains invalid characters.")
    }
    let expanded = (trimmed as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else {
      throw Problem("[INVALID_PATH] Path must be an absolute path or ~/path.")
    }

    let resolved = resolveCanonicalPath(expanded, allowCreate: allowCreate)
    guard canonicalRoots.contains(where: { isStrictSubpath(resolved, of: $0) }) else {
      throw Problem(
        "[PATH_OUTSIDE_ALLOWED_ROOTS] Requested path is outside configured allowed_roots."
      )
    }
    return resolved
  }

  /// Walks component-by-component from a verified canonical `allowed_root` using
  /// `openat(dirfd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` so ancestor
  /// symlink swaps cannot escape containment. Caller owns the returned file descriptor.
  static func openVerifiedDirectoryFD(
    for rawPath: String,
    allowedRoots: [String],
    rejectSecretPaths: Bool = true
  ) throws -> (fd: Int32, resolvedPath: String, matchedRoot: String) {
    let canonicalRoots = allowedRoots.compactMap(canonicalizeRoot)
    guard !canonicalRoots.isEmpty else {
      throw Problem(
        "[SHELL_MCP_NO_ALLOWED_ROOTS] shell_mcp has no valid configured allowed_roots."
      )
    }
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("\0"),
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else {
      throw Problem("[INVALID_PATH] Path is empty or contains invalid characters.")
    }
    let expanded = (trimmed as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else {
      throw Problem("[INVALID_PATH] Path must be an absolute path or ~/path.")
    }
    if rejectSecretPaths && (isProtectedSecretPath(trimmed) || isProtectedSecretPath(expanded)) {
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to access protected credential or secret path.")
    }

    let resolved = resolveCanonicalPath(expanded, allowCreate: false)
    if rejectSecretPaths && isProtectedSecretPath(resolved) {
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to access protected credential or secret path.")
    }
    // Prefer the longest matching canonical root to minimize walked components.
    guard
      let matchedRoot = canonicalRoots
        .filter({ isStrictSubpath(resolved, of: $0) })
        .max(by: { $0.count < $1.count })
    else {
      throw Problem(
        "[PATH_OUTSIDE_ALLOWED_ROOTS] Requested path is outside configured allowed_roots."
      )
    }

    var curFD = Darwin.open(matchedRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard curFD >= 0 else {
      let err = errno
      if err == ELOOP {
        throw Problem("[SYMLINK_REFUSED] Configured root symlink refused for safety.")
      }
      throw Problem("[INVALID_CWD] Working directory does not exist or is not a directory.")
    }

    let relPrefix = matchedRoot.hasSuffix("/") ? matchedRoot : matchedRoot + "/"
    if resolved != matchedRoot {
      let rel = resolved.hasPrefix(relPrefix) ? String(resolved.dropFirst(relPrefix.count)) : ""
      let components = rel.split(separator: "/").map(String.init)
      for comp in components {
        guard !comp.isEmpty, comp != ".", comp != ".." else {
          Darwin.close(curFD)
          throw Problem("[PATH_OUTSIDE_ALLOWED_ROOTS] Invalid path component.")
        }
        let nextFD = Darwin.openat(curFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        Darwin.close(curFD)
        guard nextFD >= 0 else {
          let err = errno
          if err == ELOOP {
            throw Problem("[SYMLINK_REFUSED] Symlink directory refused for safety.")
          }
          throw Problem("[INVALID_CWD] Working directory does not exist or is not a directory.")
        }
        curFD = nextFD
      }
    }

    return (curFD, resolved, matchedRoot)
  }

  /// Opens a verified directory descriptor for a regular file's parent directory without following
  /// symlinks along the relative path inside `allowed_roots`. Caller owns `parentFD`.
  static func openVerifiedParentFDForFile(
    _ rawPath: String,
    allowedRoots: [String]
  ) throws -> (parentFD: Int32, leafName: String, authorizedPath: String) {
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
    if isProtectedSecretPath(trimmed) || isProtectedSecretPath(expanded) {
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to access protected credential or secret path.")
    }

    let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
    if isProtectedSecretPath(standardized) {
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to access protected credential or secret path.")
    }

    // Check symlink leaf before walking parent so escapes/secret-pointing symlinks report clear codes.
    var lst = stat()
    if Darwin.lstat(standardized, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
      let resolvedTarget = URL(fileURLWithPath: standardized).resolvingSymlinksInPath().path
      if isProtectedSecretPath(resolvedTarget) {
        throw Problem("[SECRET_PATH_BLOCKED] Symlink resolves to a protected credential or secret path.")
      }
      let canonicalRoots = allowedRoots.compactMap(canonicalizeRoot)
      guard !canonicalRoots.isEmpty else {
        throw Problem("[SHELL_MCP_NO_ALLOWED_ROOTS] shell_mcp has no valid configured allowed_roots.")
      }
      if !canonicalRoots.contains(where: { isStrictSubpath(resolvedTarget, of: $0) }) {
        throw Problem("[PATH_OUTSIDE_ALLOWED_ROOTS] Requested path is outside configured allowed_roots.")
      }
      throw Problem("[SYMLINK_REFUSED] Symlink refused for safety.")
    }

    let parentPath = URL(fileURLWithPath: standardized).deletingLastPathComponent().path
    let leafName = URL(fileURLWithPath: standardized).lastPathComponent
    guard !leafName.isEmpty, leafName != ".", leafName != "..", !leafName.contains("/") else {
      throw Problem("[INVALID_PATH] Invalid file name.")
    }

    let (parentFD, resolvedParent, _) = try openVerifiedDirectoryFD(
      for: parentPath,
      allowedRoots: allowedRoots,
      rejectSecretPaths: true
    )
    let authorizedPath = URL(fileURLWithPath: resolvedParent).appendingPathComponent(leafName).path
    if isProtectedSecretPath(authorizedPath) {
      Darwin.close(parentFD)
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to access protected credential or secret path.")
    }
    return (parentFD, leafName, authorizedPath)
  }

  private static func resolveCanonicalPath(_ expandedAbsolutePath: String, allowCreate: Bool) -> String {
    let standardized = URL(fileURLWithPath: expandedAbsolutePath).standardizedFileURL.path
    if !allowCreate || FileManager.default.fileExists(atPath: standardized) {
      return URL(fileURLWithPath: standardized).resolvingSymlinksInPath().path
    }
    var current = URL(fileURLWithPath: standardized)
    var missingComponents: [String] = []
    let fm = FileManager.default
    while !fm.fileExists(atPath: current.path) && current.path != "/" {
      missingComponents.append(current.lastPathComponent)
      current = current.deletingLastPathComponent()
    }
    var resolved = current.resolvingSymlinksInPath()
    for component in missingComponents.reversed() {
      resolved.appendPathComponent(component)
    }
    return resolved.standardizedFileURL.path
  }

  /// Normalizes simple quote/backslash obfuscations (`s\udo`, `git p"u"sh`, line continuations)
  /// so defense-in-depth command policy catches straightforward evasions.
  private static func normalizeCommandForPolicy(_ command: String) -> String {
    var out = command
      .replacingOccurrences(of: "\\\r\n", with: "")
      .replacingOccurrences(of: "\\\n", with: "")
    var scalars = String.UnicodeScalarView()
    var iter = out.unicodeScalars.makeIterator()
    while let s = iter.next() {
      if s == "\\" {
        if let next = iter.next() {
          scalars.append(next)
        }
        continue
      }
      if s == "\"" || s == "'" {
        continue
      }
      scalars.append(s)
    }
    out = String(scalars)
    return out
  }

  static func validateCommand(_ command: String) throws {
    let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !command.contains("\0") else {
      throw Problem("[INVALID_COMMAND] Command must be non-empty and contain no NUL bytes.")
    }
    let normalized = normalizeCommandForPolicy(command)
    let candidates = normalized == command ? [command] : [command, normalized]

    for candidate in candidates {
      let fullRange = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
      if rmRecursiveForceRegex.firstMatch(in: candidate, options: [], range: fullRange) != nil {
        throw Problem("[COMMAND_BLOCKED] command blocked: rm -rf / is blocked by policy.")
      }
      for rule in blockedCommandRules {
        if rule.regex.firstMatch(in: candidate, options: [], range: fullRange) != nil {
          throw Problem("[COMMAND_BLOCKED] command blocked: \(rule.label) is blocked by policy.")
        }
      }
    }
  }

  static func isDangerousEnvKey(_ key: String) -> Bool {
    let upper = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    if dangerousEnvExactKeys.contains(upper) {
      return true
    }
    return dangerousEnvPrefixes.contains(where: { upper.hasPrefix($0) })
  }

  static func validateEnvKey(_ key: String) throws {
    guard !key.isEmpty,
      !key.contains("="),
      !key.contains("\0"),
      !key.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else {
      throw Problem("[ENV_KEY_BLOCKED] Invalid environment variable name.")
    }
    if isDangerousEnvKey(key) {
      throw Problem("[ENV_KEY_BLOCKED] Environment variable '\(key)' is blocked by policy.")
    }
    let range = NSRange(key.startIndex..<key.endIndex, in: key)
    guard envKeyRegex.firstMatch(in: key, options: [], range: range) != nil else {
      throw Problem("[ENV_KEY_BLOCKED] Environment variable '\(key)' must match ^[A-Za-z_][A-Za-z0-9_]*$.")
    }
  }

  static func parseEnvJSON(_ raw: String?) throws -> [String: String] {
    guard let raw else { return [:] }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [:] }
    guard let data = trimmed.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      throw Problem("[INVALID_PARAM] env_json must be a valid JSON object of string values.")
    }
    var out: [String: String] = [:]
    for (k, v) in obj {
      try validateEnvKey(k)
      guard let s = v as? String, !s.contains("\0") else {
        throw Problem("[INVALID_PARAM] env_json value for '\(k)' must be a string without NUL bytes.")
      }
      out[k] = s
    }
    return out
  }

  static func stripGitEnvOverrides(from env: [String: String]) -> [String: String] {
    var out: [String: String] = [:]
    for (k, v) in env {
      if k.uppercased().hasPrefix("GIT_") { continue }
      out[k] = v
    }
    return out
  }

  static func sanitizeEnvironment(
    base: [String: String] = ProcessInfo.processInfo.environment,
    defaults: [String: String] = [:],
    overridesJSON: String? = nil
  ) throws -> [String: String] {
    var env: [String: String] = [:]
    for (k, v) in base {
      let upper = k.uppercased()
      if upper == "PATH" { continue }
      // Preserve trusted base HOME while blocking HOME overrides from defaults/overridesJSON.
      if upper != "HOME" && isDangerousEnvKey(k) { continue }
      if !v.contains("\0") {
        env[k] = v
      }
    }
    let standardPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    if let basePath = base["PATH"], !basePath.isEmpty, !basePath.contains("\0") {
      env["PATH"] = "\(standardPaths):\(basePath)"
    } else {
      env["PATH"] = standardPaths
    }

    for (k, v) in defaults {
      try validateEnvKey(k)
      guard !v.contains("\0") else {
        throw Problem("[INVALID_PARAM] env_defaults value contains NUL bytes.")
      }
      env[k] = v
    }

    let overrides = try parseEnvJSON(overridesJSON)
    for (k, v) in overrides {
      env[k] = v
    }
    return env
  }
}
