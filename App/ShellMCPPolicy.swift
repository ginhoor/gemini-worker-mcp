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

  private static func strictBool(_ value: Any?) -> Bool? {
    guard let value else { return nil }
    guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
    return value as? Bool
  }

  private static func strictInt(_ value: Any?) -> Int? {
    guard let value, strictBool(value) == nil else { return nil }
    if let i = value as? Int { return i }
    if let d = value as? Double, d.rounded() == d, d >= Double(Int.min), d <= Double(Int.max) {
      return Int(d)
    }
    return nil
  }

  static func fromJSONDictionary(_ dict: [String: Any]?) -> ShellMCPConfig {
    guard let dict else { return ShellMCPConfig() }
    let enabled = strictBool(dict["enabled"]) ?? false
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
    let defaultTimeout = strictInt(dict["default_timeout_seconds"]) ?? defaultTimeoutSeconds
    let maxTimeout = strictInt(dict["max_timeout_seconds"]) ?? defaultMaxTimeoutSeconds
    let maxOutput = strictInt(dict["max_output_chars"]) ?? defaultMaxOutputChars
    let injectHint = strictBool(dict["inject_routing_hint"]) ?? false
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
  private static let dangerousEnvExactKeys: Set<String> = [
    "BASH_ENV",
    "ENV",
    "ZDOTDIR",
    "IFS",
    "PROMPT_COMMAND",
    "PYTHONSTARTUP",
    "PATH",
  ]

  private static let dangerousEnvPrefixes: [String] = [
    "DYLD_",
    "LD_",
    "BASH_FUNC_",
  ]

  private struct BlockedCommandRule {
    let label: String
    let regex: NSRegularExpression
  }

  private static let blockedCommandRules: [BlockedCommandRule] = {
    let specs: [(String, String)] = [
      (
        "sudo",
        #"(?:^|[;&|]\s*|\$\(\s*|`\s*)(?:(?:/usr/bin/|/bin/)?(?:env|command|builtin|exec|nohup|nice|timeout)\s+(?:[^\n;&|]+\s+)?)?(?:/usr/bin/)?sudo(?:\s|$)"#
      ),
      (
        "su",
        #"(?:^|[;&|]\s*|\$\(\s*|`\s*)(?:(?:/usr/bin/|/bin/)?(?:env|command|builtin|exec|nohup)\s+(?:[^\n;&|]+\s+)?)?(?:/usr/bin/)?su(?:\s|$)"#
      ),
      (
        "doas",
        #"(?:^|[;&|]\s*|\$\(\s*|`\s*)(?:(?:/usr/bin/|/bin/)?(?:env|command|builtin|exec|nohup)\s+(?:[^\n;&|]+\s+)?)?(?:/usr/local/bin/|/opt/homebrew/bin/)?doas(?:\s|$)"#
      ),
      (
        "git push",
        #"\bgit\b(?:\s+-[^\n;|&]+)*\s+push\b"#
      ),
      (
        "git reset --hard",
        #"\bgit\b[^\n;|&]*\breset\b[^\n;|&]*--hard\b"#
      ),
      (
        "git clean -f",
        #"\bgit\b[^\n;|&]*\bclean\b[^\n;|&]*(?:-[a-zA-Z]*f[a-zA-Z]*\b|--force\b)"#
      ),
      (
        "rm -rf /",
        #"\brm\b(?:\s+(?:-[a-zA-Z]+|--[a-z-]+))*\s+/(?:\*|\s|$|[;&|])"#
      ),
      (
        "mkfs",
        #"\bmkfs(?:\.[a-z0-9]+)?\b"#
      ),
      (
        "dd if=",
        #"\bdd\b[^\n;|&]*\bif="#
      ),
      (
        "shutdown",
        #"(?:^|[;&|]\s*|\$\(\s*|`\s*)(?:/sbin/|/usr/sbin/)?shutdown(?:\s|$)"#
      ),
      (
        "reboot",
        #"(?:^|[;&|]\s*|\$\(\s*|`\s*)(?:/sbin/|/usr/sbin/)?reboot(?:\s|$)"#
      ),
      (
        "launchctl unload",
        #"\blaunchctl\s+unload\b"#
      ),
      (
        "security find-generic-password",
        #"\bsecurity\s+find-generic-password\b"#
      ),
      (
        "curl|sh",
        #"\b(?:curl|wget)\b[^\n;]*\|\s*(?:(?:/bin/|/usr/bin/)?(?:ba|z|da|k)?sh)\b"#
      ),
    ]
    return specs.compactMap { label, pattern in
      guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
        return nil
      }
      return BlockedCommandRule(label: label, regex: rx)
    }
  }()

  private static let rmRecursiveForceRegex = try! NSRegularExpression(
    pattern: #"\brm\b[^\n;|&]*(?:-[a-zA-Z]*r[a-zA-Z]*f|-[a-zA-Z]*f[a-zA-Z]*r|(?:-r\b|--recursive\b)[^\n;|&]*(?:-f\b|--force\b)|(?:-f\b|--force\b)[^\n;|&]*(?:-r\b|--recursive\b))[^\n;|&]*\s+/(?:\*|\s|$|[;&|])"#,
    options: [.caseInsensitive]
  )

  /// Checks both opt-in enabled flag and non-empty allowed_roots (strict fail-closed).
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
  }

  /// Delegates to `SafeAttachmentReader.isProtectedSecretPath` and blocks additional cloud/container creds.
  static func isProtectedSecretPath(_ rawPath: String) -> Bool {
    if SafeAttachmentReader.isProtectedSecretPath(rawPath) {
      return true
    }
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
    let segments = normalized.split(separator: "/").map { $0.lowercased() }
    guard !segments.isEmpty else { return false }
    if segments.contains(".gnupg") {
      return true
    }
    if segments.count >= 2 {
      for i in 0..<(segments.count - 1) {
        let pair = (segments[i], segments[i + 1])
        if pair == (".aws", "credentials")
          || pair == (".kube", "config")
          || pair == (".docker", "config.json")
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

  static func validateCommand(_ command: String) throws {
    let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !command.contains("\0") else {
      throw Problem("[INVALID_COMMAND] Command must be non-empty and contain no NUL bytes.")
    }
    let fullRange = NSRange(command.startIndex..<command.endIndex, in: command)
    if rmRecursiveForceRegex.firstMatch(in: command, options: [], range: fullRange) != nil {
      throw Problem("[COMMAND_BLOCKED] command blocked: rm -rf / is blocked by policy.")
    }
    for rule in blockedCommandRules {
      if rule.label == "rm -rf /" {
        // Handled with recursive+force precision above so safe `rm /file` is not over-blocked.
        continue
      }
      if rule.regex.firstMatch(in: command, options: [], range: fullRange) != nil {
        throw Problem("[COMMAND_BLOCKED] command blocked: \(rule.label) is blocked by policy.")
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

  static func sanitizeEnvironment(
    base: [String: String] = ProcessInfo.processInfo.environment,
    defaults: [String: String] = [:],
    overridesJSON: String? = nil
  ) throws -> [String: String] {
    var env: [String: String] = [:]
    for (k, v) in base {
      if k.uppercased() == "PATH" { continue }
      if isDangerousEnvKey(k) { continue }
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
