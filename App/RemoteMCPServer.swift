import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - Constant-Time Helpers, Base64URL & CIDR Matching

enum RemoteMCPSecurity {
  static func randomBytes(_ count: Int) throws -> Data {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes { ptr -> OSStatus in
      guard let base = ptr.baseAddress else { return errSecParam }
      return SecRandomCopyBytes(kSecRandomDefault, count, base)
    }
    guard status == errSecSuccess else { throw Problem("csprng_failed") }
    return data
  }

  static func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  static func base64URLDecode(_ raw: String) -> Data? {
    var s = raw
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let rem = s.count % 4
    if rem == 1 { return nil }
    if rem > 0 { s += String(repeating: "=", count: 4 - rem) }
    return Data(base64Encoded: s)
  }

  static func hexString(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }

  static func sha256Hex(_ text: String) -> String {
    let digest = SHA256.hash(data: Data(text.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    constantTimeEqual(Data(a.utf8), Data(b.utf8))
  }

  static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for (x, y) in zip(a, b) { diff |= x ^ y }
    return diff == 0
  }

  static func normalizeIP(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.lowercased().hasPrefix("::ffff:") {
      let v4 = String(trimmed.dropFirst(7))
      var addr4 = in_addr()
      if inet_pton(AF_INET, v4, &addr4) == 1 { return v4 }
    }
    return trimmed
  }

  static func isLoopbackIP(_ raw: String) -> Bool {
    let ip = normalizeIP(raw)
    return ip == "127.0.0.1" || ip == "::1"
  }

  static func parseIPBytes(_ raw: String) -> [UInt8]? {
    let ip = normalizeIP(raw)
    var addr4 = in_addr()
    if inet_pton(AF_INET, ip, &addr4) == 1 {
      return withUnsafeBytes(of: &addr4) { Array($0) }
    }
    var addr6 = in6_addr()
    if inet_pton(AF_INET6, ip, &addr6) == 1 {
      return withUnsafeBytes(of: &addr6) { Array($0) }
    }
    return nil
  }

  static func validateCIDR(_ cidr: String) -> Bool {
    let parts = cidr.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2,
      let netBytes = parseIPBytes(String(parts[0])),
      let prefix = Int(parts[1]),
      prefix >= 0, prefix <= netBytes.count * 8
    else { return false }
    return true
  }

  static func ipMatchesCIDR(_ ip: String, cidr: String) -> Bool {
    let parts = cidr.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2,
      let ipBytes = parseIPBytes(ip),
      let netBytes = parseIPBytes(String(parts[0])),
      ipBytes.count == netBytes.count,
      let prefix = Int(parts[1]),
      prefix >= 0, prefix <= ipBytes.count * 8
    else { return false }

    let fullBytes = prefix / 8
    let remBits = prefix % 8
    for i in 0..<fullBytes {
      if ipBytes[i] != netBytes[i] { return false }
    }
    if remBits > 0 {
      let mask: UInt8 = UInt8(0xFF) << UInt8(8 - remBits)
      if (ipBytes[fullBytes] & mask) != (netBytes[fullBytes] & mask) { return false }
    }
    return true
  }

  static func parseDurationSeconds(_ raw: String) throws -> Int {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !s.isEmpty else { throw Problem("Invalid duration: empty") }
    let multiplier: Int
    let numberPart: String
    if s.hasSuffix("h") {
      multiplier = 3600
      numberPart = String(s.dropLast())
    } else if s.hasSuffix("m") {
      multiplier = 60
      numberPart = String(s.dropLast())
    } else if s.hasSuffix("s") {
      multiplier = 1
      numberPart = String(s.dropLast())
    } else {
      multiplier = 1
      numberPart = s
    }
    guard let value = Int(numberPart), value > 0 else {
      throw Problem("Invalid duration '\(raw)'. Use e.g. 30m, 2h, or 1800.")
    }
    let total = value * multiplier
    guard (60...86400).contains(total) else {
      throw Problem("Token TTL must be between 60s (1m) and 86400s (24h).")
    }
    return total
  }
}

// MARK: - Persistent 0600 Remote Config & Stateless HMAC-SHA256 Tokens

struct RemoteMCPConfig: Codable, Equatable {
  var path_secret: String
  var master_key: String
  var revoked_jtis: [String]
  var created_at: Double
}

enum RemoteTokenScope: String, Codable, Equatable {
  case full
  case readonly
}

struct VerifiedRemoteCredential: Equatable {
  let scope: RemoteTokenScope
  let tokenFingerprint: String
  let jti: String?
  let isMasterKey: Bool
}

struct MintedRemoteToken: Equatable {
  let token: String
  let jti: String
  let scope: RemoteTokenScope
  let expiresAt: Int64
  let cidr: String?
}

private struct RemoteTokenPayload: Codable {
  let jti: String
  let iat: Int64
  let exp: Int64
  let scope: String
  let cidr: String?
}

enum RemoteMCPConfigStore {
  static func configURL(in dataDir: URL) -> URL {
    dataDir.appendingPathComponent("remote-mcp.json")
  }

