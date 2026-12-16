import Foundation

struct SemanticVersion: Comparable, Equatable {
  let major: Int
  let minor: Int
  let patch: Int
  let prerelease: String?

  init?(_ raw: String) {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
      trimmed.removeFirst()
    }
    if let plusIdx = trimmed.firstIndex(of: "+") {
      trimmed = String(trimmed[..<plusIdx])
    }
    guard !trimmed.isEmpty else { return nil }
    let coreAndPre = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
    let coreParts = coreAndPre[0].split(separator: ".")
    guard coreParts.count >= 2 && coreParts.count <= 3 else { return nil }
    guard let maj = Int(coreParts[0]), let min = Int(coreParts[1]), maj >= 0, min >= 0 else {
      return nil
    }
    let pat: Int
    if coreParts.count == 3 {
      guard let p = Int(coreParts[2]), p >= 0 else { return nil }
      pat = p
    } else {
      pat = 0
    }
    let pre: String? =
      coreAndPre.count == 2 && !coreAndPre[1].isEmpty ? String(coreAndPre[1]) : nil
    self.major = maj
    self.minor = min
    self.patch = pat
    self.prerelease = pre
  }

  var normalizedString: String {
    if let pre = prerelease, !pre.isEmpty {
      return "\(major).\(minor).\(patch)-\(pre)"
    }
    return "\(major).\(minor).\(patch)"
  }

  static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
    if lhs.major != rhs.major { return lhs.major < rhs.major }
    if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
    if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
    switch (lhs.prerelease, rhs.prerelease) {
    case (nil, nil):
      return false
    case (.some, nil):
      // Prerelease has lower precedence than the stable release.
      return true
    case (nil, .some):
      return false
    case (.some(let l), .some(let r)):
      return l.compare(r, options: .numeric) == .orderedAscending
    }
  }

  static func isNewer(_ candidate: String, than current: String) -> Bool {
    guard let cand = SemanticVersion(candidate), let curr = SemanticVersion(current) else {
      return false
    }
    return cand > curr
  }
}

struct UpdateSnapshot: Codable, Equatable {
  let latest_version: String
  let release_url: String
  let release_name: String?
  let published_at: String?
  let checked_at: Double
  let etag: String?

  func isUpdateAvailable(for currentVersion: String) -> Bool {
    SemanticVersion.isNewer(latest_version, than: currentVersion)
  }

  func dictionary(
    currentVersion: String,
    source: String,
    lang: AppLanguage? = nil
  ) -> [String: Any] {
    let available = isUpdateAvailable(for: currentVersion)
    let age = max(0, Int(Date().timeIntervalSince1970 - checked_at))
    var out: [String: Any] = [
      "current_version": currentVersion,
      "latest_version": latest_version,
      "update_available": available,
      "release_url": UpdateChecker.validatedReleaseURL(release_url),
      "checked_at": checked_at,
      "checked_at_iso": UpdateChecker.formatISO8601(checked_at),
      "age_s": age,
      "source": source,
      "upgrade_command": UpdateChecker.defaultUpgradeCommand,
    ]
    if let name = release_name, !name.isEmpty { out["release_name"] = name }
    if let pub = published_at, !pub.isEmpty { out["published_at"] = pub }
    if available {
      out["notice"] = L(
        "发现新版本 v\(latest_version)（当前 v\(currentVersion)），可前往 Release 页面下载或通过 Homebrew / 源码升级。",
        "New version v\(latest_version) is available (current v\(currentVersion)). Open the Release page or upgrade via Homebrew / source.",
        lang: lang)
    } else {
      out["notice"] = L(
        "当前已是最新版本 v\(currentVersion)。",
        "You are on the latest version v\(currentVersion).",
        lang: lang)
    }
    return out
  }
}

enum UpdateChecker {
  static let repoSlug = "ginhoor/gemini-worker-mcp"
  static let releasesPageURL = "https://github.com/ginhoor/gemini-worker-mcp/releases"
  static let defaultAPIURL = URL(
    string: "https://api.github.com/repos/ginhoor/gemini-worker-mcp/releases/latest")!
  static let defaultUpgradeCommand = "brew upgrade --cask gemini-worker"
  static let autoCheckInterval: TimeInterval = 24 * 3600
  static let requestTimeout: TimeInterval = 5.0

