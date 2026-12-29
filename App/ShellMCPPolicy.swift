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
      let resolved =
        ShellMCPPolicy.posixRealpath(expanded)
        ?? URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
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
  static let maxCommandBytes = 65_536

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

  private static let blockedPrivilegedCommands: Set<String> = [
    "sudo", "su", "doas", "shutdown", "reboot",
  ]

  private static let blockedSecuritySubcommands: Set<String> = [
    "find-generic-password",
    "find-internet-password",
    "dump-keychain",
    "export",
  ]

  private static let blockedLaunchctlSubcommands: Set<String> = [
    "unload", "bootout", "remove",
  ]

  private static let shellKeywordPrefixes: Set<String> = [
    "!", "time", "if", "then", "do", "else", "elif", "while", "until",
  ]

  private static let wrapperCommands: Set<String> = [
    "env", "command", "builtin", "exec", "nohup", "nice", "timeout",
  ]

  private static let envAssignmentRegex = try! NSRegularExpression(
    pattern: #"^[A-Za-z_][A-Za-z0-9_]*="#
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
      for i in 0...(segments.count - 3) {
        if segments[i] == "library"
          && segments[i + 1] == "logs"
          && segments[i + 2] == "gemini worker"
        {
          return true
        }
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

  static func posixRealpath(_ path: String) -> String? {
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard Darwin.realpath(path, &buf) != nil else { return nil }
    return String(cString: buf)
  }

  static func canonicalizeRoot(_ rawRoot: String) -> String? {
    let trimmed = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("\0"),
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    let expanded = (trimmed as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else { return nil }
    let resolved =
      posixRealpath(expanded)
      ?? URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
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

    // Walk component-by-component from "/" using openat + O_SEARCH | O_NOFOLLOW so neither root
    // ancestors nor relative descendants can be swapped with symlinks, while still permitting
    // traverse-only (0111/0711) ancestor directories and Seatbelt-sandboxed MCP hosts.
    var curFD = Darwin.open("/", Darwin.O_SEARCH | O_DIRECTORY | O_CLOEXEC)
    guard curFD >= 0 else {
      throw Problem("[INVALID_CWD] Unable to open filesystem root for verification.")
    }

    let components = resolved.split(separator: "/").map(String.init)
    for comp in components {
      guard !comp.isEmpty, comp != ".", comp != ".." else {
        Darwin.close(curFD)
        throw Problem("[PATH_OUTSIDE_ALLOWED_ROOTS] Invalid path component.")
      }
      let nextFD = Darwin.openat(curFD, comp, Darwin.O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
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

    // Confirm the pinned descriptor resolves to the exact canonical authorized path.
    var pathBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard Darwin.fcntl(curFD, F_GETPATH, &pathBuf) == 0 else {
      Darwin.close(curFD)
      throw Problem("[INVALID_CWD] Unable to verify pinned working directory.")
    }
    let verifiedPath = String(cString: pathBuf)
    guard canonicalRoots.contains(where: { isStrictSubpath(verifiedPath, of: $0) }) else {
      Darwin.close(curFD)
      throw Problem("[PATH_OUTSIDE_ALLOWED_ROOTS] Requested path is outside configured allowed_roots.")
    }
    if rejectSecretPaths && isProtectedSecretPath(verifiedPath) {
      Darwin.close(curFD)
      throw Problem("[SECRET_PATH_BLOCKED] Refusing to access protected credential or secret path.")
    }

    return (curFD, verifiedPath, matchedRoot)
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
      let resolvedTarget =
        posixRealpath(standardized)
        ?? URL(fileURLWithPath: standardized).resolvingSymlinksInPath().path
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
    if let real = posixRealpath(standardized) {
      return real
    }
    if !allowCreate {
      return URL(fileURLWithPath: standardized).resolvingSymlinksInPath().path
    }
    var current = URL(fileURLWithPath: standardized)
    var missingComponents: [String] = []
    let fm = FileManager.default
    while !fm.fileExists(atPath: current.path) && current.path != "/" {
      missingComponents.append(current.lastPathComponent)
      current = current.deletingLastPathComponent()
    }
    let resolvedBase = posixRealpath(current.path) ?? current.resolvingSymlinksInPath().path
    var resolved = URL(fileURLWithPath: resolvedBase)
    for component in missingComponents.reversed() {
      resolved.appendPathComponent(component)
    }
    return resolved.standardizedFileURL.path
  }

  private struct CommandSegment {
    let words: [String]
    let pipedIntoNext: Bool
  }

  private enum SubshellFrame {
    case paren(outerInDoubleQuote: Bool)
    case backtick(outerInDoubleQuote: Bool)
  }

  /// Strictly O(n) linear shell-segment tokenizer: splits on command separators (`\n`, `\r`, `;`,
  /// `|`, `&`, `(`, `)`, `{`, `}`, `` ` ``, `$(`), preserves single-quote literal backslash semantics,
  /// handles line continuations outside single quotes, tracks quoted command-substitution state,
  /// and keeps fd-duplication redirections (`2>&1`, `>&2`, `<&0`, `2>&-`) intact as single tokens.
  private static func tokenizeCommandSegments(_ command: String) -> [CommandSegment] {
    let chars = Array(command.unicodeScalars)
    let count = chars.count

    var segments: [CommandSegment] = []
    var currentWords: [String] = []
    var currentWord = String.UnicodeScalarView()
    var hasWord = false
    var inSingleQuote = false
    var inDoubleQuote = false
    var subshellStack: [SubshellFrame] = []
    var i = 0

    func flushWord() {
      if hasWord {
        currentWords.append(String(currentWord))
        currentWord.removeAll(keepingCapacity: true)
        hasWord = false
      }
    }

    func flushSegment(piped: Bool) {
      flushWord()
      if !currentWords.isEmpty {
        segments.append(CommandSegment(words: currentWords, pipedIntoNext: piped))
        currentWords.removeAll(keepingCapacity: true)
      }
    }

    while i < count {
      let c = chars[i]
      // Inside single quotes, ONLY `'` ends the quote; backslashes and newlines are strictly literal.
      if inSingleQuote {
        if c == "'" {
          inSingleQuote = false
        } else {
          currentWord.append(c)
          hasWord = true
        }
        i += 1
        continue
      }

      // Outside single quotes, backslash handles line continuation (`\<LF>`, `\<CR><LF>`) or escapes next scalar.
      if c == "\\" {
        if i + 1 < count {
          if chars[i + 1] == "\n" {
            i += 2
            continue
          }
          if chars[i + 1] == "\r" && i + 2 < count && chars[i + 2] == "\n" {
            i += 3
            continue
          }
          currentWord.append(chars[i + 1])
          hasWord = true
          i += 2
          continue
        }
        i += 1
        continue
      }

      if inDoubleQuote {
        if c == "\"" {
          inDoubleQuote = false
          i += 1
        } else if c == "`" {
          flushSegment(piped: false)
          subshellStack.append(.backtick(outerInDoubleQuote: true))
          inDoubleQuote = false
          i += 1
        } else if c == "$" && i + 1 < count && chars[i + 1] == "(" {
          flushSegment(piped: false)
          subshellStack.append(.paren(outerInDoubleQuote: true))
          inDoubleQuote = false
          i += 2
        } else {
          currentWord.append(c)
          hasWord = true
          i += 1
        }
        continue
      }

      if c == "'" {
        inSingleQuote = true
        hasWord = true
        i += 1
        continue
      }
      if c == "\"" {
        inDoubleQuote = true
        hasWord = true
        i += 1
        continue
      }
      if c == " " || c == "\t" {
        flushWord()
        i += 1
        continue
      }
      if c == "`" {
        flushSegment(piped: false)
        if case .backtick(let outerDQ) = subshellStack.last {
          _ = subshellStack.popLast()
          inDoubleQuote = outerDQ
        } else {
          subshellStack.append(.backtick(outerInDoubleQuote: false))
        }
        i += 1
        continue
      }
      if c == "$" && i + 1 < count && chars[i + 1] == "(" {
        flushSegment(piped: false)
        subshellStack.append(.paren(outerInDoubleQuote: false))
        i += 2
        continue
      }
      if c == "(" {
        flushSegment(piped: false)
        subshellStack.append(.paren(outerInDoubleQuote: false))
        i += 1
        continue
      }
      if c == ")" {
        flushSegment(piped: false)
        if case .paren(let outerDQ) = subshellStack.last {
          _ = subshellStack.popLast()
          inDoubleQuote = outerDQ
        }
        i += 1
        continue
      }
      if c == "\n" || c == "\r" || c == ";" || c == "{" || c == "}" {
        flushSegment(piped: false)
        i += 1
        continue
      }
      if c == "|" {
        if i + 1 < count && chars[i + 1] == "|" {
          flushSegment(piped: false)
          i += 2
          continue
        }
        flushSegment(piped: true)
        i += 1
        continue
      }
      if c == "&" {
        if i + 1 < count && chars[i + 1] == "&" {
          flushSegment(piped: false)
          i += 2
          continue
        }
        if i + 1 < count && chars[i + 1] == ">" {
          // Bash/zsh `&>file` redirection token stays inside the current segment.
          flushWord()
          currentWord.append(c)
          currentWord.append(chars[i + 1])
          hasWord = true
          i += 2
          continue
        }
        flushSegment(piped: false)
        i += 1
        continue
      }
      // Treat unquoted redirection operators (`>`, `>>`, `<`, `2>`, `2>&1`, `2>&-`, `<&0`) as single tokens.
      if c == ">" || c == "<" {
        let existing = String(currentWord)
        let isFDPrefix = hasWord && !existing.isEmpty && existing.utf8.allSatisfy({ (48...57).contains($0) })
        if !isFDPrefix {
          flushWord()
        }
        currentWord.append(c)
        hasWord = true
        i += 1
        while i < count && (chars[i] == ">" || chars[i] == "<" || chars[i] == "&") {
          currentWord.append(chars[i])
          i += 1
        }
        // When operator ends with `&` (e.g. `2>&`, `>&`, `<&`), consume trailing fd digits or `-`.
        if let last = currentWord.last, last == "&" {
          while i < count && ((chars[i].value >= 48 && chars[i].value <= 57) || chars[i] == "-") {
            currentWord.append(chars[i])
            i += 1
          }
        }
        if i < count && chars[i] != " " && chars[i] != "\t" && chars[i] != "\n" && chars[i] != "\r" {
          flushWord()
        }
        continue
      }

      currentWord.append(c)
      hasWord = true
      i += 1
    }
    flushSegment(piped: false)
    return segments
  }

  private static func isRedirectionToken(_ word: String) -> Bool {
    guard !word.isEmpty else { return false }
    var idx = word.startIndex
    if word[idx] == "&" {
      idx = word.index(after: idx)
      return idx < word.endIndex && word[idx] == ">"
    }
    while idx < word.endIndex && word[idx].isASCII && word[idx].isNumber {
      idx = word.index(after: idx)
    }
    guard idx < word.endIndex else { return false }
    let ch = word[idx]
    return ch == ">" || ch == "<"
  }

  private static func isEnvAssignment(_ word: String) -> Bool {
    let range = NSRange(word.startIndex..<word.endIndex, in: word)
    return envAssignmentRegex.firstMatch(in: word, options: [], range: range) != nil
  }

  private static func baseCommandName(_ raw: String) -> String {
    var lower = raw.lowercased()
    // Handle zsh `=cmd` path expansion (e.g. `=sudo` -> `sudo`).
    while lower.count > 1 && lower.hasPrefix("=") {
      lower.removeFirst()
    }
    if let slash = lower.lastIndex(of: "/") {
      return String(lower[lower.index(after: slash)...])
    }
    return lower
  }

  /// Strips leading redirections, shell keywords (`!`, `time`, `then`, `do`, ...),
  /// `VAR=val` assignments, and wrapper commands (`env`, `command`, `builtin`, `exec`, `nohup`, `nice`, `timeout`).
  private static func stripLeadingPrefixes(_ words: [String]) -> [String] {
    var idx = 0
    while idx < words.count {
      let w = words[idx]
      let lower = w.lowercased()

      if isRedirectionToken(w) {
        idx += 1
        // Self-contained fd duplications (`2>&1`, `>&2`, `<&0`, `2>&-`) already include their target;
        // other redirections (`>`, `>>`, `<`, `2>`, `&>`, or dangling `>&`) consume the following filename token.
        let isSelfContainedDup = w.contains("&") && w != "&>" && !w.hasSuffix("&")
        if !isSelfContainedDup && idx < words.count {
          idx += 1
        }
        continue
      }
      if shellKeywordPrefixes.contains(lower) {
        idx += 1
        continue
      }
      if isEnvAssignment(w) {
        idx += 1
        continue
      }
      let base = baseCommandName(w)
      if wrapperCommands.contains(base) {
        idx += 1
        // Skip wrapper flags and common value operands (`-u USER`, `-n 10`, `timeout 5`).
        while idx < words.count {
          let arg = words[idx]
          if arg == "--" {
            idx += 1
            break
          }
          if arg.hasPrefix("-") && arg.count > 1 {
            idx += 1
            if (base == "env" && (arg == "-u" || arg == "-C" || arg == "-S"))
              || (base == "nice" && arg == "-n")
              || (base == "timeout" && (arg == "-s" || arg == "-k"))
            {
              if idx < words.count { idx += 1 }
            }
            continue
          }
          if base == "env" && isEnvAssignment(arg) {
            idx += 1
            continue
          }
          if base == "timeout", Double(arg.trimmingCharacters(in: CharacterSet(charactersIn: "smhdSMHD"))) != nil {
            idx += 1
            continue
          }
          break
        }
        continue
      }
      break
    }
    return idx < words.count ? Array(words[idx...]) : []
  }

  static func validateCommand(_ command: String) throws {
    guard command.utf8.count <= maxCommandBytes else {
      throw Problem("[INVALID_COMMAND] Command exceeds maximum allowed length of \(maxCommandBytes) bytes.")
    }
    let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !command.contains("\0") else {
      throw Problem("[INVALID_COMMAND] Command must be non-empty and contain no NUL bytes.")
    }

    let rawSegments = tokenizeCommandSegments(command)
    let normalizedHeads = rawSegments.map { (words: stripLeadingPrefixes($0.words), piped: $0.pipedIntoNext) }

    for (idx, seg) in normalizedHeads.enumerated() {
      guard !seg.words.isEmpty else { continue }
      let cmd = baseCommandName(seg.words[0])
      let args = Array(seg.words.dropFirst())

      if blockedPrivilegedCommands.contains(cmd) {
        throw Problem("[COMMAND_BLOCKED] command blocked: \(cmd) is blocked by policy.")
      }
      if cmd == "mkfs" || cmd.hasPrefix("mkfs.") {
        throw Problem("[COMMAND_BLOCKED] command blocked: mkfs is blocked by policy.")
      }
      if cmd == "dd", args.contains(where: { $0.lowercased().hasPrefix("if=") }) {
        throw Problem("[COMMAND_BLOCKED] command blocked: dd if= is blocked by policy.")
      }
      if cmd == "git" {
        var aIdx = 0
        while aIdx < args.count {
          let arg = args[aIdx]
          if arg == "-C" || arg == "-c" || arg == "--git-dir" || arg == "--work-tree" || arg == "--namespace" {
            aIdx += 2
            continue
          }
          if arg.hasPrefix("-") {
            aIdx += 1
            continue
          }
          break
        }
        if aIdx < args.count {
          let sub = args[aIdx].lowercased()
          let subArgs = Array(args[(aIdx + 1)...])
          if sub == "push" {
            throw Problem("[COMMAND_BLOCKED] command blocked: git push is blocked by policy.")
          }
          if sub == "reset", subArgs.contains(where: { $0.lowercased() == "--hard" }) {
            throw Problem("[COMMAND_BLOCKED] command blocked: git reset --hard is blocked by policy.")
          }
          if sub == "clean" {
            let forced = subArgs.contains { arg in
              let l = arg.lowercased()
              return l == "--force" || (l.hasPrefix("-") && !l.hasPrefix("--") && l.contains("f"))
            }
            if forced {
              throw Problem("[COMMAND_BLOCKED] command blocked: git clean -f is blocked by policy.")
            }
          }
        }
      }
      if cmd == "rm" {
        var hasRecursive = false
        var hasForce = false
        var targetsRoot = false
        var afterDoubleDash = false
        for arg in args {
          if !afterDoubleDash && arg == "--" {
            afterDoubleDash = true
            continue
          }
          if !afterDoubleDash && arg.hasPrefix("-") && arg.count > 1 {
            let l = arg.lowercased()
            if l == "--recursive" {
              hasRecursive = true
            } else if l == "--force" {
              hasForce = true
            } else if !l.hasPrefix("--") {
              if l.contains("r") { hasRecursive = true }
              if l.contains("f") { hasForce = true }
            }
          } else {
            if arg == "/" || arg == "/*" {
              targetsRoot = true
            }
          }
        }
        if hasRecursive && hasForce && targetsRoot {
          throw Problem("[COMMAND_BLOCKED] command blocked: rm -rf / is blocked by policy.")
        }
      }
      if cmd == "launchctl", let sub = args.first?.lowercased(),
        blockedLaunchctlSubcommands.contains(sub)
      {
        throw Problem("[COMMAND_BLOCKED] command blocked: launchctl \(sub) is blocked by policy.")
      }
      if cmd == "security" {
        var aIdx = 0
        while aIdx < args.count && args[aIdx].hasPrefix("-") {
          aIdx += 1
        }
        if aIdx < args.count {
          let sub = args[aIdx].lowercased()
          if blockedSecuritySubcommands.contains(sub) {
            throw Problem("[COMMAND_BLOCKED] command blocked: security keychain access is blocked by policy.")
          }
        }
      }
      // Block `curl ... | sh` / `wget ... | bash` piped execution.
      if (cmd == "curl" || cmd == "wget") && seg.piped {
        var nextIdx = idx + 1
        while nextIdx < normalizedHeads.count {
          let rightSeg = normalizedHeads[nextIdx]
          if let rightFirst = rightSeg.words.first {
            let rightCmd = baseCommandName(rightFirst)
            if ["sh", "bash", "zsh", "dash", "ksh"].contains(rightCmd) {
              throw Problem("[COMMAND_BLOCKED] command blocked: curl|sh is blocked by policy.")
            }
          }
          if !rightSeg.piped { break }
          nextIdx += 1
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