  static func load(in dataDir: URL) throws -> RemoteMCPConfig {
    let url = configURL(in: dataDir)
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw Problem(
        "Remote MCP not initialized. Run `GeminiWorker mcp-http init` first.")
    }
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(RemoteMCPConfig.self, from: data)
  }

  static func loadOrInit(in dataDir: URL, rotate: Bool = false) throws -> (
    config: RemoteMCPConfig, created: Bool
  ) {
    let url = configURL(in: dataDir)
    let fm = FileManager.default
    if !rotate, fm.fileExists(atPath: url.path) {
      return (try load(in: dataDir), false)
    }
    try fm.createDirectory(
      at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let pathSecret = RemoteMCPSecurity.base64URLEncode(try RemoteMCPSecurity.randomBytes(24))
    let masterKey = "gwk_" + RemoteMCPSecurity.hexString(try RemoteMCPSecurity.randomBytes(32))
    let cfg = RemoteMCPConfig(
      path_secret: pathSecret,
      master_key: masterKey,
      revoked_jtis: [],
      created_at: Date().timeIntervalSince1970
    )
    try save(cfg, in: dataDir)
    return (cfg, true)
  }

  static func save(_ config: RemoteMCPConfig, in dataDir: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(
      at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = configURL(in: dataDir)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(config)
    data.append(0x0A)
    try data.write(to: url, options: .atomic)
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  static func revoke(jti rawJTI: String, in dataDir: URL) throws -> RemoteMCPConfig {
    let jti = rawJTI.trimmingCharacters(in: .whitespacesAndNewlines)
    guard jti.range(of: #"^[a-fA-F0-9_-]{6,64}$"#, options: .regularExpression) != nil else {
      throw Problem("Invalid jti format.")
    }
    var cfg = try load(in: dataDir)
    if !cfg.revoked_jtis.contains(jti) {
      cfg.revoked_jtis.append(jti)
      if cfg.revoked_jtis.count > 2048 {
        cfg.revoked_jtis = Array(cfg.revoked_jtis.suffix(2048))
      }
      try save(cfg, in: dataDir)
    }
    return cfg
  }
}

enum RemoteMCPAuth {
  static func mintToken(
    config: RemoteMCPConfig,
    ttlSeconds: Int = 1800,
    scope: RemoteTokenScope = .full,
    cidr: String? = nil,
    nowTS: Int64 = Int64(Date().timeIntervalSince1970)
  ) throws -> MintedRemoteToken {
    guard (60...86400).contains(ttlSeconds) else {
      throw Problem("Token TTL must be between 60 and 86400 seconds.")
    }
    if let cidr {
      guard RemoteMCPSecurity.validateCIDR(cidr) else {
        throw Problem("Invalid CIDR '\(cidr)'. Example: 100.64.0.0/10 or 127.0.0.1/32.")
      }
    }
    let jti = RemoteMCPSecurity.hexString(try RemoteMCPSecurity.randomBytes(8))
    let payload = RemoteTokenPayload(
      jti: jti,
      iat: nowTS,
      exp: nowTS + Int64(ttlSeconds),
      scope: scope.rawValue,
      cidr: cidr
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let payloadB64 = RemoteMCPSecurity.base64URLEncode(try encoder.encode(payload))
    let key = SymmetricKey(data: Data(config.master_key.utf8))
    let mac = HMAC<SHA256>.authenticationCode(for: Data(payloadB64.utf8), using: key)
    let sigB64 = RemoteMCPSecurity.base64URLEncode(Data(mac))
    return MintedRemoteToken(
      token: "gwt1.\(payloadB64).\(sigB64)",
      jti: jti,
      scope: scope,
      expiresAt: payload.exp,
      cidr: cidr
    )
  }

  static func verify(
    token: String,
    config: RemoteMCPConfig,
    clientIP: String,
    viaQuery: Bool,
    nowTS: Int64 = Int64(Date().timeIntervalSince1970)
  ) -> VerifiedRemoteCredential? {
    guard !token.isEmpty, token.count <= 2048 else { return nil }

    // Master key is ONLY valid in Authorization: Bearer header, NEVER on query strings.
    if token.hasPrefix("gwk_") {
      guard !viaQuery else { return nil }
      guard RemoteMCPSecurity.constantTimeEqual(token, config.master_key) else { return nil }
      return VerifiedRemoteCredential(
        scope: .full,
        tokenFingerprint: RemoteMCPSecurity.sha256Hex(token),
        jti: nil,
        isMasterKey: true
      )
    }

    guard token.hasPrefix("gwt1.") else { return nil }
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    let payloadB64 = String(parts[1])
    let sigB64 = String(parts[2])
    guard let sigBytes = RemoteMCPSecurity.base64URLDecode(sigB64),
      let payloadBytes = RemoteMCPSecurity.base64URLDecode(payloadB64)
    else { return nil }

    let key = SymmetricKey(data: Data(config.master_key.utf8))
    let expectedMAC = Data(HMAC<SHA256>.authenticationCode(for: Data(payloadB64.utf8), using: key))
    guard RemoteMCPSecurity.constantTimeEqual(sigBytes, expectedMAC) else { return nil }

    guard let payload = try? JSONDecoder().decode(RemoteTokenPayload.self, from: payloadBytes),
      let scope = RemoteTokenScope(rawValue: payload.scope)
    else { return nil }

    guard nowTS <= payload.exp, payload.iat <= nowTS + 60 else { return nil }
    guard !config.revoked_jtis.contains(payload.jti) else { return nil }
    if let cidr = payload.cidr, !cidr.isEmpty {
      guard RemoteMCPSecurity.ipMatchesCIDR(clientIP, cidr: cidr) else { return nil }
    }
    return VerifiedRemoteCredential(
      scope: scope,
      tokenFingerprint: RemoteMCPSecurity.sha256Hex(token),
      jti: payload.jti,
      isMasterKey: false
    )
  }
}

// MARK: - Sliding-Window Fail2Ban

final class IPFail2Ban {
  static let defaultMaxEntries = 4096

  private let lock = NSLock()
  private let windowSeconds: TimeInterval
  private let maxFailures: Int
  private let banSeconds: TimeInterval
  private let maxEntries: Int
  private var failures: [String: [Double]] = [:]
  private var bannedUntil: [String: Double] = [:]
  private var opsSincePrune: Int = 0

  init(
    windowSeconds: TimeInterval = 300,
    maxFailures: Int = 5,
    banSeconds: TimeInterval = 900,
    maxEntries: Int = IPFail2Ban.defaultMaxEntries
  ) {
    self.windowSeconds = windowSeconds
    self.maxFailures = maxFailures
    self.banSeconds = banSeconds
    self.maxEntries = max(16, maxEntries)
  }

  var trackedEntryCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return failures.count + bannedUntil.count
  }

  private func pruneLocked(now: Double) {
    opsSincePrune = 0
    if !bannedUntil.isEmpty {
      bannedUntil = bannedUntil.filter { now < $0.value }
    }
    if !failures.isEmpty {
      var prunedFailures: [String: [Double]] = [:]
      prunedFailures.reserveCapacity(failures.count)
      for (ip, stamps) in failures {
        let recent = stamps.filter { now - $0 <= windowSeconds }
        if !recent.isEmpty {
          prunedFailures[ip] = recent
        }
      }
      failures = prunedFailures
    }
    if failures.count > maxEntries {
      let overflow = failures.count - maxEntries
      let victims = failures
        .sorted { ($0.value.last ?? 0) < ($1.value.last ?? 0) }
        .prefix(overflow)
        .map(\.key)
      for key in victims {
        failures.removeValue(forKey: key)
      }
    }
    if bannedUntil.count > maxEntries {
      let overflow = bannedUntil.count - maxEntries
      let victims = bannedUntil
        .sorted { $0.value < $1.value }
        .prefix(overflow)
        .map(\.key)
      for key in victims {
        bannedUntil.removeValue(forKey: key)
      }
    }
  }

  func isBanned(_ ip: String, now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    opsSincePrune += 1
    if opsSincePrune >= 64 || failures.count + bannedUntil.count > maxEntries {
      pruneLocked(now: now)
    }
    guard let until = bannedUntil[ip] else { return false }
    if now >= until {
      bannedUntil.removeValue(forKey: ip)
      return false
    }
    return true
  }

  @discardableResult
  func recordFailure(_ ip: String, now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    opsSincePrune += 1
    if opsSincePrune >= 64 || failures.count >= maxEntries || bannedUntil.count >= maxEntries {
      pruneLocked(now: now)
    }
    var list = (failures[ip] ?? []).filter { now - $0 <= windowSeconds }
    list.append(now)
    failures[ip] = list
    let banned: Bool
    if list.count >= maxFailures {
      bannedUntil[ip] = now + banSeconds
      failures.removeValue(forKey: ip)
      banned = true
    } else {
      banned = false
    }
    if failures.count > maxEntries || bannedUntil.count > maxEntries {
      pruneLocked(now: now)
    }
    return banned
  }
}

// MARK: - Hardened Opt-In Streamable HTTP MCP Server (Zero Third-Party Dependencies)

struct RemoteMCPServerOptions {
  var host: String = "127.0.0.1"
  var port: UInt16 = 18488
  var allowRemoteBind: Bool = false
  var allowQueryToken: Bool = false
  var allowedOrigins: Set<String> = []
  var idleTimeoutSeconds: TimeInterval = 3600
  var maxBodyBytes: Int = 512 * 1024
  var maxSessions: Int = 64
  var maxConcurrentRequests: Int = 16
  var readTimeoutSeconds: Int = 15
}

final class RemoteMCPHTTPServer {
  private struct SessionRecord {
    let tokenFingerprint: String
    var lastUsed: Double
  }

  private let client: WorkerClient
  private let mcp: MCPServer
  private let options: RemoteMCPServerOptions
  private let fail2ban = IPFail2Ban()
  private let stateLock = NSLock()
  private let concurrencyGate: DispatchSemaphore
  private var sessions: [String: SessionRecord] = [:]
  private var cachedConfig: RemoteMCPConfig
  private var cachedConfigMTime: Date?
  private var lastActivityMono: Double = ProcessInfo.processInfo.systemUptime
  private var listenFD: Int32 = -1
  private var stopped = false
  private var boundPortValue: UInt16 = 0
  private let workQueue = DispatchQueue(
    label: "GeminiWorker.remote-mcp", qos: .userInitiated, attributes: .concurrent)

  var boundPort: UInt16 {
    stateLock.lock()
    defer { stateLock.unlock() }
    return boundPortValue
  }

  var pathSecret: String {
    stateLock.lock()
    defer { stateLock.unlock() }
    return cachedConfig.path_secret
  }

  init(client: WorkerClient, options: RemoteMCPServerOptions = RemoteMCPServerOptions()) throws {
    if !RemoteMCPSecurity.isLoopbackIP(options.host) && !options.allowRemoteBind {
      throw Problem(
        "Refusing non-loopback bind '\(options.host)'. Bind 127.0.0.1 with Tailscale serve/funnel, or pass --allow-remote-bind."
      )
    }
    let loaded = try RemoteMCPConfigStore.loadOrInit(in: client.dataDir)
    self.client = client
    self.mcp = MCPServer(client: client, allowLocalExport: false)
    self.options = options
    self.cachedConfig = loaded.config
    self.concurrencyGate = DispatchSemaphore(value: max(1, options.maxConcurrentRequests))
    let cfgURL = RemoteMCPConfigStore.configURL(in: client.dataDir)
    self.cachedConfigMTime =
      (try? FileManager.default.attributesOfItem(atPath: cfgURL.path)[.modificationDate]) as? Date
  }

  func start() throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Problem("Failed to create TCP socket (errno=\(errno))") }

    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = options.port.bigEndian
    let bindHost = options.host == "localhost" ? "127.0.0.1" : options.host
    guard inet_pton(AF_INET, bindHost, &addr.sin_addr) == 1 else {
      close(fd)
      throw Problem("Invalid IPv4 host address: \(options.host)")
    }

    let bindRC = withUnsafePointer(to: &addr) { ptr -> Int32 in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindRC == 0 else {
      let err = errno
      close(fd)
      throw Problem("Failed to bind \(bindHost):\(options.port) (errno=\(err))")
    }
    guard Darwin.listen(fd, 64) == 0 else {
      let err = errno
      close(fd)
      throw Problem("Failed to listen on socket (errno=\(err))")
    }

    var boundAddr = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameRC = withUnsafeMutablePointer(to: &boundAddr) { ptr -> Int32 in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(fd, $0, &boundLen)
      }
    }
    let resolvedPort = nameRC == 0 ? UInt16(bigEndian: boundAddr.sin_port) : options.port

    stateLock.lock()
    self.listenFD = fd
    self.boundPortValue = resolvedPort
    self.stopped = false
    self.lastActivityMono = ProcessInfo.processInfo.systemUptime
    stateLock.unlock()

    // Idle auto-shutdown watchdog (Layer 8)
    if options.idleTimeoutSeconds > 0 {
      let checkInterval = min(5.0, max(0.1, options.idleTimeoutSeconds / 4.0))
      workQueue.async { [weak self] in
        while let self {
          Thread.sleep(forTimeInterval: checkInterval)
          let shouldStop: Bool = {
            self.stateLock.lock()
            defer { self.stateLock.unlock() }
            if self.stopped { return false }
            return ProcessInfo.processInfo.systemUptime - self.lastActivityMono
              >= self.options.idleTimeoutSeconds
          }()
          if self.isStopped { break }
          if shouldStop {
            self.auditLog("idle_shutdown timeout_s=\(Int(self.options.idleTimeoutSeconds))")
            self.stop()
            break
          }
        }
      }
    }
  }

  private var isStopped: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return stopped
  }

