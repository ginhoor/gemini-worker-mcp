import Darwin
import Foundation
import SQLite3
import XCTest

@testable import GeminiWorkerCore

final class APIGatewayTests: XCTestCase {
  // MARK: - Test Harness Helpers

  private struct GatewayFixture {
    let rootDir: URL
    let dataDir: URL
    let configURL: URL
    let client: WorkerClient
  }

  private func makeFixture(customModels: [String] = []) throws -> GatewayFixture {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(
      "gw-p1-unit-\(UUID().uuidString)", isDirectory: true)
    let dataDir = root.appendingPathComponent("data", isDirectory: true)
    try fm.createDirectory(
      at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    addTeardownBlock {
      try? FileManager.default.removeItem(at: root)
    }
    let configURL = dataDir.appendingPathComponent("settings.json")
    let cfg: [String: Any] = [
      "chat": ["model": "carbon", "thinking": "high"],
      "task": ["fixed_home": false, "model": "carbon", "folder": NSNull()],
      "folders": [String: String](),
      "custom_models": customModels,
      "max_running": 5,
    ]
    let cfgData = try JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted])
    try cfgData.write(to: configURL, options: .atomic)

    // Ready snapshot so gateway preflight considers upstream ready unless overridden by a test.
    let ready: [String: Any] = [
      "state": "ready",
      "running": 0,
      "queued": 0,
      "max_running": 5,
    ]
    try JSONSerialization.data(withJSONObject: ready).write(
      to: dataDir.appendingPathComponent("ready.json"), options: .atomic)

