import CryptoKit
import Darwin
import Foundation

// MARK: - Multi-Key Credential Store, Constant-Time Auth & Per-Key Rate Limiter

enum APIGatewayScope: String, CaseIterable, Codable {
  case chat = "chat"
  case images = "images"
  case videos = "videos"
  case media = "media"
  case jobs = "jobs"
  case localJobs = "local_jobs"
  case jobsAdmin = "jobs:admin"
  case jobsRead = "jobs:read"
  case usageRead = "usage:read"
  case read = "read"

  static let defaultPhase1Scopes: [String] = [
    APIGatewayScope.chat.rawValue,
    APIGatewayScope.jobsRead.rawValue,
    APIGatewayScope.usageRead.rawValue,
  ]

  static let validRawValues: Set<String> = Set(Self.allCases.map(\.rawValue))
}

struct APIKeyRecord: Codable, Equatable {
  var key_id: String
  var label: String
  var salt: String
  var secret_sha256: String
  var scopes: [String]
  var allowed_cidrs: [String]
  var rpm_limit: Int
  var max_concurrent_jobs: Int
  var daily_job_quota: Int
  var daily_media_quota: Int
  var require_callback: Bool? = nil
  var enabled: Bool
  var created_at: Double
  var expires_at: Double?
  var revoked_at: Double?

  func hasScope(_ scope: APIGatewayScope) -> Bool {
    if scopes.contains(scope.rawValue) {
      return true
    }
    switch scope {
    case .images, .videos:
      return scopes.contains(APIGatewayScope.media.rawValue)
    case .jobs, .localJobs:
      return scopes.contains(APIGatewayScope.jobs.rawValue)
        || scopes.contains(APIGatewayScope.localJobs.rawValue)
        || scopes.contains(APIGatewayScope.jobsAdmin.rawValue)
    case .jobsRead:
      return scopes.contains(APIGatewayScope.read.rawValue)
        || scopes.contains(APIGatewayScope.jobs.rawValue)
        || scopes.contains(APIGatewayScope.localJobs.rawValue)
        || scopes.contains(APIGatewayScope.jobsAdmin.rawValue)
    case .usageRead:
      return scopes.contains(APIGatewayScope.read.rawValue)
    default:
      return false
    }
  }

  /// Safe metadata representation without `salt` or `secret_sha256`.
  var publicSummary: [String: Any] {
    var out: [String: Any] = [
      "key_id": key_id,
      "label": label,
      "scopes": scopes,
      "allowed_cidrs": allowed_cidrs,
      "rpm_limit": rpm_limit,
      "max_concurrent_jobs": max_concurrent_jobs,
      "daily_job_quota": daily_job_quota,
      "daily_media_quota": daily_media_quota,
      "require_callback": require_callback ?? false,
      "enabled": enabled,
      "created_at": Int64(created_at),
      "expires_at": expires_at.map { Int64($0) } ?? NSNull(),
      "revoked_at": revoked_at.map { Int64($0) } ?? NSNull(),
    ]
    let iso = ISO8601DateFormatter()
    out["created_at_iso"] = iso.string(from: Date(timeIntervalSince1970: created_at))
    if let exp = expires_at {
      out["expires_at_iso"] = iso.string(from: Date(timeIntervalSince1970: exp))
    }
    if let rev = revoked_at {
      out["revoked_at_iso"] = iso.string(from: Date(timeIntervalSince1970: rev))
    }
    return out
  }
}

struct APIKeyRegistryFile: Codable, Equatable {
  var version: Int = 1
  var keys: [APIKeyRecord] = []
}

struct MintedAPIKey: Equatable {
  let apiKey: String
  let record: APIKeyRecord
}

enum APIKeyAuthFailure: Error, Equatable {
  case invalidAPIKey
  case ipNotAllowed
}

enum APIKeyStore {
  static let defaultAllowedCIDRs: [String] = [
    "127.0.0.1/32",
    "::1/128",
    "100.64.0.0/10",
    "fd7a:115c:a1e0::/48",
  ]
  static let defaultRPMLimit = 20
  static let defaultMaxConcurrentJobs = 3
  static let defaultDailyJobQuota = 200
  static let defaultDailyMediaQuota = 30

  private static let dummySalt = "00000000000000000000000000000000"
  private static let dummyDigest = String(repeating: "0", count: 64)