  func stop() {
    stateLock.lock()
    if stopped {
      stateLock.unlock()
      return
    }
    stopped = true
    let fd = listenFD
    listenFD = -1
    stateLock.unlock()
    if fd >= 0 {
      _ = Darwin.shutdown(fd, SHUT_RDWR)
      close(fd)
    }
  }

  /// Blocking accept loop; returns when `stop()` is called or idle watchdog fires.
  func serveLoop() {
    while true {
      stateLock.lock()
      let fd = listenFD
      let isDone = stopped
      stateLock.unlock()
      if isDone || fd < 0 { break }

      var clientAddr = sockaddr_in()
      var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
      let connFD = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.accept(fd, $0, &clientLen)
        }
      }
      if connFD < 0 {
        if isStopped || errno == EBADF || errno == EINVAL { break }
        continue
      }
      var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      let peerIP: String
      if inet_ntop(AF_INET, &clientAddr.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
        peerIP = String(cString: ipBuf)
      } else {
        peerIP = "0.0.0.0"
      }

      workQueue.async { [weak self] in
        self?.handleConnection(fd: connFD, peerIP: peerIP)
      }
    }
  }

  private func currentConfig() -> RemoteMCPConfig {
    let url = RemoteMCPConfigStore.configURL(in: client.dataDir)
    stateLock.lock()
    defer { stateLock.unlock() }
    if let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate])
      as? Date,
      mtime != cachedConfigMTime,
      let data = try? Data(contentsOf: url),
      let fresh = try? JSONDecoder().decode(RemoteMCPConfig.self, from: data)
    {
      cachedConfig = fresh
      cachedConfigMTime = mtime
    }
    return cachedConfig
  }

  private func touchActivity() {
    stateLock.lock()
    lastActivityMono = ProcessInfo.processInfo.systemUptime
    stateLock.unlock()
  }

  private func auditLog(_ line: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    let entry = "[\(stamp)] \(line)\n"
    let logURL = client.dataDir.appendingPathComponent("remote-mcp.log")
    guard let data = entry.data(using: .utf8) else { return }
    let fm = FileManager.default
    if fm.fileExists(atPath: logURL.path) {
      if let handle = try? FileHandle(forWritingTo: logURL) {
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(data)
      }
    } else {
      try? data.write(to: logURL, options: .atomic)
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
    }
  }

  private struct ParsedHTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
  }

  private enum HTTPReadError: Error {
    case badRequest
    case payloadTooLarge
    case timeout
  }

  private func readHTTPRequest(fd: Int32) throws -> ParsedHTTPRequest {
    var tv = timeval(tv_sec: options.readTimeoutSeconds, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    let maxHeaderBytes = 16 * 1024
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
    var headerRange: Range<Data.Index>? = nil

    while headerRange == nil {
      let n = Darwin.read(fd, &chunk, chunk.count)
      if n < 0 {
        if errno == EAGAIN || errno == EWOULDBLOCK { throw HTTPReadError.timeout }
        throw HTTPReadError.badRequest
      }
      if n == 0 { throw HTTPReadError.badRequest }
      buffer.append(contentsOf: chunk[0..<n])
      headerRange = buffer.range(of: delimiter)
      if headerRange == nil && buffer.count > maxHeaderBytes {
        throw HTTPReadError.badRequest
      }
    }

    guard let sep = headerRange else { throw HTTPReadError.badRequest }
    let headerData = buffer[..<sep.lowerBound]
    guard let headerStr = String(data: headerData, encoding: .utf8) else {
      throw HTTPReadError.badRequest
    }
    let lines = headerStr.components(separatedBy: "\r\n")
    guard let reqLine = lines.first else { throw HTTPReadError.badRequest }
    let reqParts = reqLine.split(separator: " ")
    guard reqParts.count == 3 else { throw HTTPReadError.badRequest }
    let method = String(reqParts[0]).uppercased()
    let target = String(reqParts[1])

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      if k == "x-forwarded-for", let existing = headers[k], !existing.isEmpty {
        headers[k] = "\(existing), \(v)"
      } else {
        headers[k] = v
      }
    }

    var contentLength = 0
    if let rawLen = headers["content-length"] {
      guard let parsed = Int(rawLen), parsed >= 0 else { throw HTTPReadError.badRequest }
      if parsed > options.maxBodyBytes { throw HTTPReadError.payloadTooLarge }
      contentLength = parsed
    }

    var body = Data(buffer[sep.upperBound...])
    if body.count > options.maxBodyBytes { throw HTTPReadError.payloadTooLarge }
    while body.count < contentLength {
      let toRead = min(chunk.count, contentLength - body.count)
      let n = Darwin.read(fd, &chunk, toRead)
      if n < 0 {
        if errno == EAGAIN || errno == EWOULDBLOCK { throw HTTPReadError.timeout }
        throw HTTPReadError.badRequest
      }
      if n == 0 { throw HTTPReadError.badRequest }
      body.append(contentsOf: chunk[0..<n])
      if body.count > options.maxBodyBytes { throw HTTPReadError.payloadTooLarge }
    }
    if body.count > contentLength {
      body = body.prefix(contentLength)
    }

    let targetParts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
    let rawPath = String(targetParts[0])
    var query: [String: String] = [:]
    if targetParts.count == 2 {
      for pair in targetParts[1].split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
        let v =
          kv.count == 2 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
        query[k] = v
      }
    }

    return ParsedHTTPRequest(
      method: method, path: rawPath, query: query, headers: headers, body: body)
  }

  private func writeHTTPResponse(
    fd: Int32,
    status: Int,
    reason: String,
    headers: [(String, String)] = [],
    body: Data = Data()
  ) {
    var head = "HTTP/1.1 \(status) \(reason)\r\n"
    head += "Content-Length: \(body.count)\r\n"
    head += "Connection: close\r\n"
    head += "Cache-Control: no-store\r\n"
    for (k, v) in headers {
      head += "\(k): \(v)\r\n"
    }
    head += "\r\n"
    var payload = Data(head.utf8)
    payload.append(body)
    payload.withUnsafeBytes { ptr in
      guard let base = ptr.baseAddress else { return }
      var sent = 0
      while sent < payload.count {
        let n = Darwin.write(fd, base.advanced(by: sent), payload.count - sent)
        if n <= 0 { break }
        sent += n
      }
    }
  }

  private func writeJSONResponse(
    fd: Int32,
    status: Int,
    reason: String,
    object: [String: Any],
    extraHeaders: [(String, String)] = []
  ) {
    let data =
      (try? JSONSerialization.data(
        withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    var headers = [("Content-Type", "application/json; charset=utf-8")]
    headers.append(contentsOf: extraHeaders)
    writeHTTPResponse(fd: fd, status: status, reason: reason, headers: headers, body: data)
  }

  private func resolveClientIP(peerIP: String, headers: [String: String]) -> String {
    if RemoteMCPSecurity.isLoopbackIP(peerIP),
      let xff = headers["x-forwarded-for"]
    {
      let parts = xff.split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      if let rightmost = parts.last {
        let candidate = RemoteMCPSecurity.normalizeIP(rightmost)
        if RemoteMCPSecurity.parseIPBytes(candidate) != nil {
          return candidate
        }
      }
    }
    return RemoteMCPSecurity.normalizeIP(peerIP)
  }

  private func handleConnection(fd: Int32, peerIP: String) {
    defer { close(fd) }
    let req: ParsedHTTPRequest
    do {
      req = try readHTTPRequest(fd: fd)
    } catch HTTPReadError.payloadTooLarge {
      writeHTTPResponse(fd: fd, status: 413, reason: "Payload Too Large")
      return
    } catch HTTPReadError.timeout {
      writeHTTPResponse(fd: fd, status: 408, reason: "Request Timeout")
      return
    } catch {
      writeHTTPResponse(fd: fd, status: 400, reason: "Bad Request")
      return
    }

    let clientIP = resolveClientIP(peerIP: peerIP, headers: req.headers)

    // Layer 4: Fail2Ban check
    if fail2ban.isBanned(clientIP) {
      auditLog("blocked_ban ip=\(clientIP) method=\(req.method)")
      writeHTTPResponse(fd: fd, status: 404, reason: "Not Found")
      return
    }

    // Layer 5: Strict Host & Origin validation
    if let host = req.headers["host"] {
      if host.isEmpty
        || host.unicodeScalars.contains(where: {
          CharacterSet.whitespacesAndNewlines.contains($0)
            || CharacterSet.controlCharacters.contains($0)
        })
      {
        writeHTTPResponse(fd: fd, status: 400, reason: "Bad Request")
        return
      }
    }
    if let origin = req.headers["origin"], !origin.isEmpty {
      guard options.allowedOrigins.contains(origin) else {
        auditLog("blocked_origin ip=\(clientIP) origin=\(origin)")
        writeHTTPResponse(fd: fd, status: 403, reason: "Forbidden")
        return
      }
    }

    // Layer 1: 192-bit hidden path prefix (silent empty 404 on mismatch, zero Server header)
    let cfg = currentConfig()
    let expectedPath = "/\(cfg.path_secret)/mcp"
    guard RemoteMCPSecurity.constantTimeEqual(req.path, expectedPath) else {
      let banned = fail2ban.recordFailure(clientIP)
      auditLog("bad_path ip=\(clientIP) banned=\(banned)")
      writeHTTPResponse(fd: fd, status: 404, reason: "Not Found")
      return
    }

    // Layer 2 & 3: Token auth (Authorization: Bearer preferred; optional query token ONLY for gwt1.)
    var token: String? = nil
    var viaQuery = false
    if let auth = req.headers["authorization"] {
      let trimmed = auth.trimmingCharacters(in: .whitespaces)
      if trimmed.lowercased().hasPrefix("bearer ") {
        token = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
      }
    }
    if token == nil, options.allowQueryToken, let qt = req.query["token"], !qt.isEmpty {
      token = qt
      viaQuery = true
    }

    guard let rawToken = token,
      let cred = RemoteMCPAuth.verify(
        token: rawToken, config: cfg, clientIP: clientIP, viaQuery: viaQuery)
    else {
      let banned = fail2ban.recordFailure(clientIP)
      auditLog("auth_failed ip=\(clientIP) via_query=\(viaQuery) banned=\(banned)")
      writeHTTPResponse(
        fd: fd,
        status: 401,
        reason: "Unauthorized",
        headers: [("WWW-Authenticate", "Bearer realm=\"gemini-worker\"")]
      )
      return
    }

    touchActivity()

    // Layer 7: Session lifecycle & token-fingerprint binding
    if req.method == "DELETE" {
      guard let sid = req.headers["mcp-session-id"], !sid.isEmpty else {
        writeHTTPResponse(fd: fd, status: 400, reason: "Bad Request")
        return
      }
      stateLock.lock()
      if let rec = sessions[sid] {
        guard RemoteMCPSecurity.constantTimeEqual(rec.tokenFingerprint, cred.tokenFingerprint)
        else {
          stateLock.unlock()
          writeHTTPResponse(fd: fd, status: 403, reason: "Forbidden")
          return
        }
        sessions.removeValue(forKey: sid)
        stateLock.unlock()
        auditLog("session_deleted ip=\(clientIP) scope=\(cred.scope.rawValue)")
        writeHTTPResponse(fd: fd, status: 204, reason: "No Content")
        return
      }
      stateLock.unlock()
      writeHTTPResponse(fd: fd, status: 404, reason: "Not Found")
      return
    }

    if req.method != "POST" {
      writeHTTPResponse(
        fd: fd, status: 405, reason: "Method Not Allowed", headers: [("Allow", "POST, DELETE")])
      return
    }

    guard let msg = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] else {
      writeJSONResponse(
        fd: fd,
        status: 400,
        reason: "Bad Request",
        object: [
          "jsonrpc": "2.0",
          "id": NSNull(),
          "error": ["code": -32700, "message": "Parse error"],
        ]
      )
      return
    }

    let method = msg["method"] as? String ?? ""
    let params = (msg["params"] as? [String: Any]) ?? [:]

    // Verify existing Mcp-Session-Id if provided (and not initialize)
    if method != "initialize", let sid = req.headers["mcp-session-id"], !sid.isEmpty {
      let nowMono = ProcessInfo.processInfo.systemUptime
      stateLock.lock()
      guard var rec = sessions[sid] else {
        stateLock.unlock()
        writeHTTPResponse(fd: fd, status: 404, reason: "Not Found")
        return
      }
      guard RemoteMCPSecurity.constantTimeEqual(rec.tokenFingerprint, cred.tokenFingerprint) else {
        stateLock.unlock()
        auditLog("session_hijack_blocked ip=\(clientIP)")
        writeHTTPResponse(fd: fd, status: 403, reason: "Forbidden")
        return
      }
      rec.lastUsed = nowMono
      sessions[sid] = rec
      stateLock.unlock()
    }

    // Notifications (no id) -> 202 Accepted
    guard let id = msg["id"] else {
      auditLog("rpc_notify ip=\(clientIP) method=\(method) scope=\(cred.scope.rawValue)")
      writeHTTPResponse(fd: fd, status: 202, reason: "Accepted")
      return
    }

    var extraHeaders: [(String, String)] = []
    if method == "initialize" {
      let nowMono = ProcessInfo.processInfo.systemUptime
      stateLock.lock()
      // Evict stale sessions > 2 hours old if near cap.
      if sessions.count >= options.maxSessions {
        sessions = sessions.filter { nowMono - $0.value.lastUsed < 7200 }
      }
      if sessions.count >= options.maxSessions {
        stateLock.unlock()
        writeHTTPResponse(fd: fd, status: 503, reason: "Service Unavailable")
        return
      }
      let sid =
        (try? RemoteMCPSecurity.hexString(RemoteMCPSecurity.randomBytes(16)))
        ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
      sessions[sid] = SessionRecord(tokenFingerprint: cred.tokenFingerprint, lastUsed: nowMono)
      stateLock.unlock()
      extraHeaders.append(("Mcp-Session-Id", sid))
    }

    // Layer 6: Bounded concurrency gate
    let waitRes = concurrencyGate.wait(timeout: .now() + 2.0)
    guard waitRes == .success else {
      writeHTTPResponse(fd: fd, status: 503, reason: "Service Unavailable")
      return
    }
    defer { concurrencyGate.signal() }

    let response = mcp.handleRequest(
      id: id,
      method: method,
      params: params,
      readOnlyOnly: cred.scope == .readonly
    )
    auditLog(
      "rpc_ok ip=\(clientIP) method=\(method) scope=\(cred.scope.rawValue) jti=\(cred.jti ?? "master")"
    )
    writeJSONResponse(
      fd: fd, status: 200, reason: "OK", object: response, extraHeaders: extraHeaders)
  }
}