    let client = WorkerClient(dataDir: dataDir, configURL: configURL, allowLaunch: false)
    return GatewayFixture(rootDir: root, dataDir: dataDir, configURL: configURL, client: client)
  }

  private func startTestServer(
    client: WorkerClient,
    modify: (inout APIGatewayOptions) -> Void = { _ in }
  ) throws -> (server: APIGatewayHTTPServer, port: UInt16) {
    var opts = APIGatewayOptions()
    opts.host = "127.0.0.1"
    opts.port = 0
    opts.keepaliveIntervalSeconds = 0.2
    opts.waitTimeoutSeconds = 10.0
    modify(&opts)
    let server = try APIGatewayHTTPServer(client: client, options: opts)
    try server.start()
    let port = server.boundPort
    DispatchQueue.global(qos: .userInitiated).async {
      server.serveLoop()
    }
    addTeardownBlock {
      server.stop()
    }
    return (server, port)
  }

  private struct RawHTTPResponse {
    let status: Int
    let headers: [String: String]
    let rawBody: Data

    var text: String {
      String(decoding: rawBody, as: UTF8.self)
    }

    func json() throws -> [String: Any] {
      guard let obj = try JSONSerialization.jsonObject(with: rawBody) as? [String: Any] else {
        throw Problem("Expected JSON dictionary, got: \(text)")
      }
      return obj
    }
  }

  /// Sends a raw HTTP/1.1 request over POSIX loopback socket (avoids URLSession background caching).
  private func sendRawHTTP(
    host: String = "127.0.0.1",
    port: UInt16,
    method: String = "GET",
    path: String,
    headers: [(String, String)] = [],
    body: Data? = nil,
    chunkedBody: [Data]? = nil,
    timeoutSeconds: Int = 15
  ) throws -> RawHTTPResponse {
    let isV6 = host.contains(":")
    let fd = socket(isV6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Problem("socket failed") }
    defer { close(fd) }

    var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    let rc: Int32
    if isV6 {
      var addr6 = sockaddr_in6()
      addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
      addr6.sin6_family = sa_family_t(AF_INET6)
      addr6.sin6_port = port.bigEndian
      _ = inet_pton(AF_INET6, host, &addr6.sin6_addr)
      rc = withUnsafePointer(to: &addr6) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
      }
    } else {
      var addr4 = sockaddr_in()
      addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      addr4.sin_family = sa_family_t(AF_INET)
      addr4.sin_port = port.bigEndian
      _ = inet_pton(AF_INET, host, &addr4.sin_addr)
      rc = withUnsafePointer(to: &addr4) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
    }
    guard rc == 0 else { throw Problem("connect failed errno=\(errno)") }

    let hostHeader = isV6 ? "[\(host)]:\(port)" : "\(host):\(port)"
    var reqHead = "\(method) \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\nConnection: close\r\n"
    for (k, v) in headers {
      reqHead += "\(k): \(v)\r\n"
    }
    var payload = Data()
    if let chunks = chunkedBody {
      reqHead += "Transfer-Encoding: chunked\r\n\r\n"
      payload.append(Data(reqHead.utf8))
      for part in chunks {
        let hex = String(part.count, radix: 16)
        payload.append(Data("\(hex)\r\n".utf8))
        payload.append(part)
        payload.append(Data("\r\n".utf8))
      }
      payload.append(Data("0\r\n\r\n".utf8))
    } else if let body {
      if !headers.contains(where: { $0.0.lowercased() == "content-type" }) {
        reqHead += "Content-Type: application/json\r\n"
      }
      reqHead += "Content-Length: \(body.count)\r\n\r\n"
      payload.append(Data(reqHead.utf8))
      payload.append(body)
    } else {
      reqHead += "\r\n"
      payload.append(Data(reqHead.utf8))
    }

    try payload.withUnsafeBytes { ptr in
      guard let base = ptr.baseAddress else { return }
      var sent = 0
      while sent < payload.count {
        let n = Darwin.write(fd, base.advanced(by: sent), payload.count - sent)
        if n <= 0 {
          if errno == EPIPE || errno == ECONNRESET { break }
          throw Problem("write failed errno=\(errno)")
        }
        sent += n
      }
    }

    var raw = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
      let n = Darwin.read(fd, &buf, buf.count)
      if n > 0 {
        raw.append(contentsOf: buf[0..<n])
      } else if n == 0 {
        break
      } else {
        if errno == EINTR { continue }
        if errno == ECONNRESET && !raw.isEmpty { break }
        throw Problem("read failed errno=\(errno)")
      }
    }

    let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
    guard let range = raw.range(of: sep),
      let headStr = String(data: raw[..<range.lowerBound], encoding: .utf8)
    else {
      throw Problem("Malformed HTTP response")
    }
    let lines = headStr.components(separatedBy: "\r\n")
    let statusParts = (lines.first ?? "").split(separator: " ")
    guard statusParts.count >= 2, let status = Int(statusParts[1]) else {
      throw Problem("Invalid HTTP status line: \(lines.first ?? "")")
    }
    var respHeaders: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      respHeaders[k] = v
    }
    let respBody = Data(raw[range.upperBound...])
    return RawHTTPResponse(status: status, headers: respHeaders, rawBody: respBody)
  }

  private func sendJSONHTTP(
    host: String = "127.0.0.1",
    port: UInt16,
    method: String,
    path: String,
    apiKey: String? = nil,
    headers: [(String, String)] = [],
    jsonBody: [String: Any]? = nil
  ) throws -> RawHTTPResponse {
    var allHeaders = headers
    if let apiKey {
      allHeaders.append(("Authorization", "Bearer \(apiKey)"))
    }
    let bodyData = try jsonBody.map {
      try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])
    }
    return try sendRawHTTP(
      host: host, port: port, method: method, path: path, headers: allHeaders, body: bodyData)
  }

  // MARK: - 1. Legacy SQLite Migration & Local CLI/MCP Coexistence

  func testLegacySQLiteMigrationBackfillsLocalOwnerAndIsolatesFromGatewayKeys() throws {
    let fx = try makeFixture()
    let dbURL = fx.dataDir.appendingPathComponent("queue.sqlite")

    // Build a pre-P1 legacy schema WITHOUT `owner_key_id`.
    var rawDB: OpaquePointer?
    XCTAssertEqual(sqlite3_open(dbURL.path, &rawDB), SQLITE_OK)
    let legacySQL = """
      CREATE TABLE jobs (
        id TEXT PRIMARY KEY,
        created REAL,
        changed REAL,
        state TEXT,
        request TEXT,
        conversation TEXT,
        answer TEXT,
        image_manifest TEXT,
        video_manifest TEXT,
        error TEXT,
        parent TEXT,
        restored INTEGER DEFAULT 0,
        dedup TEXT UNIQUE,
        actual_model TEXT,
        incomplete INTEGER DEFAULT 0
      );
      INSERT INTO jobs(id, created, changed, state, request, conversation, answer)
      VALUES('legacyjob01', 1700000000, 1700000005, 'done', '{"mode":"chat","model":"carbon","prompt":"hi"}', 'conv-legacy', 'legacy ok');
      """
    XCTAssertEqual(sqlite3_exec(rawDB, legacySQL, nil, nil, nil), SQLITE_OK)
    sqlite3_close(rawDB)

    // Opening QueueStore performs seamless in-place migration.
    let store = try QueueStore(inDataDir: fx.dataDir)
    let migrated = try store.getJob("legacyjob01")
    XCTAssertEqual(migrated.ownerKeyID, "local")
    XCTAssertEqual(migrated.answer, "legacy ok")

    let indexes = try store.query("PRAGMA index_list(jobs)")
    let indexNames = Set(indexes.compactMap { $0["name"] as? String })
    XCTAssertTrue(indexNames.contains("idx_jobs_owner_created"))

    // Local CLI/MCP enqueue writes owner_key_id = 'local' and remains visible to WorkerClient.
    let planned = try fx.client.plan(prompt: "local cli job", mode: "chat")
    let localEnq = try fx.client.enqueue(request: planned)
    let localID = try XCTUnwrap(localEnq["job_id"] as? String)
    XCTAssertEqual(try store.getJob(localID).ownerKeyID, "local")

    // HTTP API key cannot list, read, cancel, or follow-up 'local' jobs (strict 404).
    let keyA = try APIKeyStore.createKey(in: fx.dataDir, keyID: "keya", label: "Key A")
    let (_, port) = try startTestServer(client: fx.client)

    let listResp = try sendJSONHTTP(port: port, method: "GET", path: "/v1/jobs", apiKey: keyA.apiKey)
    XCTAssertEqual(listResp.status, 200)
    let listedData = try XCTUnwrap(try listResp.json()["data"] as? [[String: Any]])
    XCTAssertEqual(listedData.count, 0)

    let getLegacy = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/jobs/legacyjob01", apiKey: keyA.apiKey)
    XCTAssertEqual(getLegacy.status, 404)
    let errObj = try XCTUnwrap(try getLegacy.json()["error"] as? [String: Any])
    XCTAssertEqual(errObj["code"] as? String, "job_not_found")

    let cancelLocal = try sendJSONHTTP(
      port: port, method: "POST", path: "/v1/jobs/\(localID)/cancel", apiKey: keyA.apiKey)
    XCTAssertEqual(cancelLocal.status, 404)
    XCTAssertEqual(try store.getJob(localID).state, "queued")

    let followLegacy = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyA.apiKey,
      jsonBody: ["kind": "ask", "prompt": "probe parent", "parent_job_id": "legacyjob01"]
    )
    XCTAssertEqual(followLegacy.status, 404)
  }

  // MARK: - 2. Multi-Key Digest Storage, CIDR, Expiry, Revoke & Fail2Ban

  func testAPIKeyDigestStorageCIDRExpiryRevocationAndFail2Ban() throws {
    let fx = try makeFixture()

    XCTAssertThrowsError(try APIKeyStore.createKey(in: fx.dataDir, keyID: "local"))
    XCTAssertThrowsError(try APIKeyStore.createKey(in: fx.dataDir, keyID: "bad_underscore"))

    let minted = try APIKeyStore.createKey(
      in: fx.dataDir,
      keyID: "team-a",
      label: "Team Alpha",
      scopes: ["chat,jobs:read"],
      allowedCIDRs: ["127.0.0.1/32", "100.64.0.0/10"],
      rpmLimit: 30,
      maxConcurrentJobs: 2,
      dailyJobQuota: 50,
      expiresAt: Date().timeIntervalSince1970 + 3600
    )
    XCTAssertTrue(minted.apiKey.hasPrefix("gw_sk_team-a_"))

    // Verify 0600 permissions & zero plaintext secret persistence on disk.
    let regURL = APIKeyStore.registryURL(in: fx.dataDir)
    let perms =
      (try FileManager.default.attributesOfItem(atPath: regURL.path)[.posixPermissions] as? Int)
      ?? 0
    XCTAssertEqual(perms & 0o777, 0o600)
    let rawDiskText = try String(contentsOf: regURL, encoding: .utf8)
    XCTAssertFalse(rawDiskText.contains(minted.apiKey))
    let secretSuffix = String(minted.apiKey.dropFirst("gw_sk_team-a_".count))
    XCTAssertFalse(rawDiskText.contains(secretSuffix))

    // Public summary never exposes salt or secret_sha256.
    let summary = minted.record.publicSummary
    XCTAssertNil(summary["salt"])
    XCTAssertNil(summary["secret_sha256"])

    let reg = try APIKeyStore.loadRegistry(in: fx.dataDir)
    if case .success(let okRec) = APIKeyStore.authenticate(
      bearerToken: minted.apiKey, registry: reg, clientIP: "100.64.12.34"
    ) {
      XCTAssertEqual(okRec.key_id, "team-a")
    } else {
      XCTFail("Expected 100.64.12.34 to match 100.64.0.0/10")
    }

    // Outside CIDR -> ipNotAllowed.
    XCTAssertEqual(
      APIKeyStore.authenticate(
        bearerToken: minted.apiKey, registry: reg, clientIP: "203.0.113.9"),
      .failure(.ipNotAllowed)
    )

    // Expired timestamp -> invalidAPIKey.
    XCTAssertEqual(
      APIKeyStore.authenticate(
        bearerToken: minted.apiKey,
        registry: reg,
        clientIP: "127.0.0.1",
        nowTS: Date().timeIntervalSince1970 + 7200
      ),
      .failure(.invalidAPIKey)
    )

    // Missing usage:read scope returns 403 insufficient_scope.
    let (_, port) = try startTestServer(client: fx.client)
    let usageDenied = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/usage", apiKey: minted.apiKey)
    XCTAssertEqual(usageDenied.status, 403)
    XCTAssertEqual(
      (try usageDenied.json()["error"] as? [String: Any])?["code"] as? String,
      "insufficient_scope"
    )

    // Revoking key immediately blocks access with 401.
    _ = try APIKeyStore.revokeKey(keyID: "team-a", in: fx.dataDir)
    let afterRevoke = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/models", apiKey: minted.apiKey)
    XCTAssertEqual(afterRevoke.status, 401)

    // Query-string API key is rejected (counts toward Fail2Ban) and redacted from logs.
    let freshKey = try APIKeyStore.createKey(in: fx.dataDir, keyID: "team-b")
    let queryLeak = try sendRawHTTP(
      port: port,
      method: "GET",
      path: "/v1/models?api_key=\(freshKey.apiKey)"
    )
    XCTAssertEqual(queryLeak.status, 401)

    // Trigger remaining failures (1 revoke + 1 query param + 3 bad bearer = 5 failures) -> 6th is 403 banned.
    for _ in 0..<3 {
      let bad = try sendJSONHTTP(
        port: port, method: "GET", path: "/v1/models", apiKey: "gw_sk_team-b_wrongsecretvalue123456")
      XCTAssertEqual(bad.status, 401)
    }
    let bannedResp = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/models", apiKey: freshKey.apiKey)
    XCTAssertEqual(bannedResp.status, 403)
    XCTAssertEqual(
      (try bannedResp.json()["error"] as? [String: Any])?["code"] as? String,
      "ip_temporarily_banned"
    )

    let logText =
      (try? String(
        contentsOf: fx.dataDir.appendingPathComponent("api-gateway.log"), encoding: .utf8)) ?? ""
    XCTAssertFalse(logText.contains(freshKey.apiKey))
    XCTAssertFalse(logText.contains(minted.apiKey))
  }

  // MARK: - 3. Loopback-Only Bind Guardrails (IPv4 & IPv6)

  func testLoopbackOnlyBindRefusesWildcardAndLANAndSupportsIPv6Loopback() throws {
    let fx = try makeFixture()
    for forbiddenHost in ["0.0.0.0", "::", "192.168.1.20", "100.64.0.2", "203.0.113.1"] {
      var opts = APIGatewayOptions()
      opts.host = forbiddenHost
      opts.port = 0
      XCTAssertThrowsError(try APIGatewayHTTPServer(client: fx.client, options: opts))
    }

    // Verify ::1 IPv6 loopback bind works when IPv6 loopback is available.
    let key = try APIKeyStore.createKey(in: fx.dataDir, keyID: "v6key")
    var v6Opts = APIGatewayOptions()
    v6Opts.host = "::1"
    v6Opts.port = 0
    let v6Server = try APIGatewayHTTPServer(client: fx.client, options: v6Opts)
    try v6Server.start()
    let v6Port = v6Server.boundPort
    DispatchQueue.global(qos: .userInitiated).async { v6Server.serveLoop() }
    defer { v6Server.stop() }

    let healthz = try sendRawHTTP(host: "::1", port: v6Port, method: "GET", path: "/healthz")
    XCTAssertEqual(healthz.status, 200)
    XCTAssertEqual(try healthz.json()["ok"] as? Bool, true)

    let models = try sendJSONHTTP(
      host: "::1", port: v6Port, method: "GET", path: "/v1/models", apiKey: key.apiKey)
    XCTAssertEqual(models.status, 200)
  }

  // MARK: - 4. OpenAI Chat Completions (Mode A, Mode B, SSE Heartbeats, Chunking, Downgrade & Guardrails)

  func testOpenAIChatCompletionsSyncSSEMultiTurnDowngradeAndGuardrails() throws {
    let fx = try makeFixture(customModels: ["oxygen"])
    let key = try APIKeyStore.createKey(
      in: fx.dataDir, keyID: "chat01", rpmLimit: 200, maxConcurrentJobs: 5, dailyJobQuota: 200)
    let (_, port) = try startTestServer(client: fx.client)

    // 1. GET /v1/models includes built-in P1 chat models + custom_models.
    let modelsResp = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/models", apiKey: key.apiKey)
    XCTAssertEqual(modelsResp.status, 200)
    let modelList = try XCTUnwrap(try modelsResp.json()["data"] as? [[String: Any]])
    let modelIDs = Set(modelList.compactMap { $0["id"] as? String })
    XCTAssertTrue(modelIDs.isSuperset(of: ["gemini-thinking", "gemini-pro", "gemini-fast", "gemini-auto", "gemini-oxygen"]))

    // 2. Explicit 400 rejections for unsupported / forbidden features.
    let badCases: [([String: Any], String)] = [
      (
        [
          "model": "gemini-thinking",
          "messages": [["role": "user", "content": "hi"]],
          "tools": [["type": "function", "function": ["name": "ls"]]],
        ],
        "tools_not_supported"
      ),
      (
        [
          "model": "gemini-thinking",
          "messages": [["role": "user", "content": "hi"]],
          "n": 2,
        ],
        "unsupported_parameter"
      ),
      (
        [
          "model": "gemini-thinking",
          "messages": [["role": "user", "content": "hi"]],
          "response_format": ["type": "json_object"],
        ],
        "unsupported_parameter"
      ),
      (
        [
          "model": "gemini-image",
          "messages": [["role": "user", "content": "draw"]],
        ],
        "unsupported_in_p1"
      ),
      (
        [
          "model": "gemini-thinking",
          "mode": "task",
          "messages": [["role": "user", "content": "hi"]],
        ],
        "forbidden_parameter"
      ),
      (
        [
          "model": "gemini-thinking",
          "project": "/tmp",
          "messages": [["role": "user", "content": "hi"]],
        ],
        "forbidden_parameter"
      ),
      (
        [
          "model": "gemini-thinking",
          "messages": [
            [
              "role": "user",
              "content": [
                ["type": "image_url", "image_url": ["url": "file:///etc/passwd"]]
              ],
            ]
          ],
        ],
        "forbidden_parameter"
      ),
      (
        [
          "model": "gemini-thinking",
          "messages": [["role": "user", "content": "run this:\n# gemini-worker:run\nid"]],
        ],
        "forbidden_directive"
      ),
      (
        [
          "model": "gemini-thinking",
          "messages": [["role": "user", "content": "leak \(key.apiKey)"]],
        ],
        "secret_in_prompt"
      ),
      (
        [
          "model": "gemini-thinking",
          "messages": [["role": "user", "content": String(repeating: "a", count: 24005)]],
        ],
        "context_length_exceeded"
      ),
    ]

    for (payload, expectedCode) in badCases {
      let resp = try sendJSONHTTP(
        port: port, method: "POST", path: "/v1/chat/completions", apiKey: key.apiKey,
        jsonBody: payload)
      XCTAssertEqual(resp.status, 400, "Expected 400 for \(expectedCode), got \(resp.status): \(resp.text)")
      let err = try XCTUnwrap(try resp.json()["error"] as? [String: Any])
      XCTAssertEqual(err["code"] as? String, expectedCode)
    }

    // 3. Background mock runner fulfilling queued jobs with downgrade + multi-turn check.
    final class StopFlag: @unchecked Sendable {
      private let lock = NSLock()
      private var active = true
      var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
      }
      func stop() {
        lock.lock()
        active = false
        lock.unlock()
      }
    }
    let runnerFlag = StopFlag()
    let runnerDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
      defer { runnerDone.signal() }
      guard let db = try? QueueStore(inDataDir: fx.dataDir) else { return }
      while runnerFlag.isActive {

        if let rows = try? db.query("SELECT * FROM jobs WHERE state='queued' ORDER BY rowid ASC") {
          for raw in rows {
            let job = db.parseJob(raw)
            let reqData = job.request.data(using: .utf8) ?? Data()
            let req = (try? JSONSerialization.jsonObject(with: reqData) as? [String: Any]) ?? [:]
            let prompt = (req["prompt"] as? String) ?? ""

            if prompt.contains("STREAM_LONG_TEST") {
              _ = try? db.exec(
                "UPDATE jobs SET state='running', changed=? WHERE id=?",
                [.double(Date().timeIntervalSince1970), .text(job.id)])
              QueueNotify.postQueueChanged()
              // Sleep past 0.2s keepalive interval so SSE emits `: keepalive ...` comments.
              Thread.sleep(forTimeInterval: 0.45)
              let richMarkdown =
                "```swift\nlet greeting = \"你好🌟\"\n```\n"
                + String(repeating: "多字节UTF8段落🚀Markdown内容|", count: 120)
              _ = try? db.exec(
                "UPDATE jobs SET state='done', conversation='conv-sse', actual_model='neon', answer=?, changed=? WHERE id=?",
                [.text(richMarkdown), .double(Date().timeIntervalSince1970), .text(job.id)])
              QueueNotify.postQueueChanged()
            } else if prompt.contains("STREAM_FAIL_TEST") {
              _ = try? db.exec(
                "UPDATE jobs SET state='error', error='gemini_server_error from /Users/demo_operator/secret.txt', changed=? WHERE id=?",
                [.double(Date().timeIntervalSince1970), .text(job.id)])
              QueueNotify.postQueueChanged()
            } else {
              // Simulate silent downgrade from gemini-thinking (neon) -> hydrogen (gemini-fast).
              let conv = (req["conversation"] as? String) ?? "conv-\(job.id.prefix(8))"
              let reply = "ECHO<\(prompt)>"
              _ = try? db.exec(
                "UPDATE jobs SET state='done', conversation=?, actual_model='hydrogen', answer=?, changed=? WHERE id=?",
                [
                  .text(conv), .text(reply),
                  .double(Date().timeIntervalSince1970), .text(job.id),
                ])
              QueueNotify.postQueueChanged()
            }
          }
        }
        Thread.sleep(forTimeInterval: 0.04)
      }
    }
    defer {
      runnerFlag.stop()
      _ = runnerDone.wait(timeout: .now() + 3.0)
    }

    // 4. Mode A stateless multi-turn + Transfer-Encoding: chunked + ignored_parameters + downgrade reporting.
    let modeAPayload: [String: Any] = [
      "model": "gemini-thinking",
      "temperature": 0.3,
      "max_tokens": 512,
      "messages": [
        ["role": "system", "content": "Reply concisely."],
        ["role": "user", "content": "First question"],
        ["role": "assistant", "content": "First answer"],
        ["role": "user", "content": "Second question"],
      ],
    ]
    let fullJSON = try JSONSerialization.data(withJSONObject: modeAPayload)
    let split = fullJSON.count / 2
    let chunkedResp = try sendRawHTTP(
      port: port,
      method: "POST",
      path: "/v1/chat/completions",
      headers: [
        ("Authorization", "Bearer \(key.apiKey)"),
        ("Content-Type", "application/json"),
      ],
      chunkedBody: [Data(fullJSON[..<split]), Data(fullJSON[split...])]
    )
    XCTAssertEqual(chunkedResp.status, 200)
    let modeADoc = try chunkedResp.json()
    XCTAssertEqual(modeADoc["model"] as? String, "gemini-fast")
    let choices = try XCTUnwrap(modeADoc["choices"] as? [[String: Any]])
    let msgContent = try XCTUnwrap((choices.first?["message"] as? [String: Any])?["content"] as? String)
    XCTAssertTrue(msgContent.contains("[System Instructions]\nReply concisely."))
    XCTAssertTrue(msgContent.contains("[Conversation History]"))
    XCTAssertTrue(msgContent.contains("[Current User Turn]\nSecond question"))

    let xGem = try XCTUnwrap(modeADoc["x_gemini"] as? [String: Any])
    let firstJobID = try XCTUnwrap(xGem["job_id"] as? String)
    XCTAssertEqual(xGem["requested_model"] as? String, "gemini-thinking")
    XCTAssertEqual(xGem["actual_model"] as? String, "gemini-fast")
    XCTAssertEqual(xGem["model_downgraded"] as? Bool, true)
    XCTAssertEqual(xGem["usage_estimated"] as? Bool, true)
    XCTAssertEqual(xGem["ignored_parameters"] as? [String], ["max_tokens", "temperature"])

    // 5. Mode B stateful continuation via X-Gemini-Parent-Job-Id + duplicate consecutive prompt disambiguation + branch conflict.
    let modeBResp = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/chat/completions",
      apiKey: key.apiKey,
      headers: [("X-Gemini-Parent-Job-Id", firstJobID)],
      jsonBody: [
        "model": "gemini-thinking",
        "messages": [["role": "user", "content": "Followup turn"]],
      ]
    )
    XCTAssertEqual(modeBResp.status, 200)
    let secondJobID = try XCTUnwrap(
      ((try modeBResp.json())["x_gemini"] as? [String: Any])?["job_id"] as? String)

    // Identical consecutive prompt in Mode B succeeds via automatic [turn-followup] disambiguation.
    let modeBRepeat = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/chat/completions",
      apiKey: key.apiKey,
      headers: [("X-Gemini-Parent-Job-Id", secondJobID)],
      jsonBody: [
        "model": "gemini-thinking",
        "messages": [["role": "user", "content": "Followup turn"]],
      ]
    )
    XCTAssertEqual(modeBRepeat.status, 200)

    // Re-branching an already continued parent returns 409 conversation_already_branched.
    let branchConflict = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/chat/completions",
      apiKey: key.apiKey,
      headers: [("X-Gemini-Parent-Job-Id", firstJobID)],
      jsonBody: [
        "model": "gemini-thinking",
        "messages": [["role": "user", "content": "Illegal second branch"]],
      ]
    )
    XCTAssertEqual(branchConflict.status, 409)
    XCTAssertEqual(
      (try branchConflict.json()["error"] as? [String: Any])?["code"] as? String,
      "conversation_already_branched"
    )

    // 6. SSE stream: true with comment heartbeats, lossless >1024-char UTF-8 chunking, and [DONE].
    let sseResp = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/chat/completions",
      apiKey: key.apiKey,
      jsonBody: [
        "model": "gemini-thinking",
        "stream": true,
        "messages": [["role": "user", "content": "STREAM_LONG_TEST"]],
      ]
    )
    XCTAssertEqual(sseResp.status, 200)
    XCTAssertTrue((sseResp.headers["content-type"] ?? "").contains("text/event-stream"))
    let sseText = sseResp.text
    XCTAssertTrue(sseText.contains(": keepalive "), "Expected SSE heartbeat comment, got:\n\(sseText)")
    XCTAssertTrue(sseText.hasSuffix("data: [DONE]\n\n"))

    var reassembled = ""
    var chunkCount = 0
    var sawFinishStop = false
    for line in sseText.components(separatedBy: "\n") where line.hasPrefix("data: ") {
      let dataPart = String(line.dropFirst(6))
      if dataPart == "[DONE]" { continue }
      let obj = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: Data(dataPart.utf8)) as? [String: Any])
      let ch = (obj["choices"] as? [[String: Any]])?.first
      if let piece = (ch?["delta"] as? [String: Any])?["content"] as? String, !piece.isEmpty {
        reassembled += piece
        chunkCount += 1
      }
      if (ch?["finish_reason"] as? String) == "stop" {
        sawFinishStop = true
      }
    }
    XCTAssertGreaterThanOrEqual(chunkCount, 2)
    XCTAssertTrue(sawFinishStop)
    let expectedMarkdown =
      "```swift\nlet greeting = \"你好🌟\"\n```\n"
      + String(repeating: "多字节UTF8段落🚀Markdown内容|", count: 120)
    XCTAssertEqual(reassembled, expectedMarkdown)

    // 7. Mid-stream upstream failure emits sanitized error JSON (zero host paths) + [DONE].
    let sseFail = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/chat/completions",
      apiKey: key.apiKey,
      jsonBody: [
        "model": "gemini-thinking",
        "stream": true,
        "messages": [["role": "user", "content": "STREAM_FAIL_TEST"]],
      ]
    )
    XCTAssertEqual(sseFail.status, 200)
    XCTAssertTrue(sseFail.text.contains("upstream_generation_failed"))
    XCTAssertFalse(sseFail.text.contains("/Users/demo_operator"))
    XCTAssertTrue(sseFail.text.hasSuffix("data: [DONE]\n\n"))
  }

  // MARK: - 5. Cross-Key Isolation, Scoped Idempotency, Rate/Quota/Upstream Protection, Timeout & Disconnect

  func testJobsIsolationIdempotencyLimitsTimeoutAndClientDisconnect() throws {
    let fx = try makeFixture()
    let keyA = try APIKeyStore.createKey(
      in: fx.dataDir, keyID: "tenanta", rpmLimit: 50, maxConcurrentJobs: 1, dailyJobQuota: 3)
    let keyB = try APIKeyStore.createKey(
      in: fx.dataDir, keyID: "tenantb", rpmLimit: 3, maxConcurrentJobs: 3, dailyJobQuota: 10)
    let (_, port) = try startTestServer(client: fx.client) { opts in
      opts.waitTimeoutSeconds = 0.45
    }

    // 1. Key A creates an async job with Idempotency-Key.
    let createA1 = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyA.apiKey,
      headers: [("Idempotency-Key", "idem-shared-01")],
      jsonBody: ["kind": "ask", "model": "gemini-fast", "prompt": "Hello from A"]
    )
    XCTAssertEqual(createA1.status, 202)
    let jobAID = try XCTUnwrap(try createA1.json()["job_id"] as? String)

    // Same Idempotency-Key + same payload replays the exact job without consuming a second concurrency slot.
    let replayA1 = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyA.apiKey,
      headers: [("Idempotency-Key", "idem-shared-01")],
      jsonBody: ["kind": "ask", "model": "gemini-fast", "prompt": "Hello from A"]
    )
    XCTAssertEqual(replayA1.status, 202)
    XCTAssertEqual(replayA1.headers["x-idempotent-replayed"], "true")
    XCTAssertEqual(try replayA1.json()["job_id"] as? String, jobAID)

    // Same Idempotency-Key + DIFFERENT payload returns 409 idempotency_key_conflict.
    let conflictA = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyA.apiKey,
      headers: [("Idempotency-Key", "idem-shared-01")],
      jsonBody: ["kind": "ask", "model": "gemini-fast", "prompt": "Tampered payload"]
    )
    XCTAssertEqual(conflictA.status, 409)
    XCTAssertEqual(
      (try conflictA.json()["error"] as? [String: Any])?["code"] as? String,
      "idempotency_key_conflict"
    )

    // Key B using the SAME Idempotency-Key string gets its own isolated job (no cross-tenant leakage).
    let createB1 = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyB.apiKey,
      headers: [("Idempotency-Key", "idem-shared-01")],
      jsonBody: ["kind": "ask", "model": "gemini-fast", "prompt": "Hello from B"]
    )
    XCTAssertEqual(createB1.status, 202)
    let jobBID = try XCTUnwrap(try createB1.json()["job_id"] as? String)
    XCTAssertNotEqual(jobAID, jobBID)

    // Cross-key isolation: Key B cannot read or DELETE Key A's job (strict 404).
    let crossGet = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/jobs/\(jobAID)", apiKey: keyB.apiKey)
    XCTAssertEqual(crossGet.status, 404)
    let crossDel = try sendJSONHTTP(
      port: port, method: "DELETE", path: "/v1/jobs/\(jobAID)", apiKey: keyB.apiKey)
    XCTAssertEqual(crossDel.status, 404)

    // Key B RPM limit = 3 (already used 3 requests above: createB1, crossGet, crossDel) -> 4th is 429 rpm!
    let rpmExceeded = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/jobs", apiKey: keyB.apiKey)
    XCTAssertEqual(rpmExceeded.status, 429)
    XCTAssertNotNil(rpmExceeded.headers["retry-after"])
    let rpmErr = try XCTUnwrap(try rpmExceeded.json()["error"] as? [String: Any])
    XCTAssertEqual(rpmErr["code"] as? String, "rate_limit_exceeded")
    XCTAssertEqual(rpmErr["x_limit_kind"] as? String, "rpm")

    // Key A max_concurrent_jobs = 1 -> submitting a 2nd concurrent job returns 429 max_concurrent_jobs.
    let concExceeded = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyA.apiKey,
      jsonBody: ["kind": "ask", "prompt": "Second concurrent job"]
    )
    XCTAssertEqual(concExceeded.status, 429)
    XCTAssertEqual(
      (try concExceeded.json()["error"] as? [String: Any])?["x_limit_kind"] as? String,
      "max_concurrent_jobs"
    )

    // Long-poll GET /v1/jobs/{jobAID}?wait_seconds=5 wakes immediately when job finishes.
    let db = try QueueStore(inDataDir: fx.dataDir)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
      _ = try? db.exec(
        "UPDATE jobs SET state='done', conversation='conv-a1', actual_model='hydrogen', answer='A1 done', changed=? WHERE id=?",
        [.double(Date().timeIntervalSince1970), .text(jobAID)]
      )
      QueueNotify.postQueueChanged()
    }
    let t0 = ProcessInfo.processInfo.systemUptime
    let longPoll = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/jobs/\(jobAID)?wait_seconds=5", apiKey: keyA.apiKey)
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - t0, 2.5)
    XCTAssertEqual(longPoll.status, 200)
    XCTAssertEqual(try longPoll.json()["state"] as? String, "done")
    XCTAssertEqual(try longPoll.json()["answer"] as? String, "A1 done")

    // Canceling an already done job returns 409 job_not_cancellable.
    let lateCancel = try sendJSONHTTP(
      port: port, method: "POST", path: "/v1/jobs/\(jobAID)/cancel", apiKey: keyA.apiKey)
    XCTAssertEqual(lateCancel.status, 409)
    XCTAssertEqual(
      (try lateCancel.json()["error"] as? [String: Any])?["code"] as? String,
      "job_not_cancellable"
    )

    // 2. Client TCP disconnect while job is `queued` auto-cancels within <1.5s and frees concurrency slot!
    let sock = socket(AF_INET, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(sock, 0)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
    let connRC = withUnsafePointer(to: &addr) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    XCTAssertEqual(connRC, 0)
    let disBody = Data(
      #"{"model":"gemini-fast","stream":true,"messages":[{"role":"user","content":"DISCONNECT_ME"}]}"#.utf8
    )
    let disReq =
      "POST /v1/chat/completions HTTP/1.1\r\n"
      + "Host: 127.0.0.1:\(port)\r\n"
      + "Authorization: Bearer \(keyA.apiKey)\r\n"
      + "Content-Type: application/json\r\n"
      + "Content-Length: \(disBody.count)\r\n\r\n"
    var disPacket = Data(disReq.utf8)
    disPacket.append(disBody)
    _ = disPacket.withUnsafeBytes { ptr in
      Darwin.write(sock, ptr.baseAddress!, disPacket.count)
    }
    // Read initial HTTP 200 SSE header + role chunk so we know job is enqueued, then abruptly close socket!
    var headBuf = [UInt8](repeating: 0, count: 1024)
    let readN = Darwin.read(sock, &headBuf, headBuf.count)
    XCTAssertGreaterThan(readN, 0)
    close(sock)

    let disconnectStart = ProcessInfo.processInfo.systemUptime
    var canceledDisconnectedJobID: String? = nil
    while ProcessInfo.processInfo.systemUptime - disconnectStart < 2.0 {
      let owned = try db.listOwnedJobs(ownerKeyID: "tenanta", limit: 10)
      if let found = owned.first(where: { $0.id != jobAID && $0.state == "canceled" }) {
        canceledDisconnectedJobID = found.id
        XCTAssertEqual(found.error, "client_disconnected")
        break
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
    XCTAssertNotNil(canceledDisconnectedJobID, "Queued job must auto-cancel on TCP client disconnect")

    // 3. 504 gateway_timeout preserves x_job_id so caller can poll /v1/jobs/{id} without resending!
    // (Note: Key A used 2 of 3 daily jobs so far: jobAID + canceledDisconnectedJobID; this is job #3.)
    let timeoutResp = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/chat/completions",
      apiKey: keyA.apiKey,
      jsonBody: [
        "model": "gemini-fast",
        "x_wait_timeout_seconds": 0.25,
        "messages": [["role": "user", "content": "SLOW_JOB_3"]],
      ]
    )
    XCTAssertEqual(timeoutResp.status, 504)
    let timeoutErr = try XCTUnwrap(try timeoutResp.json()["error"] as? [String: Any])
    XCTAssertEqual(timeoutErr["code"] as? String, "gateway_timeout")
    let preservedJobID = try XCTUnwrap(timeoutErr["x_job_id"] as? String)
    XCTAssertEqual(timeoutResp.headers["x-gemini-job-id"], preservedJobID)

    // Complete preservedJobID in background and fetch via GET /v1/jobs/{id}.
    try db.exec(
      "UPDATE jobs SET state='done', answer='Recovered after 504', actual_model='hydrogen', changed=? WHERE id=?",
      [.double(Date().timeIntervalSince1970), .text(preservedJobID)]
    )
    let recovered = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/jobs/\(preservedJobID)", apiKey: keyA.apiKey)
    XCTAssertEqual(recovered.status, 200)
    XCTAssertEqual(try recovered.json()["answer"] as? String, "Recovered after 504")

    // 4. Key A daily_job_quota = 3 is now exhausted -> 4th submission returns 429 key_quota_exceeded!
    let dailyExceeded = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyA.apiKey,
      jsonBody: ["kind": "ask", "prompt": "Over daily quota"]
    )
    XCTAssertEqual(dailyExceeded.status, 429)
    XCTAssertEqual(
      (try dailyExceeded.json()["error"] as? [String: Any])?["code"] as? String,
      "key_quota_exceeded"
    )

    // 5. Upstream quota circuit breaker (usage.json >=100%) + paused / blocked 503 + sanitized /v1/health & /v1/usage.
    let keyC = try APIKeyStore.createKey(
      in: fx.dataDir, keyID: "tenantc", rpmLimit: 50, maxConcurrentJobs: 3, dailyJobQuota: 50)
    let exhaustedUsage = UsageSnapshot(
      fetched_at: Date().timeIntervalSince1970,
      fetched_at_iso: "2026-12-29T00:00:00Z",
      mode: "active",
      interval_s: 60,
      updated_text: nil,
      credits_remaining: 0,
      items: [
        UsageLimitItem(
          label: "Current (5h)",
          window: "5h",
          percent_used: 100,
          percent_remaining: 0,
          reset_text: "Resets in 2h"
        )
      ],
      raw_texts: ["internal line /Users/demo_operator/private"],
      summary: "Current (5h) 100%"
    )
    try JSONEncoder().encode(exhaustedUsage).write(
      to: fx.dataDir.appendingPathComponent("usage.json"), options: .atomic)

    let upstreamBlocked = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyC.apiKey,
      jsonBody: ["kind": "ask", "prompt": "Should fail fast on upstream quota"]
    )
    XCTAssertEqual(upstreamBlocked.status, 429)
    XCTAssertEqual(
      (try upstreamBlocked.json()["error"] as? [String: Any])?["code"] as? String,
      "upstream_quota_exhausted"
    )

    // Check /v1/health and /v1/usage contain zero host paths or raw_texts.
    let healthResp = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/health", apiKey: keyC.apiKey)
    XCTAssertEqual(healthResp.status, 200)
    XCTAssertFalse(healthResp.text.contains(fx.dataDir.path))
    XCTAssertFalse(healthResp.text.contains("/Users/"))

    let usageResp = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/usage", apiKey: keyC.apiKey)
    XCTAssertEqual(usageResp.status, 200)
    XCTAssertFalse(usageResp.text.contains("/Users/demo_operator"))
    let upstreamGem = try XCTUnwrap(try usageResp.json()["upstream_gemini"] as? [String: Any])
    XCTAssertEqual(upstreamGem["quota_exhausted"] as? Bool, true)
    XCTAssertEqual(upstreamGem["credits_remaining"] as? Int, 0)

    // Pause marker -> 503 worker_paused; UI blocker -> 503 gemini_ui_blocked.
    try? FileManager.default.removeItem(at: fx.dataDir.appendingPathComponent("usage.json"))
    try Data().write(to: fx.dataDir.appendingPathComponent("paused"), options: .atomic)
    let pausedResp = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyC.apiKey,
      jsonBody: ["kind": "ask", "prompt": "While paused"]
    )
    XCTAssertEqual(pausedResp.status, 503)
    XCTAssertEqual(
      (try pausedResp.json()["error"] as? [String: Any])?["code"] as? String,
      "worker_paused"
    )

    try? FileManager.default.removeItem(at: fx.dataDir.appendingPathComponent("paused"))
    try JSONSerialization.data(withJSONObject: ["state": "need_one_gemini_window"]).write(
      to: fx.dataDir.appendingPathComponent("ready.json"), options: .atomic)
    let uiBlockedResp = try sendJSONHTTP(
      port: port,
      method: "POST",
      path: "/v1/jobs",
      apiKey: keyC.apiKey,
      jsonBody: ["kind": "ask", "prompt": "While UI blocked"]
    )
    XCTAssertEqual(uiBlockedResp.status, 503)
    XCTAssertEqual(
      (try uiBlockedResp.json()["error"] as? [String: Any])?["code"] as? String,
      "gemini_ui_blocked"
    )
  }

  // MARK: - 6. Hardening Regressions (P0/P1/P2 Blind-Review Security Fixes)

  private func sendVerbatimHTTP(
    host: String = "127.0.0.1",
    port: UInt16,
    rawPayload: Data,
    shutdownWrite: Bool = false,
    timeoutSeconds: Int = 5
  ) throws -> RawHTTPResponse {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Problem("socket failed") }
    defer { close(fd) }
    var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    _ = inet_pton(AF_INET, host, &addr.sin_addr)
    let rc = withUnsafePointer(to: &addr) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard rc == 0 else { throw Problem("connect failed errno=\(errno)") }
    try rawPayload.withUnsafeBytes { ptr in
      guard let base = ptr.baseAddress else { return }
      var sent = 0
      while sent < rawPayload.count {
        let n = Darwin.write(fd, base.advanced(by: sent), rawPayload.count - sent)
        if n <= 0 { throw Problem("write failed errno=\(errno)") }
        sent += n
      }
    }
    if shutdownWrite {
      _ = Darwin.shutdown(fd, SHUT_WR)
    }
    var raw = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
      let n = Darwin.read(fd, &buf, buf.count)
      if n > 0 {
        raw.append(contentsOf: buf[0..<n])
      } else if n == 0 {
        break
      } else {
        if errno == EINTR { continue }
        throw Problem("read failed errno=\(errno)")
      }
    }
    let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
    guard let range = raw.range(of: sep),
      let headStr = String(data: raw[..<range.lowerBound], encoding: .utf8)
    else {
      throw Problem("Malformed HTTP response")
    }
    let lines = headStr.components(separatedBy: "\r\n")
    let statusParts = (lines.first ?? "").split(separator: " ")
    guard statusParts.count >= 2, let status = Int(statusParts[1]) else {
      throw Problem("Invalid HTTP status line")
    }
    var respHeaders: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      respHeaders[k] = v
    }
    return RawHTTPResponse(status: status, headers: respHeaders, rawBody: Data(raw[range.upperBound...]))
  }

  func testChunkedOverflowTECLConflictDuplicateCLBareLFAndAuditSanitization() throws {
    let fx = try makeFixture()
    let key = try APIKeyStore.createKey(
      in: fx.dataDir, keyID: "sec-http", rpmLimit: 100, maxConcurrentJobs: 5, dailyJobQuota: 100)
    let (_, port) = try startTestServer(client: fx.client) { opts in
      opts.maxAuditLogBytes = 1024
    }

    // 1. P0-1: Chunked 7fffffffffffffff overflow must return 413 cleanly without crashing.
    let overflowReq =
      "POST /v1/jobs HTTP/1.1\r\n"
      + "Host: 127.0.0.1:\(port)\r\n"
      + "Authorization: Bearer \(key.apiKey)\r\n"
      + "Transfer-Encoding: chunked\r\n\r\n"
      + "7fffffffffffffff\r\n"
    let overflowResp = try sendVerbatimHTTP(port: port, rawPayload: Data(overflowReq.utf8))
    XCTAssertEqual(overflowResp.status, 413)

    // 2. P0-1: RFC 9112 §6.3 simultaneous Transfer-Encoding + Content-Length -> 400.
    let teClReq =
      "POST /v1/jobs HTTP/1.1\r\n"
      + "Host: 127.0.0.1:\(port)\r\n"
      + "Authorization: Bearer \(key.apiKey)\r\n"
      + "Transfer-Encoding: chunked\r\n"
      + "Content-Length: 5\r\n\r\n"
      + "0\r\n\r\n"
    let teClResp = try sendVerbatimHTTP(port: port, rawPayload: Data(teClReq.utf8))
    XCTAssertEqual(teClResp.status, 400)

    // 3. P0-1: Chunked final chunk without valid CRLF terminator or malformed trailer -> 400.
    let badFinalChunkReq =
      "POST /v1/jobs HTTP/1.1\r\n"
      + "Host: 127.0.0.1:\(port)\r\n"
      + "Authorization: Bearer \(key.apiKey)\r\n"
      + "Transfer-Encoding: chunked\r\n\r\n"
      + "0\r\nXX"
    let badFinalResp = try sendVerbatimHTTP(
      port: port, rawPayload: Data(badFinalChunkReq.utf8), shutdownWrite: true)
    XCTAssertEqual(badFinalResp.status, 400)

    let badTrailerReq =
      "POST /v1/jobs HTTP/1.1\r\n"
      + "Host: 127.0.0.1:\(port)\r\n"
      + "Authorization: Bearer \(key.apiKey)\r\n"
      + "Transfer-Encoding: chunked\r\n\r\n"
      + "0\r\nnot-a-valid-trailer\r\n\r\n"
    let badTrailerResp = try sendVerbatimHTTP(port: port, rawPayload: Data(badTrailerReq.utf8))
    XCTAssertEqual(badTrailerResp.status, 400)

    // 4. P2-3: Duplicate Content-Length header -> 400.
    let dupCLReq =
      "POST /v1/jobs HTTP/1.1\r\n"
      + "Host: 127.0.0.1:\(port)\r\n"
      + "Authorization: Bearer \(key.apiKey)\r\n"
      + "Content-Length: 2\r\n"
      + "Content-Length: 2\r\n\r\n"
      + "{}"
    let dupCLResp = try sendVerbatimHTTP(port: port, rawPayload: Data(dupCLReq.utf8))
    XCTAssertEqual(dupCLResp.status, 400)

    // 5. P2-3: Bare LF inside request line / headers -> 400.
    let bareLFReq =
      "GET /healthz HTTP/1.1\nHost: 127.0.0.1:\(port)\r\n\r\n"
    let bareLFResp = try sendVerbatimHTTP(port: port, rawPayload: Data(bareLFReq.utf8))
    XCTAssertEqual(bareLFResp.status, 400)

    // 6. P2-3: Audit log strips control chars and rotates when exceeding maxAuditLogBytes.
    for i in 0..<25 {
      _ = try sendJSONHTTP(
        port: port, method: "GET", path: "/v1/unknown-\(i)%0Ainjected", apiKey: key.apiKey)
    }
    let logURL = fx.dataDir.appendingPathComponent("api-gateway.log")
    let backupURL = fx.dataDir.appendingPathComponent("api-gateway.log.1")
    XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path), "Expected audit log rotation")
    let logContent = try String(contentsOf: logURL, encoding: .utf8)
    for line in logContent.split(separator: "\n") {
      XCTAssertTrue(line.hasPrefix("["), "Every audit log line must start with timestamp, no injected lines")
    }
  }

  func testXFFSpoofingIgnoredByDefaultTrustProxyUsesRightmostAndFail2BanIsBounded() throws {
    let fx = try makeFixture()
    let keyRestricted = try APIKeyStore.createKey(
      in: fx.dataDir, keyID: "cidr-key", allowedCIDRs: ["198.51.100.0/24"], rpmLimit: 50)

    // 1. Default (trustProxy = false): spoofed X-Forwarded-For matching allowed CIDR MUST be ignored!
    let (_, portDefault) = try startTestServer(client: fx.client)
    let spoofDenied = try sendJSONHTTP(
      port: portDefault,
      method: "GET",
      path: "/v1/models",
      apiKey: keyRestricted.apiKey,
      headers: [("X-Forwarded-For", "198.51.100.42")]
    )
    XCTAssertEqual(spoofDenied.status, 403)
    XCTAssertEqual(
      (try spoofDenied.json()["error"] as? [String: Any])?["code"] as? String, "ip_not_allowed")

    // Spoofing random leftmost XFF on repeated auth failures must NOT evade Fail2Ban for real peerIP 127.0.0.1!
    for idx in 1...4 {
      let r = try sendJSONHTTP(
        port: portDefault,
        method: "GET",
        path: "/v1/models",
        apiKey: "gw_sk_cidr-key_wrongsecret\(idx)000000000",
        headers: [("X-Forwarded-For", "203.0.113.\(idx)")]
      )
      XCTAssertEqual(r.status, 401)
    }
    // 5th failure overall from 127.0.0.1 (1 CIDR denial + 4 bad secrets) -> now banned even with fresh spoofed XFF!
    let banned = try sendJSONHTTP(
      port: portDefault,
      method: "GET",
      path: "/v1/models",
      apiKey: keyRestricted.apiKey,
      headers: [("X-Forwarded-For", "203.0.113.99")]
    )
    XCTAssertEqual(banned.status, 403)
    XCTAssertEqual(
      (try banned.json()["error"] as? [String: Any])?["code"] as? String, "ip_temporarily_banned")

    // 2. Opt-in trustProxy = true: merges multiple X-Forwarded-For headers and uses rightmost IP only.
    let (_, portProxy) = try startTestServer(client: fx.client) { opts in
      opts.trustProxy = true
    }
    // Spoofed leftmost 198.51.100.42, real rightmost 203.0.113.7 -> denied!
    let proxyLeftSpoof = try sendJSONHTTP(
      port: portProxy,
      method: "GET",
      path: "/v1/models",
      apiKey: keyRestricted.apiKey,
      headers: [
        ("X-Forwarded-For", "198.51.100.42"),
        ("X-Forwarded-For", "203.0.113.7"),
      ]
    )
    XCTAssertEqual(proxyLeftSpoof.status, 403)
    // Rightmost 198.51.100.42 -> allowed!
    let proxyRightAllow = try sendJSONHTTP(
      port: portProxy,
      method: "GET",
      path: "/v1/models",
      apiKey: keyRestricted.apiKey,
      headers: [
        ("X-Forwarded-For", "203.0.113.7"),
        ("X-Forwarded-For", "198.51.100.42"),
      ]
    )
    XCTAssertEqual(proxyRightAllow.status, 200)

    // 3. P0-2: IPFail2Ban capacity limit & lazy expiry pruning.
    let f2b = IPFail2Ban(windowSeconds: 10, maxFailures: 2, banSeconds: 20, maxEntries: 32)
    for i in 0..<120 {
      f2b.recordFailure("203.0.113.\(i % 250)", now: 100.0 + Double(i) * 0.01)
    }
    XCTAssertLessThanOrEqual(f2b.trackedEntryCount, 32)
    // Advance past windowSeconds -> expired failure entries lazily pruned.
    XCTAssertFalse(f2b.isBanned("203.0.113.1", now: 500.0))
    for i in 0..<70 {
      _ = f2b.isBanned("198.51.100.\(i)", now: 500.0)
    }
    XCTAssertEqual(f2b.trackedEntryCount, 0)
  }

  func testSlowlorisDeadlineConnectionCapSSEConnectionCloseAndReplayDisconnect() throws {
    let fx = try makeFixture()
    let key = try APIKeyStore.createKey(
      in: fx.dataDir, keyID: "conn-key", rpmLimit: 100, maxConcurrentJobs: 5, dailyJobQuota: 100)
    let (_, port) = try startTestServer(client: fx.client) { opts in
      opts.readTimeoutSeconds = 0.5
      opts.maxTotalConnections = 2
    }

    // 1. P1-1: Slowloris trickle (1 byte every 150ms) must hit 408 within total read deadline.
    let slowFD = socket(AF_INET, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(slowFD, 0)
    defer { close(slowFD) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
    XCTAssertEqual(
      withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.connect(slowFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }, 0)
    var rcvTV = timeval(tv_sec: 3, tv_usec: 0)
    _ = setsockopt(slowFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    _ = setsockopt(slowFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    let slowStart = ProcessInfo.processInfo.systemUptime
    for ch in Array("GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n".utf8) {
      var b = ch
      let w = Darwin.write(slowFD, &b, 1)
      if w <= 0 { break }
      Thread.sleep(forTimeInterval: 0.12)
      if ProcessInfo.processInfo.systemUptime - slowStart > 0.9 { break }
    }
    var slowRespBuf = [UInt8](repeating: 0, count: 1024)
    let slowN = Darwin.read(slowFD, &slowRespBuf, slowRespBuf.count)
    let slowText = slowN > 0 ? String(decoding: slowRespBuf[0..<slowN], as: UTF8.self) : ""
    XCTAssertTrue(slowText.contains("408 Request Timeout"), "Slowloris must hit 408; got: \(slowText)")

    // 2. P1-1: Global accept() connection cap (= 2) rejects 3rd concurrent socket with 503.
    func openHeldSocket() -> Int32 {
      let fd = socket(AF_INET, SOCK_STREAM, 0)
      var a = addr
      _ = withUnsafePointer(to: &a) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      return fd
    }
    let h1 = openHeldSocket()
    let h2 = openHeldSocket()
    defer {
      close(h1)
      close(h2)
    }
    // Give accept loop a moment to admit h1 and h2.
    Thread.sleep(forTimeInterval: 0.08)
    let busyResp = try sendJSONHTTP(port: port, method: "GET", path: "/healthz")
    XCTAssertEqual(busyResp.status, 503)
    XCTAssertEqual(
      (try busyResp.json()["error"] as? [String: Any])?["code"] as? String, "server_busy")
    close(h1)
    close(h2)
    Thread.sleep(forTimeInterval: 0.1)

    // 3. P1-3 & P2-4: SSE returns Connection: close, AND disconnecting an idempotent replay does NOT cancel the shared job!
    let db = try QueueStore(inDataDir: fx.dataDir)
    let idem = "replay-disconnect-guard-1"
    let sharedBody = try JSONSerialization.data(withJSONObject: [
      "model": "gemini-fast",
      "stream": true,
      "messages": [["role": "user", "content": "Shared replay job"]],
    ])
    // First caller submits with X-Cancel-On-Disconnect: false so job stays queued.
    let s1 = openHeldSocket()
    defer { close(s1) }
    let req1 =
      "POST /v1/chat/completions HTTP/1.1\r\n"
      + "Host: 127.0.0.1:\(port)\r\n"
      + "Authorization: Bearer \(key.apiKey)\r\n"
      + "Idempotency-Key: \(idem)\r\n"
      + "X-Cancel-On-Disconnect: false\r\n"
      + "Content-Type: application/json\r\n"
      + "Content-Length: \(sharedBody.count)\r\n\r\n"
    var pkt1 = Data(req1.utf8)
    pkt1.append(sharedBody)
    _ = pkt1.withUnsafeBytes { Darwin.write(s1, $0.baseAddress!, pkt1.count) }
    var headBuf1 = [UInt8](repeating: 0, count: 1024)
    let n1 = Darwin.read(s1, &headBuf1, headBuf1.count)
    let headText1 = String(decoding: headBuf1[0..<max(0, n1)], as: UTF8.self)
    XCTAssertTrue(headText1.lowercased().contains("connection: close"), "SSE must use Connection: close")
    close(s1)

    // Second caller replays the same Idempotency-Key (default cancel-on-disconnect=true) and disconnects abruptly!
    let s2 = openHeldSocket()
    let req2 =
      "POST /v1/chat/completions HTTP/1.1\r\n"
      + "Host: 127.0.0.1:\(port)\r\n"
      + "Authorization: Bearer \(key.apiKey)\r\n"
      + "Idempotency-Key: \(idem)\r\n"
      + "Content-Type: application/json\r\n"
      + "Content-Length: \(sharedBody.count)\r\n\r\n"
    var pkt2 = Data(req2.utf8)
    pkt2.append(sharedBody)
    _ = pkt2.withUnsafeBytes { Darwin.write(s2, $0.baseAddress!, pkt2.count) }
    var headBuf2 = [UInt8](repeating: 0, count: 1024)
    let n2 = Darwin.read(s2, &headBuf2, headBuf2.count)
    let headText2 = String(decoding: headBuf2[0..<max(0, n2)], as: UTF8.self)
    XCTAssertTrue(headText2.lowercased().contains("x-idempotent-replayed: true"))
    close(s2)

    Thread.sleep(forTimeInterval: 0.45)
    let owned = try db.listOwnedJobs(ownerKeyID: "conn-key", limit: 10)
    XCTAssertEqual(owned.count, 1)
    XCTAssertEqual(owned[0].state, "queued", "Disconnecting a replayed SSE connection must NOT cancel shared job")
  }

  func testQueueStoreSteadyStateZeroWriteLockMarkedScriptSessionBlockRedactorAndRegistryFailClosed() throws {
    let fx = try makeFixture()
    let dbURL = fx.dataDir.appendingPathComponent("queue.sqlite")

    // 1. P1-2: Steady-state QueueStore.init performs zero write operations (succeeds while another conn holds BEGIN IMMEDIATE).
    let writer = try QueueStore(at: dbURL)
    let uv = QueueStore.intValue(try writer.query("PRAGMA user_version").first?["user_version"])
    XCTAssertEqual(uv, 2)
    try writer.exec("BEGIN IMMEDIATE")
    let t0 = ProcessInfo.processInfo.systemUptime
    let reader = try QueueStore(at: dbURL)
    let elapsed = ProcessInfo.processInfo.systemUptime - t0
    XCTAssertLessThan(elapsed, 0.5, "Steady-state QueueStore.init must not wait for write lock")
    _ = try reader.query("SELECT COUNT(*) AS c FROM jobs")
    try writer.exec("COMMIT")

    // 2. P1-4: Non-local owner sessions hard-block # gemini-worker:run even when autoRunMarkedScripts is enabled.
    var yoloRules = ApprovalRules()
    yoloRules.autoAllowAllCommands = true
    yoloRules.autoRunMarkedScripts = true
    yoloRules.autoApproveMarkedScripts = true
    XCTAssertTrue(yoloRules.autoApprovesUnderYolo("echo hi", isLocalScript: true, ownerKeyID: "local"))
    XCTAssertFalse(yoloRules.autoApprovesUnderYolo("echo hi", isLocalScript: true, ownerKeyID: "ext-key"))

    try writer.exec(
      """
      INSERT INTO jobs(id, created, changed, state, request, conversation, owner_key_id)
      VALUES('extjob1', 1, 2, 'done', '{}', 'sidebar.conversation.ext1', 'ext-key'),
            ('locjob1', 1, 2, 'done', '{}', 'sidebar.conversation.loc1', 'local')
      """
    )
    XCTAssertTrue(
      QueueStore.isMarkedScriptBlockedForSession(
        conversationID: "sidebar.conversation.ext1", inDataDir: fx.dataDir))
    XCTAssertFalse(
      QueueStore.isMarkedScriptBlockedForSession(
        conversationID: "sidebar.conversation.loc1", inDataDir: fx.dataDir))
    XCTAssertFalse(
      QueueStore.isMarkedScriptBlockedForSession(conversationID: nil, inDataDir: fx.dataDir))
    try writer.exec(
      """
      INSERT INTO jobs(id, created, changed, state, request, conversation, owner_key_id)
      VALUES('extrun1', 3, 4, 'running', '{}', NULL, 'ext-key')
      """
    )
    XCTAssertTrue(
      QueueStore.isMarkedScriptBlockedForSession(conversationID: nil, inDataDir: fx.dataDir),
      "Unknown conversation must fail-closed while any non-local job is in-flight")

    // 3. P1-5: SecretRedactor underscore / trailing-dash boundary + GatewayRedactor space-containing paths.
    let underscoredKey = "prefix_gw_sk_team-a_abcDEF0123456789-_"
    let trailingDashKey = "token=gw_sk_team-a_abcDEF0123456789-"
    XCTAssertEqual(SecretRedactor.detectBlockedOutboundSecret(in: underscoredKey), "worker_api_key")
    XCTAssertEqual(SecretRedactor.detectBlockedOutboundSecret(in: trailingDashKey), "worker_api_key")
    XCTAssertFalse(SecretRedactor.redactForLogs(underscoredKey).contains("abcDEF0123456789"))
    XCTAssertFalse(SecretRedactor.redactForLogs(trailingDashKey).contains("abcDEF0123456789"))

    let spacedPathMsg =
      "Failed at /Users/alice/Library/Application Support/Gemini Worker/queue.sqlite and /Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker and /tmp/My Custom Data/api-keys.json"
    let sanitized = GatewayRedactor.sanitizeText(spacedPathMsg, extraPaths: ["/tmp/My Custom Data"])
    XCTAssertFalse(sanitized.contains("Application Support"))
    XCTAssertFalse(sanitized.contains("Gemini Worker"))
    XCTAssertFalse(sanitized.contains("Worker.app"))
    XCTAssertFalse(sanitized.contains("My Custom Data"))
    XCTAssertTrue(sanitized.contains("[REDACTED:path]"))

    // 4. P2-1: Corrupt api-keys.json fails closed (never falls back to stale cached registry) and recovers when repaired.
    let minted = try APIKeyStore.createKey(in: fx.dataDir, keyID: "reg-key", rpmLimit: 50)
    let (_, port) = try startTestServer(client: fx.client)
    let okBefore = try sendJSONHTTP(port: port, method: "GET", path: "/v1/models", apiKey: minted.apiKey)
    XCTAssertEqual(okBefore.status, 200)

    let regURL = APIKeyStore.registryURL(in: fx.dataDir)
    let backupBytes = try Data(contentsOf: regURL)
    try Data("{corrupt_json".utf8).write(to: regURL, options: .atomic)
    let failClosedResp = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/models", apiKey: minted.apiKey)
    XCTAssertEqual(failClosedResp.status, 401, "Corrupt api-keys.json must fail-closed, not reuse stale cache")
    let logText = try String(contentsOf: fx.dataDir.appendingPathComponent("api-gateway.log"), encoding: .utf8)
    XCTAssertTrue(logText.contains("registry_load_failed"))

    try backupBytes.write(to: regURL, options: .atomic)
    let okAfterRepair = try sendJSONHTTP(
      port: port, method: "GET", path: "/v1/models", apiKey: minted.apiKey)
    XCTAssertEqual(okAfterRepair.status, 200)
  }

  func testAPIKeyRequireCallbackRoundTripPreservedAcrossCreateAndRevoke() throws {
    let fx = try makeFixture()
    let regURL = APIKeyStore.registryURL(in: fx.dataDir)

    // Seed a Go-compatible api-keys.json containing a key with "require_callback": true
    // and a legacy key omitting "require_callback".
    let saltA = "0123456789abcdef0123456789abcdef"
    let digestA = APIKeyStore.computeSecretDigest(salt: saltA, secret: "SecretValueAlpha0123456789")
    let saltB = "fedcba9876543210fedcba9876543210"
    let digestB = APIKeyStore.computeSecretDigest(salt: saltB, secret: "SecretValueBeta01234567890")
    let seededJSON = """
    {
      "version": 1,
      "keys": [
        {
          "key_id": "guarded-key",
          "label": "Guarded Local Jobs",
          "salt": "\(saltA)",
          "secret_sha256": "\(digestA)",
          "scopes": ["jobs", "usage:read"],
          "allowed_cidrs": ["127.0.0.1/32", "::1/128"],
          "rpm_limit": 20,
          "max_concurrent_jobs": 15,
          "daily_job_quota": 200,
          "daily_media_quota": 0,
          "require_callback": true,
          "enabled": true,
          "created_at": 1767225600,
          "expires_at": null,
          "revoked_at": null
        },
        {
          "key_id": "legacy-key",
          "label": "Legacy Key Without Field",
          "salt": "\(saltB)",
          "secret_sha256": "\(digestB)",
          "scopes": ["chat"],
          "allowed_cidrs": ["127.0.0.1/32"],
          "rpm_limit": 20,
          "max_concurrent_jobs": 3,
          "daily_job_quota": 200,
          "daily_media_quota": 30,
          "enabled": true,
          "created_at": 1767225600,
          "expires_at": null,
          "revoked_at": null
        }
      ]
    }
    """
    try Data(seededJSON.utf8).write(to: regURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: regURL.path)

    // 1. Verify initial decode + publicSummary.
    let initial = try APIKeyStore.loadRegistry(in: fx.dataDir)
    let guardedInit = try XCTUnwrap(initial.keys.first { $0.key_id == "guarded-key" })
    let legacyInit = try XCTUnwrap(initial.keys.first { $0.key_id == "legacy-key" })
    XCTAssertEqual(guardedInit.require_callback, true)
    XCTAssertEqual(guardedInit.publicSummary["require_callback"] as? Bool, true)
    XCTAssertNil(legacyInit.require_callback)
    XCTAssertEqual(legacyInit.publicSummary["require_callback"] as? Bool, false)

    // 2. Swift createKey (both default and requireCallback: true) and revokeKey write back api-keys.json.
    let createdDefault = try APIKeyStore.createKey(in: fx.dataDir, keyID: "swift-default")
    XCTAssertNil(createdDefault.record.require_callback)
    XCTAssertEqual(createdDefault.record.publicSummary["require_callback"] as? Bool, false)

    let createdGuarded = try APIKeyStore.createKey(
      in: fx.dataDir,
      keyID: "swift-guarded",
      scopes: ["jobs"],
      requireCallback: true
    )
    XCTAssertEqual(createdGuarded.record.require_callback, true)
    XCTAssertEqual(createdGuarded.record.publicSummary["require_callback"] as? Bool, true)

    let revoked = try APIKeyStore.revokeKey(keyID: "legacy-key", in: fx.dataDir)
    XCTAssertNil(revoked.require_callback)

    // 3. Re-load from disk and inspect raw JSON: guarded-key and swift-guarded MUST retain "require_callback": true!
    let reloaded = try APIKeyStore.loadRegistry(in: fx.dataDir)
    let guardedAfter = try XCTUnwrap(reloaded.keys.first { $0.key_id == "guarded-key" })
    let swiftGuardedAfter = try XCTUnwrap(reloaded.keys.first { $0.key_id == "swift-guarded" })
    let swiftDefaultAfter = try XCTUnwrap(reloaded.keys.first { $0.key_id == "swift-default" })
    XCTAssertEqual(guardedAfter.require_callback, true)
    XCTAssertEqual(swiftGuardedAfter.require_callback, true)
    XCTAssertNil(swiftDefaultAfter.require_callback)

    let rawData = try Data(contentsOf: regURL)
    let rawRoot = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawData) as? [String: Any])
    let rawKeys = try XCTUnwrap(rawRoot["keys"] as? [[String: Any]])
    let rawGuarded = try XCTUnwrap(rawKeys.first { ($0["key_id"] as? String) == "guarded-key" })
    let rawSwiftGuarded = try XCTUnwrap(rawKeys.first { ($0["key_id"] as? String) == "swift-guarded" })
    let rawSwiftDefault = try XCTUnwrap(rawKeys.first { ($0["key_id"] as? String) == "swift-default" })
    XCTAssertEqual(rawGuarded["require_callback"] as? Bool, true)
    XCTAssertEqual(rawSwiftGuarded["require_callback"] as? Bool, true)
    XCTAssertNil(rawSwiftDefault["require_callback"])
  }
}