  static func registryURL(in dataDir: URL) -> URL {
    dataDir.appendingPathComponent("api-keys.json")
  }

  static func validateKeyID(_ raw: String) throws -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard trimmed != "local" else {
      throw Problem("key_id 'local' is reserved for local CLI and stdio MCP jobs.")
    }
    guard
      trimmed.range(
        of: #"^[a-z0-9][a-z0-9-]{1,23}$"#,
        options: .regularExpression
      ) != nil
    else {
      throw Problem(
        "Invalid key_id '\(raw)'. Use 2–24 lowercase letters, digits, or hyphens (no underscores), e.g. k01 or dev-mac."
      )
    }
    return trimmed
  }

  static func parseScopes(_ rawList: [String]?) throws -> [String] {
    guard let rawList, !rawList.isEmpty else {
      return APIGatewayScope.defaultPhase1Scopes
    }
    var ordered: [String] = []
    var seen: Set<String> = []
    for raw in rawList {
      for part in raw.split(separator: ",") {
        let s = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { continue }
        guard APIGatewayScope.validRawValues.contains(s) else {
          throw Problem(
            "Invalid scope '\(s)'. Supported scopes: chat, images, videos, media, jobs, local_jobs, jobs:admin, jobs:read, usage:read, read."
          )
        }
        if seen.insert(s).inserted {
          ordered.append(s)
        }
      }
    }
    guard !ordered.isEmpty else {
      throw Problem("At least one valid scope is required.")
    }
    return ordered
  }

  static func parseCIDRs(_ rawList: [String]?) throws -> [String] {
    guard let rawList, !rawList.isEmpty else {
      return defaultAllowedCIDRs
    }
    var ordered: [String] = []
    var seen: Set<String> = []
    for raw in rawList {
      for part in raw.split(separator: ",") {
        let c = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { continue }
        guard RemoteMCPSecurity.validateCIDR(c) else {
          throw Problem("Invalid CIDR '\(c)'. Example: 127.0.0.1/32 or 100.64.0.0/10.")
        }
        if seen.insert(c).inserted {
          ordered.append(c)
        }
      }
    }
    guard !ordered.isEmpty else {
      throw Problem("At least one valid CIDR is required.")
    }
    return ordered
  }

  static func parseKeyTTLSeconds(_ raw: String) throws -> TimeInterval {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !s.isEmpty else { throw Problem("Invalid TTL: empty.") }
    let multiplier: Double
    let numPart: String
    if s.hasSuffix("d") {
      multiplier = 86400.0
      numPart = String(s.dropLast())
    } else if s.hasSuffix("h") {
      multiplier = 3600.0
      numPart = String(s.dropLast())
    } else if s.hasSuffix("m") {
      multiplier = 60.0
      numPart = String(s.dropLast())
    } else if s.hasSuffix("s") {
      multiplier = 1.0
      numPart = String(s.dropLast())
    } else {
      multiplier = 1.0
      numPart = s
    }
    guard let val = Double(numPart), val > 0 else {
      throw Problem("Invalid TTL '\(raw)'. Use e.g. 30m, 24h, 30d, or 3600.")
    }
    let total = val * multiplier
    guard total >= 1.0 && total <= 3650.0 * 86400.0 else {
      throw Problem("API key TTL must be between 1s and 3650d.")
    }
    return total
  }

  static func computeSecretDigest(salt: String, secret: String) -> String {
    let key = SymmetricKey(data: Data(salt.utf8))
    let mac = HMAC<SHA256>.authenticationCode(for: Data(secret.utf8), using: key)
    return mac.map { String(format: "%02x", $0) }.joined()
  }

  static func loadRegistry(in dataDir: URL) throws -> APIKeyRegistryFile {
    let url = registryURL(in: dataDir)
    guard FileManager.default.fileExists(atPath: url.path) else {
      return APIKeyRegistryFile(version: 1, keys: [])
    }
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(APIKeyRegistryFile.self, from: data)
  }

  static func saveRegistry(_ registry: APIKeyRegistryFile, in dataDir: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(
      at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = registryURL(in: dataDir)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(registry)
    data.append(0x0A)
    try data.write(to: url, options: .atomic)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  private static func generateKeyID(existing: Set<String>) throws -> String {
    for _ in 0..<16 {
      let candidate = "k" + RemoteMCPSecurity.hexString(try RemoteMCPSecurity.randomBytes(4))
      if !existing.contains(candidate) {
        return candidate
      }
    }
    throw Problem("Failed to allocate unique key_id.")
  }

  private static func withRegistryLock<T>(in dataDir: URL, _ body: () throws -> T) throws -> T {
    let fm = FileManager.default
    try fm.createDirectory(
      at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let lockURL = dataDir.appendingPathComponent("api-keys.lock")
    let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else {
      throw Problem("Failed to open API key registry lock (errno=\(errno)).")
    }
    defer {
      _ = flock(fd, LOCK_UN)
      Darwin.close(fd)
    }
    while flock(fd, LOCK_EX) != 0 {
      if errno == EINTR { continue }
      throw Problem("Failed to lock API key registry (errno=\(errno)).")
    }
    return try body()
  }

  static func createKey(
    in dataDir: URL,
    keyID rawKeyID: String? = nil,
    label rawLabel: String? = nil,
    scopes rawScopes: [String]? = nil,
    allowedCIDRs rawCIDRs: [String]? = nil,
    rpmLimit: Int = defaultRPMLimit,
    maxConcurrentJobs: Int = defaultMaxConcurrentJobs,
    dailyJobQuota: Int = defaultDailyJobQuota,
    dailyMediaQuota: Int = defaultDailyMediaQuota,
    requireCallback: Bool? = nil,
    expiresAt: Double? = nil,
    nowTS: Double = Date().timeIntervalSince1970
  ) throws -> MintedAPIKey {
    guard (1...10_000).contains(rpmLimit) else {
      throw Problem("rpm_limit must be between 1 and 10000.")
    }
    guard (1...Preferences.maxRunningRange.upperBound).contains(maxConcurrentJobs) else {
      throw Problem(
        "max_concurrent_jobs must be between 1 and \(Preferences.maxRunningRange.upperBound)."
      )
    }
    guard (1...100_000).contains(dailyJobQuota) else {
      throw Problem("daily_job_quota must be between 1 and 100000.")
    }
    guard (0...100_000).contains(dailyMediaQuota) else {
      throw Problem("daily_media_quota must be between 0 and 100000.")
    }
    if let expiresAt, expiresAt <= nowTS {
      throw Problem("expires_at must be in the future.")
    }

    let scopes = try parseScopes(rawScopes)
    let cidrs = try parseCIDRs(rawCIDRs)
    return try withRegistryLock(in: dataDir) {
      var registry = try loadRegistry(in: dataDir)
      let existingIDs = Set(registry.keys.map(\.key_id))

      let keyID: String
      if let rawKeyID, !rawKeyID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        let validated = try validateKeyID(rawKeyID)
        guard !existingIDs.contains(validated) else {
          throw Problem("API key '\(validated)' already exists.")
        }
        keyID = validated
      } else {
        keyID = try generateKeyID(existing: existingIDs)
      }

      let cleanedLabel =
        (rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
          $0.isEmpty ? nil : String($0.prefix(80))
        } ?? keyID

      let secretBytes = try RemoteMCPSecurity.randomBytes(32)
      let secretPart = RemoteMCPSecurity.base64URLEncode(secretBytes)
      let salt = RemoteMCPSecurity.hexString(try RemoteMCPSecurity.randomBytes(16))
      let digest = computeSecretDigest(salt: salt, secret: secretPart)

      let record = APIKeyRecord(
        key_id: keyID,
        label: cleanedLabel,
        salt: salt,
        secret_sha256: digest,
        scopes: scopes,
        allowed_cidrs: cidrs,
        rpm_limit: rpmLimit,
        max_concurrent_jobs: maxConcurrentJobs,
        daily_job_quota: dailyJobQuota,
        daily_media_quota: dailyMediaQuota,
        require_callback: requireCallback,
        enabled: true,
        created_at: nowTS,
        expires_at: expiresAt,
        revoked_at: nil
      )
      registry.keys.append(record)
      try saveRegistry(registry, in: dataDir)

      let fullKey = "gw_sk_\(keyID)_\(secretPart)"
      return MintedAPIKey(apiKey: fullKey, record: record)
    }
  }

  static func listKeys(in dataDir: URL) throws -> [APIKeyRecord] {
    try loadRegistry(in: dataDir).keys
  }

  static func revokeKey(
    keyID rawKeyID: String,
    in dataDir: URL,
    nowTS: Double = Date().timeIntervalSince1970
  ) throws -> APIKeyRecord {
    let keyID = try validateKeyID(rawKeyID)
    return try withRegistryLock(in: dataDir) {
      var registry = try loadRegistry(in: dataDir)
      guard let idx = registry.keys.firstIndex(where: { $0.key_id == keyID }) else {
        throw Problem("Unknown key_id '\(keyID)'.")
      }
      registry.keys[idx].enabled = false
      if registry.keys[idx].revoked_at == nil {
        registry.keys[idx].revoked_at = nowTS
      }
      try saveRegistry(registry, in: dataDir)
      return registry.keys[idx]
    }
  }

  static func parseToken(_ token: String) -> (keyID: String, secret: String)? {
    guard token.hasPrefix("gw_sk_"), token.count <= 512 else { return nil }
    let rest = token.dropFirst(6)
    guard let sep = rest.firstIndex(of: "_") else { return nil }
    let keyID = String(rest[..<sep])
    let secret = String(rest[rest.index(after: sep)...])
    guard
      keyID != "local",
      keyID.range(of: #"^[a-z0-9][a-z0-9-]{1,23}$"#, options: .regularExpression) != nil,
      secret.count >= 16,
      secret.count <= 128,
      secret.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    else {
      return nil
    }
    return (keyID, secret)
  }

  static func authenticate(
    bearerToken: String,
    registry: APIKeyRegistryFile,
    clientIP: String,
    nowTS: Double = Date().timeIntervalSince1970
  ) -> Result<APIKeyRecord, APIKeyAuthFailure> {
    guard let parsed = parseToken(bearerToken) else {
      _ = RemoteMCPSecurity.constantTimeEqual(
        computeSecretDigest(salt: dummySalt, secret: "invalid"), dummyDigest)
      return .failure(.invalidAPIKey)
    }
    guard let record = registry.keys.first(where: { $0.key_id == parsed.keyID }) else {
      let dummy = computeSecretDigest(salt: dummySalt, secret: parsed.secret)
      _ = RemoteMCPSecurity.constantTimeEqual(dummy, dummyDigest)
      return .failure(.invalidAPIKey)
    }

    let computed = computeSecretDigest(salt: record.salt, secret: parsed.secret)
    let digestMatches = RemoteMCPSecurity.constantTimeEqual(computed, record.secret_sha256)
    guard digestMatches, record.enabled, record.revoked_at == nil else {
      return .failure(.invalidAPIKey)
    }
    if let exp = record.expires_at, nowTS > exp {
      return .failure(.invalidAPIKey)
    }
    if !record.allowed_cidrs.isEmpty {
      let matched = record.allowed_cidrs.contains {
        RemoteMCPSecurity.ipMatchesCIDR(clientIP, cidr: $0)
      }
      if !matched {
        return .failure(.ipNotAllowed)
      }
    }
    return .success(record)
  }
}

/// Thread-safe per-Key sliding-window Request-Per-Minute limiter.
final class APIKeyRateLimiter {
  private let lock = NSLock()
  private let windowSeconds: TimeInterval
  private var hitsByKey: [String: [Double]] = [:]

  init(windowSeconds: TimeInterval = 60.0) {
    self.windowSeconds = max(1.0, windowSeconds)
  }

  func checkAndConsume(
    keyID: String,
    rpmLimit: Int,
    now: Double = ProcessInfo.processInfo.systemUptime
  ) -> (allowed: Bool, retryAfterSeconds: Int, remaining: Int) {
    guard rpmLimit > 0 else {
      return (true, 0, Int.max)
    }
    lock.lock()
    defer { lock.unlock() }
    let cutoff = now - windowSeconds
    var recent = (hitsByKey[keyID] ?? []).filter { $0 > cutoff }
    if recent.count >= rpmLimit {
      hitsByKey[keyID] = recent
      let oldest = recent.first ?? now
      let retry = max(1, Int(ceil(windowSeconds - (now - oldest))))
      return (false, retry, 0)
    }
    recent.append(now)
    hitsByKey[keyID] = recent
    return (true, 0, max(0, rpmLimit - recent.count))
  }
}