// MARK: - Tailscale Serve / Funnel Thin CLI Wrapper

enum RemoteMCPTailscale {
  static func findTailscaleBinary() -> String? {
    let fm = FileManager.default
    let candidates = [
      "/opt/homebrew/bin/tailscale",
      "/usr/local/bin/tailscale",
      "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]
    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
      for dir in pathEnv.split(separator: ":") {
        let p = URL(fileURLWithPath: String(dir)).appendingPathComponent("tailscale").path
        if fm.isExecutableFile(atPath: p) { return p }
      }
    }
    for c in candidates where fm.isExecutableFile(atPath: c) {
      return c
    }
    return nil
  }

  static func run(
    mode: String,
    action: String,
    port: UInt16,
    dataDir: URL
  ) throws -> [String: Any] {
    guard mode == "serve" || mode == "funnel" else {
      throw Problem("Choose 'serve' (private tailnet, recommended) or 'funnel' (public HTTPS).")
    }
    guard ["on", "off", "status"].contains(action) else {
      throw Problem("Choose on, off, or status.")
    }
    guard let tsBin = findTailscaleBinary() else {
      throw Problem("Tailscale CLI not found in PATH or /Applications/Tailscale.app.")
    }
    let cfg = try RemoteMCPConfigStore.load(in: dataDir)
    let mountPath = "/\(cfg.path_secret)"

    let args: [String]
    switch action {
    case "on":
      args = [
        mode, "--bg", "--set-path=\(mountPath)", "http://127.0.0.1:\(port)\(mountPath)",
      ]
    case "off":
      args = [mode, "--set-path=\(mountPath)", "off"]
    default:
      args = [mode, "status"]
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: tsBin)
    proc.arguments = args
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()
    let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard proc.terminationStatus == 0 else {
      throw Problem("tailscale \(mode) \(action) failed: \(stderr.isEmpty ? stdout : stderr)")
    }
    return [
      "ok": true,
      "mode": mode,
      "action": action,
      "mount_path": mountPath,
      "disable_command": "tailscale \(mode) --set-path=\(mountPath) off",
      "output": stdout,
    ]
  }
}