  static func formatISO8601(_ timestamp: Double) -> String {
    let f = ISO8601DateFormatter()
    f.timeZone = TimeZone.current
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: Date(timeIntervalSince1970: timestamp))
  }

  static var isDisabledByEnvironment: Bool {
    ProcessInfo.processInfo.environment["GEMINI_WORKER_NO_UPDATE_CHECK"] == "1"
  }

  static func cacheURL(inDataDir dataDir: URL = WorkerPaths.data) -> URL {
    dataDir.appendingPathComponent("update.json")
  }

  static func resolvedAPIURL() -> URL {
    if let override = ProcessInfo.processInfo.environment["GEMINI_WORKER_UPDATE_URL"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !override.isEmpty,
      let url = URL(string: override),
      let scheme = url.scheme?.lowercased(),
      scheme == "https"
        || (scheme == "http"
          && (url.host == "127.0.0.1" || url.host == "localhost" || url.host == "::1"))
    {
      return url
    }
    return defaultAPIURL
  }

  static func validatedReleaseURL(_ raw: String?) -> String {
    guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty,
      let url = URL(string: raw),
      url.scheme?.lowercased() == "https",
      url.host?.lowercased() == "github.com",
      url.path.hasPrefix("/\(repoSlug)/")
    else {
      return releasesPageURL
    }
    return raw
  }

  static func loadCached(inDataDir dataDir: URL = WorkerPaths.data) -> UpdateSnapshot? {
    let url = cacheURL(inDataDir: dataDir)
    guard let data = try? Data(contentsOf: url),
      let snap = try? JSONDecoder().decode(UpdateSnapshot.self, from: data),
      SemanticVersion(snap.latest_version) != nil
    else {
      return nil
    }
    return snap
  }

  static func saveCached(_ snapshot: UpdateSnapshot, inDataDir dataDir: URL = WorkerPaths.data) {
    let fm = FileManager.default
    try? fm.createDirectory(
      at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = cacheURL(inDataDir: dataDir)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard var data = try? encoder.encode(snapshot) else { return }
    data.append(0x0A)
    try? data.write(to: url, options: .atomic)
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  static func isAutoCheckDue(
    cached: UpdateSnapshot?,
    enabled: Bool,
    nowTS: Double = Date().timeIntervalSince1970
  ) -> Bool {
    guard enabled && !isDisabledByEnvironment else { return false }
    guard let cached else { return true }
    return (nowTS - cached.checked_at) >= autoCheckInterval
  }

  /// Pure local drift check (zero network): detects when the installed menu-bar daemon is newer
  /// than a long-lived MCP subprocess (e.g., after `--hot-upgrade`).
  static func detectLocalVersionDrift(
    clientVersion: String,
    daemonVersion: String?,
    lang: AppLanguage? = nil
  ) -> [String: Any]? {
    guard let daemonVersion = daemonVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
      !daemonVersion.isEmpty,
      SemanticVersion.isNewer(daemonVersion, than: clientVersion)
    else {
      return nil
    }
    return [
      "mcp_restart_recommended": true,
      "client_version_outdated": true,
      "installed_daemon_version": daemonVersion,
      "client_version_notice": L(
        "本机 Gemini Worker.app 已升级至 v\(daemonVersion)，当前 MCP 子进程仍为 v\(clientVersion)；重启宿主客户端（如 DSH / Antigravity / Claude Code）即可生效新工具与指令。",
        "Installed Gemini Worker.app is v\(daemonVersion), while this MCP subprocess is still v\(clientVersion). Restart your MCP host (e.g., DSH / Antigravity / Claude Code) to load updated tools and instructions.",
        lang: lang),
    ]
  }

  /// Parse GitHub `/releases/latest` JSON payload into an UpdateSnapshot.
  static func parseGitHubReleaseJSON(
    _ data: Data,
    etag: String?,
    checkedAt: Double = Date().timeIntervalSince1970
  ) throws -> UpdateSnapshot {
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw Problem("invalid_update_payload")
    }
    if (obj["draft"] as? Bool) == true || (obj["prerelease"] as? Bool) == true {
      throw Problem("no_stable_release")
    }
    guard let rawTag = obj["tag_name"] as? String,
      let parsed = SemanticVersion(rawTag)
    else {
      throw Problem("invalid_release_tag")
    }
    let releaseURL = validatedReleaseURL(obj["html_url"] as? String)
    let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let published = (obj["published_at"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return UpdateSnapshot(
      latest_version: parsed.normalizedString,
      release_url: releaseURL,
      release_name: (name?.isEmpty == false) ? name : nil,
      published_at: (published?.isEmpty == false) ? published : nil,
      checked_at: checkedAt,
      etag: etag
    )
  }

  /// Perform a read-only update check against GitHub Releases (never downloads or executes binaries).
  static func checkNow(
    dataDir: URL = WorkerPaths.data,
    currentVersion: String = resolvedAppVersion,
    force: Bool = true,
    endpoint: URL? = nil,
    session: URLSession? = nil
  ) throws -> (snapshot: UpdateSnapshot, source: String) {
    let cached = loadCached(inDataDir: dataDir)
    if isDisabledByEnvironment {
      if let cached { return (cached, "disabled_cache") }
      throw Problem("update_check_disabled")
    }
    let nowTS = Date().timeIntervalSince1970
    if !force, let cached, (nowTS - cached.checked_at) < autoCheckInterval {
      return (cached, "cache")
    }

    let url = endpoint ?? resolvedAPIURL()
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
    req.httpMethod = "GET"
    req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    req.setValue("GeminiWorker/\(currentVersion)", forHTTPHeaderField: "User-Agent")
    if let etag = cached?.etag, !etag.isEmpty {
      req.setValue(etag, forHTTPHeaderField: "If-None-Match")
    }

    let ownSession: URLSession?
    let activeSession: URLSession
    if let session {
      ownSession = nil
      activeSession = session
    } else {
      let cfg = URLSessionConfiguration.ephemeral
      cfg.timeoutIntervalForRequest = requestTimeout
      cfg.timeoutIntervalForResource = requestTimeout + 2.0
      cfg.httpCookieStorage = nil
      cfg.urlCache = nil
      let created = URLSession(configuration: cfg)
      ownSession = created
      activeSession = created
    }
    defer { ownSession?.finishTasksAndInvalidate() }

    final class ResponseBox: @unchecked Sendable {
      var data: Data?
      var response: URLResponse?
      var error: Error?
    }
    let box = ResponseBox()
    let sem = DispatchSemaphore(value: 0)
    let task = activeSession.dataTask(with: req) { data, response, error in
      box.data = data
      box.response = response
      box.error = error
      sem.signal()
    }
    task.resume()
    if sem.wait(timeout: .now() + requestTimeout + 3.0) == .timedOut {
      task.cancel()
      throw Problem("update_check_timeout")
    }
    if let err = box.error {
      throw Problem("update_check_failed: \(err.localizedDescription)")
    }
    guard let http = box.response as? HTTPURLResponse else {
      throw Problem("update_check_invalid_response")
    }
    if http.statusCode == 304, let cached {
      let refreshed = UpdateSnapshot(
        latest_version: cached.latest_version,
        release_url: cached.release_url,
        release_name: cached.release_name,
        published_at: cached.published_at,
        checked_at: nowTS,
        etag: http.value(forHTTPHeaderField: "ETag") ?? cached.etag
      )
      saveCached(refreshed, inDataDir: dataDir)
      return (refreshed, "github_304")
    }
    guard http.statusCode == 200, let data = box.data else {
      throw Problem("update_check_http_\(http.statusCode)")
    }
    let etag = http.value(forHTTPHeaderField: "ETag")
    let snap = try parseGitHubReleaseJSON(data, etag: etag, checkedAt: nowTS)
    saveCached(snap, inDataDir: dataDir)
    return (snap, "github")
  }
}
