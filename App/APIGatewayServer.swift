import Darwin
import Foundation

// MARK: - Legacy Phase 1 Opt-In Loopback-Only OpenAI & Async Jobs HTTP API Gateway
//
// DEPRECATED (P2 Milestone 1): Superseded by the pure-Go gateway module under `gateway/`
// (`gemini-worker-gateway`), which provides native HTTP Range 206 media streaming, multimodal
// image/video endpoints, dual-pool SQLite WAL zero-write-lock reads, and graceful SIGTERM drain.
//
// Retained temporarily as an explicit opt-in CLI fallback only (`GeminiWorker api-gateway`).
// Default-off invariant: `Gemini Worker.app` and `GeminiWorker mcp` open zero HTTP ports so
// 127.0.0.1:18489 never conflicts with `gemini-worker-gateway`. Planned for removal after P2 soak.

struct APIGatewayOptions {
  var host: String = "127.0.0.1"
  var port: UInt16 = 18489
  var allowedOrigins: Set<String> = []
  var trustProxy: Bool = false
  var maxBodyBytes: Int = 1024 * 1024
  var maxShortRequests: Int = 16
  var maxLongConnections: Int = 48
  var maxTotalConnections: Int? = nil
  var readTimeoutSeconds: TimeInterval = 15
  var waitTimeoutSeconds: TimeInterval = 300
  var keepaliveIntervalSeconds: TimeInterval = 12
  var maxAuditLogBytes: UInt64 = 5 * 1024 * 1024
}

struct GatewayModelSpec {
  let openAIID: String
  let internalModel: String
  let defaultThinking: String?
  let tierKey: String
}

enum APIGatewayModelCatalog {
  static let phase2MediaAliases: Set<String> = [
    "gemini-image", "image", "gemini-video", "video",
  ]

  private static func configuredExtraModels(client: WorkerClient) -> [String] {
    var extras: [String] = []
    var seen: Set<String> = []
    if let cfg = try? client.loadSettings(), let custom = cfg["custom_models"] as? [String] {
      for item in custom {
        let slug = normalizeModelSlug(item)
        if !slug.isEmpty, slug.count <= 64, !WorkerClient.builtInModels.contains(slug),
          seen.insert(slug).inserted
        {
          extras.append(slug)
        }
      }
    }
    if let snap = client.runnerSnapshot(), let avail = snap["available_models"] as? [String] {
      for item in avail {
        let slug = normalizeModelSlug(item)
        if !slug.isEmpty, slug.count <= 64, !WorkerClient.builtInModels.contains(slug),
          seen.insert(slug).inserted
        {
          extras.append(slug)
        }
      }
    }
    return extras
  }

  static func listModels(client: WorkerClient) -> [[String: Any]] {
    let createdTS: Int64 = 1_767_225_600
    let baseCapabilities: [String: Any] = [
      "chat": true,
      "vision_input": false,
      "streaming_keepalive": true,
      "pseudo_streaming": true,
      "max_prompt_chars": 24000,
    ]
    var items: [[String: Any]] = [
      [
        "id": "gemini-thinking",
        "object": "model",
        "created": createdTS,
        "owned_by": "gemini-worker-mcp",
        "x_capabilities": baseCapabilities,
      ],
      [
        "id": "gemini-pro",
        "object": "model",
        "created": createdTS,
        "owned_by": "gemini-worker-mcp",
        "x_capabilities": baseCapabilities,
      ],
      [
        "id": "gemini-fast",
        "object": "model",
        "created": createdTS,
        "owned_by": "gemini-worker-mcp",
        "x_capabilities": baseCapabilities,
      ],
      [
        "id": "gemini-auto",
        "object": "model",
        "created": createdTS,
        "owned_by": "gemini-worker-mcp",
        "x_capabilities": baseCapabilities,
      ],
    ]
    let reserved = Set(["gemini-thinking", "gemini-pro", "gemini-fast", "gemini-auto", "thinking", "pro", "fast"])
    for extra in configuredExtraModels(client: client) {
      let id = extra.hasPrefix("gemini-") ? extra : "gemini-\(extra)"
      guard !reserved.contains(id), !reserved.contains(extra) else { continue }
      items.append([
        "id": id,
        "object": "model",
        "created": createdTS,
        "owned_by": "gemini-worker-mcp",
        "x_capabilities": baseCapabilities,
      ])
    }
    return items
  }

  enum ModelResolveError: Error {
    case unsupportedPhase2Media(String)
    case modelNotFound(String)
  }

  static func resolveModel(raw: String?, client: WorkerClient) throws -> GatewayModelSpec {
    let trimmed = (raw ?? "gemini-thinking").trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    guard !lower.isEmpty else {
      throw ModelResolveError.modelNotFound("")
    }
    if phase2MediaAliases.contains(lower) {
      throw ModelResolveError.unsupportedPhase2Media(trimmed)
    }

    let extras = Set(configuredExtraModels(client: client))
    switch lower {
    case "gemini-thinking", "thinking", "neon", "gemini-neon", "argon", "gemini-argon", "4 neon", "4 argon":
      let internalSlug = extras.contains("thinking") ? "thinking" : "neon"
      return GatewayModelSpec(
        openAIID: "gemini-thinking", internalModel: internalSlug, defaultThinking: nil,
        tierKey: "thinking")
    case "gemini-pro", "pro", "carbon", "gemini-carbon", "4 carbon":
      let internalSlug = extras.contains("pro") ? "pro" : "carbon"
      return GatewayModelSpec(
        openAIID: "gemini-pro", internalModel: internalSlug, defaultThinking: nil,
        tierKey: "pro")
    case "gemini-fast", "fast", "hydrogen", "gemini-hydrogen", "helium", "gemini-helium", "4 hydrogen", "4 helium":
      let internalSlug = extras.contains("fast") ? "fast" : "hydrogen"
      return GatewayModelSpec(
        openAIID: "gemini-fast", internalModel: internalSlug, defaultThinking: nil,
        tierKey: "fast")
    case "gemini-auto", "auto", "flash-lite", "flash_lite", "gemini-flash-lite", "helium-low":
      return GatewayModelSpec(
        openAIID: "gemini-auto", internalModel: "auto", defaultThinking: nil,
        tierKey: "auto")
    default:
      let slug = normalizeModelSlug(lower)
      if extras.contains(slug) {
        let openAIID = slug.hasPrefix("gemini-") ? slug : "gemini-\(slug)"
        return GatewayModelSpec(
          openAIID: openAIID, internalModel: slug, defaultThinking: nil, tierKey: slug)
      }
      throw ModelResolveError.modelNotFound(trimmed)
    }
  }

  static func classifyActualModel(
    requestedOpenAIModel: String,
    internalRequestedModel: String?,
    actualRawModel: String?
  ) -> (actualOpenAIModel: String, downgraded: Bool) {
    let reqLower = requestedOpenAIModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let reqTier = canonicalTier(for: reqLower) ?? canonicalTier(for: internalRequestedModel ?? "") ?? reqLower

    guard let rawAct = actualRawModel?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawAct.isEmpty,
      rawAct.lowercased() != "unknown"
    else {
      return (requestedOpenAIModel, false)
    }

    if rawAct.lowercased().hasPrefix("google-flow:") {
      return (rawAct, false)
    }

    let actTier = canonicalTier(for: rawAct) ?? normalizeModelSlug(rawAct)
    let actOpenAI = openAIName(forTier: actTier, fallbackRaw: rawAct)
    if reqTier == "auto" {
      return (actOpenAI, false)
    }
    if actTier == reqTier {
      return (requestedOpenAIModel, false)
    }
    return (actOpenAI, true)
  }

  private static func canonicalTier(for raw: String) -> String? {
    let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !lower.isEmpty else { return nil }
    let slug = normalizeModelSlug(lower)
    switch lower {
    case "gemini-thinking", "thinking", "neon", "gemini-neon", "argon", "gemini-argon":
      return "thinking"
    case "gemini-pro", "pro", "carbon", "gemini-carbon":
      return "pro"
    case "gemini-fast", "fast", "hydrogen", "gemini-hydrogen", "helium", "gemini-helium":
      return "fast"
    case "gemini-auto", "auto", "flash-lite", "flash_lite", "gemini-flash-lite", "helium-low":
      return "auto"
    default:
      switch slug {
      case "neon", "thinking": return "thinking"
      case "carbon", "pro": return "pro"
      case "hydrogen", "fast": return "fast"
      case "auto": return "auto"
      default: return slug.isEmpty ? nil : slug
      }
    }
  }

  private static func openAIName(forTier tier: String, fallbackRaw: String) -> String {
    switch tier {
    case "thinking": return "gemini-thinking"
    case "pro": return "gemini-pro"
    case "fast": return "gemini-fast"
    case "auto": return "gemini-auto"
    default:
      let clean = normalizeModelSlug(fallbackRaw)
      if clean.isEmpty { return fallbackRaw }
      return clean.hasPrefix("gemini-") ? clean : "gemini-\(clean)"
    }
  }
}

// MARK: - Token Estimator & Transcript Assembler

enum APIGatewayPromptBuilder {
  struct AssembledChatPrompt {
    let prompt: String
    let parentJobID: String?
    let requestedModelSpec: GatewayModelSpec
    let stream: Bool
    let ignoredParameters: [String]
    let idempotencyKey: String?
    let waitTimeoutOverride: TimeInterval?
    let canonicalPayloadHash: String
  }

  static let forbiddenTopLevelFields: Set<String> = [
    "mode", "project", "folder", "output_dir", "image_output_directory",
    "video_output_directory", "attachments", "attach", "files", "work_scope", "cancel_file",
  ]

  static let toleratedIgnoredChatFields: Set<String> = [
    "temperature", "top_p", "max_tokens", "max_completion_tokens",
    "presence_penalty", "frequency_penalty", "logit_bias", "logprobs",
    "top_logprobs", "seed", "stop", "user", "stream_options",
    "parallel_tool_calls", "service_tier", "store", "metadata", "reasoning_effort",
  ]

  static func estimateTokens(_ text: String) -> Int {
    guard !text.isEmpty else { return 0 }
    var estimate: Double = 0
    for scalar in text.unicodeScalars {
      if scalar.value <= 0x7F {
        estimate += 0.25
      } else {
        estimate += 0.6
      }
    }
    return max(1, Int(ceil(estimate)))
  }

  static func splitUTF8Chunks(_ text: String, targetChars: Int = 1024) -> [String] {
    guard !text.isEmpty else { return [] }
    let step = max(1, targetChars)
    var chunks: [String] = []
    var start = text.startIndex
    while start < text.endIndex {
      let end = text.index(start, offsetBy: step, limitedBy: text.endIndex) ?? text.endIndex
      chunks.append(String(text[start..<end]))
      start = end
    }
    return chunks
  }

  static func isJSONBool(_ raw: Any) -> Bool {
    CFGetTypeID(raw as CFTypeRef) == CFBooleanGetTypeID()
  }

  static func asStrictInt(_ raw: Any) -> Int? {
    guard !isJSONBool(raw) else { return nil }
    if let i = raw as? Int { return i }
    if let i64 = raw as? Int64 { return Int(i64) }
    if let num = raw as? NSNumber {
      let d = num.doubleValue
      if d.isFinite && floor(d) == d && d >= Double(Int.min) && d <= Double(Int.max) {
        return num.intValue
      }
    }
    return nil
  }

  static func asStrictDouble(_ raw: Any) -> Double? {
    guard !isJSONBool(raw) else { return nil }
    if let d = raw as? Double, d.isFinite { return d }
    if let i = raw as? Int { return Double(i) }
    if let num = raw as? NSNumber, num.doubleValue.isFinite { return num.doubleValue }
    return nil
  }

  static func validateIdempotencyKey(_ raw: String?) throws -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard
      trimmed.count <= 128,
      trimmed.range(of: #"^[A-Za-z0-9._:-]{1,128}$"#, options: .regularExpression) != nil
    else {
      throw GatewayHTTPError.badRequest(
        code: "invalid_idempotency_key",
        param: "Idempotency-Key",
        message: "Idempotency-Key must be 1–128 characters matching [A-Za-z0-9._:-]."
      )
    }
    return trimmed
  }

  static func validatePromptSafety(_ text: String, param: String) throws {
    if text.contains("\0") {
      throw GatewayHTTPError.badRequest(
        code: "invalid_prompt",
        param: param,
        message: "Prompt text must not contain NUL bytes."
      )
    }
    if let secretLabel = SecretRedactor.detectBlockedOutboundSecret(in: text) {
      throw GatewayHTTPError.badRequest(
        code: "secret_in_prompt",
        param: param,
        message:
          "Outbound prompt contains a blocked credential (\(secretLabel)). Remove private keys or Gemini Worker keys before sending."
      )
    }
    if let directive = PromptDirectiveGuard.detectForbiddenDirective(in: text) {
      throw GatewayHTTPError.badRequest(
        code: "forbidden_directive",
        param: param,
        message: "Protocol execution directive '\(directive)' is strictly forbidden on the HTTP API Gateway."
      )
    }
  }

  static func extractMessageText(_ rawContent: Any?, param: String) throws -> String {
    if let str = rawContent as? String {
      try validatePromptSafety(str, param: param)
      return str.replacingOccurrences(of: "\r\n", with: "\n")
    }
    if let parts = rawContent as? [Any] {
      var segments: [String] = []
      for item in parts {
        guard let part = item as? [String: Any],
          let partType = (part["type"] as? String)?.lowercased()
        else {
          throw GatewayHTTPError.badRequest(
            code: "invalid_message_content",
            param: param,
            message: "Each content block must be an object with a string 'type'."
          )
        }
        if partType == "text" {
          guard let txt = part["text"] as? String else {
            throw GatewayHTTPError.badRequest(
              code: "invalid_message_content",
              param: param,
              message: "Text content part requires a string 'text' field."
            )
          }
          try validatePromptSafety(txt, param: param)
          segments.append(txt.replacingOccurrences(of: "\r\n", with: "\n"))
        } else if partType == "file" || partType == "local_file" || part["path"] != nil
          || part["file_path"] != nil
        {
          throw GatewayHTTPError.badRequest(
            code: "forbidden_parameter",
            param: param,
            message: "Local file attachments and paths are strictly forbidden on the HTTP API Gateway."
          )
        } else if partType == "image_url" || partType == "input_image" {
          if let imgObj = part["image_url"] as? [String: Any],
            let urlStr = (imgObj["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            urlStr.lowercased().hasPrefix("file:") || urlStr.hasPrefix("/") || urlStr.hasPrefix("~/")
          {
            throw GatewayHTTPError.badRequest(
              code: "forbidden_parameter",
              param: param,
              message: "Local filesystem URLs and paths are strictly forbidden on the HTTP API Gateway."
            )
          }
          throw GatewayHTTPError.badRequest(
            code: "unsupported_in_p1",
            param: param,
            message: "Image and multimodal content blocks are not enabled in Phase 1 HTTP API Gateway."
          )
        } else {
          throw GatewayHTTPError.badRequest(
            code: "unsupported_parameter",
            param: param,
            message: "Content block type '\(partType)' is not supported."
          )
        }
      }
      return segments.joined(separator: "\n")
    }
    throw GatewayHTTPError.badRequest(
      code: "invalid_message_content",
      param: param,
      message: "Message 'content' must be a string or an array of text content parts."
    )
  }

  static func canonicalSHA256(_ dict: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(
      withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes])
    return RemoteMCPSecurity.sha256Hex(String(decoding: data, as: UTF8.self))
  }

  static func parseChatCompletionRequest(
    body: [String: Any],
    headers: [String: String],
    client: WorkerClient
  ) throws -> AssembledChatPrompt {
    for key in body.keys.sorted() {
      if forbiddenTopLevelFields.contains(key) {
        throw GatewayHTTPError.badRequest(
          code: "forbidden_parameter",
          param: key,
          message: "Parameter '\(key)' and mode 'task' are strictly disabled on the HTTP API Gateway."
        )
      }
    }

    // Reject tools / functions / tool_choice explicitly so callers never hang waiting for tool_calls.
    if let tools = body["tools"], !(tools is NSNull) {
      if let arr = tools as? [Any], arr.isEmpty {
        // Empty tools array is harmless.
      } else {
        throw GatewayHTTPError.badRequest(
          code: "tools_not_supported",
          param: "tools",
          message: "Structured function/tool calling ('tools') is not supported by Gemini desktop GUI automation."
        )
      }
    }
    if let funcs = body["functions"], !(funcs is NSNull) {
      if let arr = funcs as? [Any], arr.isEmpty {
      } else {
        throw GatewayHTTPError.badRequest(
          code: "tools_not_supported",
          param: "functions",
          message: "Function calling ('functions') is not supported by Gemini desktop GUI automation."
        )
      }
    }
    if let tc = body["tool_choice"], !(tc is NSNull) {
      if let tcStr = tc as? String, tcStr.lowercased() == "none" {
      } else {
        throw GatewayHTTPError.badRequest(
          code: "tools_not_supported",
          param: "tool_choice",
          message: "Structured 'tool_choice' is not supported by Gemini desktop GUI automation."
        )
      }
    }
    if let fc = body["function_call"], !(fc is NSNull) {
      if let fcStr = fc as? String, fcStr.lowercased() == "none" {
      } else {
        throw GatewayHTTPError.badRequest(
          code: "tools_not_supported",
          param: "function_call",
          message: "Structured 'function_call' is not supported by Gemini desktop GUI automation."
        )
      }
    }

    if let rawN = body["n"], !(rawN is NSNull) {
      guard let nVal = asStrictInt(rawN), nVal == 1 else {
        throw GatewayHTTPError.badRequest(
          code: "unsupported_parameter",
          param: "n",
          message: "Only 'n = 1' is supported."
        )
      }
    }

    if let rawMods = body["modalities"], !(rawMods is NSNull) {
      guard let mods = rawMods as? [String], mods.allSatisfy({ $0.lowercased() == "text" }), !mods.isEmpty
      else {
        throw GatewayHTTPError.badRequest(
          code: "unsupported_parameter",
          param: "modalities",
          message: "Only text modality ([\"text\"]) is supported in Phase 1."
        )
      }
    }
    if let rawAudio = body["audio"], !(rawAudio is NSNull) {
      throw GatewayHTTPError.badRequest(
        code: "unsupported_parameter",
        param: "audio",
        message: "Audio output ('audio') is not supported."
      )
    }
    if let rawRF = body["response_format"], !(rawRF is NSNull) {
      guard let rf = rawRF as? [String: Any],
        let rfType = (rf["type"] as? String)?.lowercased(),
        rfType == "text"
      else {
        throw GatewayHTTPError.badRequest(
          code: "unsupported_parameter",
          param: "response_format",
          message: "Only response_format {\"type\": \"text\"} is supported."
        )
      }
    }

    var stream = false
    if let rawStream = body["stream"], !(rawStream is NSNull) {
      guard isJSONBool(rawStream), let b = rawStream as? Bool else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "stream",
          message: "Parameter 'stream' must be a boolean."
        )
      }
      stream = b
    }

    let rawModelStr: String
    if let m = body["model"] {
      guard let s = m as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "model",
          message: "Parameter 'model' must be a non-empty string."
        )
      }
      rawModelStr = s
    } else {
      rawModelStr = "gemini-thinking"
    }

    let modelSpec: GatewayModelSpec
    do {
      modelSpec = try APIGatewayModelCatalog.resolveModel(raw: rawModelStr, client: client)
    } catch APIGatewayModelCatalog.ModelResolveError.unsupportedPhase2Media(let name) {
      throw GatewayHTTPError.badRequest(
        code: "unsupported_in_p1",
        param: "model",
        message: "Media model '\(name)' is not enabled in Phase 1 HTTP API Gateway."
      )
    } catch APIGatewayModelCatalog.ModelResolveError.modelNotFound(let name) {
      throw GatewayHTTPError.badRequest(
        code: "model_not_found",
        param: "model",
        message: "Unknown model '\(name)'. Call GET /v1/models for supported model IDs."
      )
    }

    // Extract optional idempotency key from header and/or body.
    let headerIdem = try validateIdempotencyKey(headers["idempotency-key"])
    var bodyIdem: String? = nil
    if let rawBodyIdem = body["idempotency_key"], !(rawBodyIdem is NSNull) {
      guard let s = rawBodyIdem as? String else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_idempotency_key",
          param: "idempotency_key",
          message: "idempotency_key must be a string."
        )
      }
      bodyIdem = try validateIdempotencyKey(s)
    }
    if let h = headerIdem, let b = bodyIdem, h != b {
      throw GatewayHTTPError.badRequest(
        code: "invalid_idempotency_key",
        param: "idempotency_key",
        message: "Idempotency-Key header and body idempotency_key must match when both are provided."
      )
    }
    let effectiveIdem = headerIdem ?? bodyIdem

    // Extract optional parent job ID for Mode B stateful continuation.
    let headerParent = headers["x-gemini-parent-job-id"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    var bodyParent: String? = nil
    if let rawParent = body["x_gemini_parent_job_id"], !(rawParent is NSNull) {
      guard let s = rawParent as? String else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "x_gemini_parent_job_id",
          message: "x_gemini_parent_job_id must be a string."
        )
      }
      let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { bodyParent = trimmed }
    }
    let cleanHeaderParent = (headerParent?.isEmpty == false) ? headerParent : nil
    if let hp = cleanHeaderParent, let bp = bodyParent, hp != bp {
      throw GatewayHTTPError.badRequest(
        code: "invalid_parameter",
        param: "x_gemini_parent_job_id",
        message: "X-Gemini-Parent-Job-Id header and body x_gemini_parent_job_id must match."
      )
    }
    let parentJobID = cleanHeaderParent ?? bodyParent

    // Optional wait timeout override (bounded by server's waitTimeoutSeconds).
    var waitOverride: TimeInterval? = nil
    if let rawWait = body["x_wait_timeout_seconds"], !(rawWait is NSNull) {
      guard let d = asStrictDouble(rawWait), d > 0 else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "x_wait_timeout_seconds",
          message: "x_wait_timeout_seconds must be a positive number."
        )
      }
      waitOverride = d
    }

    // Collect tolerated ignored OpenAI sampling parameters.
    var ignored: [String] = []
    for key in body.keys.sorted() where toleratedIgnoredChatFields.contains(key) {
      if !(body[key] is NSNull) {
        ignored.append(key)
      }
    }

    // Parse messages[].
    guard let rawMessages = body["messages"] as? [Any], !rawMessages.isEmpty else {
      throw GatewayHTTPError.badRequest(
        code: "invalid_parameter",
        param: "messages",
        message: "Parameter 'messages' must be a non-empty array."
      )
    }

    var systemBlocks: [String] = []
    var turns: [(role: String, text: String)] = []
    var canonicalMessages: [[String: String]] = []

    for (idx, item) in rawMessages.enumerated() {
      guard let msg = item as? [String: Any],
        let rawRole = msg["role"] as? String
      else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "messages[\(idx)]",
          message: "Each message must be an object with a string 'role'."
        )
      }
      let role = rawRole.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if role == "tool" || role == "function" {
        throw GatewayHTTPError.badRequest(
          code: "tools_not_supported",
          param: "messages[\(idx)].role",
          message: "Tool/function role messages are not supported."
        )
      }
      guard ["system", "developer", "user", "assistant"].contains(role) else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "messages[\(idx)].role",
          message: "Unsupported message role '\(rawRole)'. Expected system, developer, user, or assistant."
        )
      }
      if msg["tool_calls"] != nil && !(msg["tool_calls"] is NSNull) {
        throw GatewayHTTPError.badRequest(
          code: "tools_not_supported",
          param: "messages[\(idx)].tool_calls",
          message: "Assistant tool_calls history is not supported."
        )
      }

      let contentText = try extractMessageText(msg["content"], param: "messages[\(idx)].content")
      let trimmed = contentText.trimmingCharacters(in: .whitespacesAndNewlines)
      canonicalMessages.append(["role": role, "content": trimmed])

      if role == "system" || role == "developer" {
        if !trimmed.isEmpty {
          systemBlocks.append(trimmed)
        }
      } else {
        turns.append((role: role, text: trimmed))
      }
    }

    guard let lastTurn = turns.last, lastTurn.role == "user", !lastTurn.text.isEmpty else {
      throw GatewayHTTPError.badRequest(
        code: "invalid_parameter",
        param: "messages",
        message: "The final conversation message must be a non-empty 'user' message."
      )
    }

    let assembledPrompt: String
    if parentJobID != nil {
      // Mode B: Stateful continuation uses the trailing user turn directly on the existing Gemini conversation.
      assembledPrompt = lastTurn.text
    } else {
      // Mode A: Stateless transcript mode always opens a fresh Gemini conversation.
      let priorTurns = Array(turns.dropLast())
      let sysCombined = systemBlocks.joined(separator: "\n\n")
      if priorTurns.isEmpty {
        if sysCombined.isEmpty {
          assembledPrompt = lastTurn.text
        } else {
          assembledPrompt =
            "[System Instructions]\n\(sysCombined)\n\n[User Request]\n\(lastTurn.text)"
        }
      } else {
        var sections: [String] = []
        if !sysCombined.isEmpty {
          sections.append("[System Instructions]\n\(sysCombined)")
        }
        var historyLines: [String] = ["[Conversation History]"]
        for t in priorTurns where !t.text.isEmpty {
          historyLines.append("<turn role=\"\(t.role)\">\n\(t.text)\n</turn>")
        }
        sections.append(historyLines.joined(separator: "\n"))
        sections.append("[Current User Turn]\n\(lastTurn.text)")
        assembledPrompt = sections.joined(separator: "\n\n")
      }
    }

    if assembledPrompt.isEmpty {
      throw GatewayHTTPError.badRequest(
        code: "invalid_prompt",
        param: "messages",
        message: "Prompt content cannot be empty."
      )
    }
    if assembledPrompt.count > 24000 {
      throw GatewayHTTPError.badRequest(
        code: "context_length_exceeded",
        param: "messages",
        message:
          "Assembled prompt length (\(assembledPrompt.count) characters) exceeds the 24000-character limit."
      )
    }

    let canonicalPayload: [String: Any] = [
      "endpoint": "chat.completions",
      "model": modelSpec.openAIID,
      "parent_job_id": parentJobID ?? NSNull(),
      "messages": canonicalMessages,
    ]
    let payloadHash = try canonicalSHA256(canonicalPayload)

    return AssembledChatPrompt(
      prompt: assembledPrompt,
      parentJobID: parentJobID,
      requestedModelSpec: modelSpec,
      stream: stream,
      ignoredParameters: ignored,
      idempotencyKey: effectiveIdem,
      waitTimeoutOverride: waitOverride,
      canonicalPayloadHash: payloadHash
    )
  }
}

// MARK: - Unified OpenAI HTTP Error Model

struct GatewayHTTPError: Error {
  let status: Int
  let reason: String
  let type: String
  let code: String
  let param: String?
  let message: String
  var jobID: String? = nil
  var retryAfterSeconds: Int? = nil
  var extraErrorFields: [String: Any] = [:]

  var responseObject: [String: Any] {
    var err: [String: Any] = [
      "message": GatewayRedactor.sanitizeText(message),
      "type": type,
      "param": param ?? NSNull(),
      "code": code,
    ]
    if let jobID, !jobID.isEmpty {
      err["x_job_id"] = jobID
    }
    for (k, v) in extraErrorFields {
      err[k] = v
    }
    return ["error": err]
  }

  static func badRequest(code: String, param: String? = nil, message: String) -> Self {
    Self(
      status: 400, reason: "Bad Request", type: "invalid_request_error", code: code,
      param: param, message: message)
  }

  static func unauthorized(code: String = "invalid_api_key", message: String) -> Self {
    Self(
      status: 401, reason: "Unauthorized", type: "authentication_error", code: code,
      param: nil, message: message)
  }

  static func forbidden(code: String, message: String) -> Self {
    Self(
      status: 403, reason: "Forbidden", type: "permission_error", code: code,
      param: nil, message: message)
  }

  static func notFound(code: String = "job_not_found", message: String) -> Self {
    Self(
      status: 404, reason: "Not Found", type: "not_found_error", code: code,
      param: nil, message: message)
  }

  static func methodNotAllowed(allowed: String) -> Self {
    Self(
      status: 405, reason: "Method Not Allowed", type: "invalid_request_error",
      code: "method_not_allowed", param: nil,
      message: "HTTP method not allowed on this endpoint. Allowed: \(allowed).")
  }

  static func conflict(code: String, param: String? = nil, message: String) -> Self {
    Self(
      status: 409, reason: "Conflict", type: "conflict_error", code: code,
      param: param, message: message)
  }

  static func payloadTooLarge(maxBytes: Int) -> Self {
    Self(
      status: 413, reason: "Payload Too Large", type: "invalid_request_error",
      code: "payload_too_large", param: nil,
      message: "JSON request payload exceeds the \(maxBytes)-byte limit.")
  }

  static func rateLimited(
    code: String,
    message: String,
    retryAfterSeconds: Int? = nil,
    extra: [String: Any] = [:]
  ) -> Self {
    Self(
      status: 429, reason: "Too Many Requests", type: "rate_limit_error", code: code,
      param: nil, message: message, retryAfterSeconds: retryAfterSeconds, extraErrorFields: extra)
  }

  static func serviceUnavailable(code: String, message: String) -> Self {
    Self(
      status: 503, reason: "Service Unavailable", type: "service_unavailable_error", code: code,
      param: nil, message: message)
  }

  static func gatewayTimeout(jobID: String?, message: String) -> Self {
    Self(
      status: 504, reason: "Gateway Timeout", type: "timeout_error", code: "gateway_timeout",
      param: nil, message: message, jobID: jobID)
  }
}

// MARK: - Loopback-Only POSIX HTTP & SSE Server

final class APIGatewayHTTPServer {
  private struct RegistryFileFingerprint: Equatable {
    let mtime: Date
    let inode: UInt64
    let size: UInt64
  }

  private let client: WorkerClient
  private let options: APIGatewayOptions
  private let fail2ban = IPFail2Ban()
  private let rateLimiter = APIKeyRateLimiter()
  private let shortGate: DispatchSemaphore
  private let longGate: DispatchSemaphore
  private let maxTotalConnections: Int
  private let stateLock = NSLock()
  private var activeConnections: Int = 0
  private var cachedRegistry = APIKeyRegistryFile()
  private var cachedRegistryFingerprint: RegistryFileFingerprint?
  private var listenFD: Int32 = -1
  private var isIPv6Bind: Bool = false
  private var stopped: Bool = false
  private var boundPortValue: UInt16 = 0
  private let workQueue = DispatchQueue(
    label: "GeminiWorker.api-gateway", qos: .userInitiated, attributes: .concurrent)

  var boundPort: UInt16 {
    stateLock.lock()
    defer { stateLock.unlock() }
    return boundPortValue
  }

  var boundHost: String {
    options.host
  }

  init(client: WorkerClient, options: APIGatewayOptions = APIGatewayOptions()) throws {
    let rawHost = options.host.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedHost = rawHost.lowercased() == "localhost" ? "127.0.0.1" : rawHost
    guard RemoteMCPSecurity.isLoopbackIP(normalizedHost) else {
      throw Problem(
        "Refusing non-loopback bind '\(options.host)'. Phase 1 HTTP API Gateway strictly enforces loopback-only binding (127.0.0.1 or ::1)."
      )
    }
    var safeOptions = options
    safeOptions.host = RemoteMCPSecurity.normalizeIP(normalizedHost)
    safeOptions.readTimeoutSeconds = min(120.0, max(0.1, options.readTimeoutSeconds))
    safeOptions.waitTimeoutSeconds = min(900.0, max(0.2, options.waitTimeoutSeconds))
    safeOptions.keepaliveIntervalSeconds = min(60.0, max(0.1, options.keepaliveIntervalSeconds))

    // Never auto-launch desktop GUI apps from HTTP API requests.
    self.client = WorkerClient(
      dataDir: client.dataDir, configURL: client.configURL, allowLaunch: false)
    self.options = safeOptions
    let shortCap = max(1, safeOptions.maxShortRequests)
    let longCap = max(1, safeOptions.maxLongConnections)
    self.shortGate = DispatchSemaphore(value: shortCap)
    self.longGate = DispatchSemaphore(value: longCap)
    self.maxTotalConnections = max(1, safeOptions.maxTotalConnections ?? (shortCap + longCap + 16))
    self.isIPv6Bind = (safeOptions.host == "::1")

    // Initialize / migrate SQLite schema upfront (adds owner_key_id on legacy DBs).
    _ = try QueueStore(inDataDir: client.dataDir)
    let regURL = APIKeyStore.registryURL(in: client.dataDir)
    if FileManager.default.fileExists(atPath: regURL.path) {
      let fp = Self.readRegistryFingerprint(at: regURL)
      if let data = try? Data(contentsOf: regURL),
        let decoded = try? JSONDecoder().decode(APIKeyRegistryFile.self, from: data)
      {
        self.cachedRegistry = decoded
        self.cachedRegistryFingerprint = fp
      } else {
        self.cachedRegistry = APIKeyRegistryFile()
        self.cachedRegistryFingerprint = fp
      }
    }
  }

  deinit {
    stop()
  }

  private static func readRegistryFingerprint(at url: URL) -> RegistryFileFingerprint? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
      let mtime = attrs[.modificationDate] as? Date
    else {
      return nil
    }
    let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    return RegistryFileFingerprint(mtime: mtime, inode: inode, size: size)
  }

  private func releaseConnectionSlot() {
    stateLock.lock()
    activeConnections = max(0, activeConnections - 1)
    stateLock.unlock()
  }

  func start() throws {
    let domain = isIPv6Bind ? AF_INET6 : AF_INET
    let fd = socket(domain, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw Problem("Failed to create TCP socket (errno=\(errno))")
    }

    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    if isIPv6Bind {
      _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    let resolvedPort: UInt16
    if isIPv6Bind {
      var addr6 = sockaddr_in6()
      addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
      addr6.sin6_family = sa_family_t(AF_INET6)
      addr6.sin6_port = options.port.bigEndian
      guard inet_pton(AF_INET6, options.host, &addr6.sin6_addr) == 1 else {
        close(fd)
        throw Problem("Invalid IPv6 loopback address: \(options.host)")
      }
      let bindRC = withUnsafePointer(to: &addr6) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
      }
      guard bindRC == 0 else {
        let err = errno
        close(fd)
        throw Problem("Failed to bind [\(options.host)]:\(options.port) (errno=\(err))")
      }
      guard Darwin.listen(fd, 64) == 0 else {
        let err = errno
        close(fd)
        throw Problem("Failed to listen on socket (errno=\(err))")
      }
      var bound6 = sockaddr_in6()
      var boundLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
      let nameRC = withUnsafeMutablePointer(to: &bound6) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          getsockname(fd, $0, &boundLen)
        }
      }
      resolvedPort = nameRC == 0 ? UInt16(bigEndian: bound6.sin6_port) : options.port
    } else {
      var addr4 = sockaddr_in()
      addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      addr4.sin_family = sa_family_t(AF_INET)
      addr4.sin_port = options.port.bigEndian
      guard inet_pton(AF_INET, options.host, &addr4.sin_addr) == 1 else {
        close(fd)
        throw Problem("Invalid IPv4 loopback address: \(options.host)")
      }
      let bindRC = withUnsafePointer(to: &addr4) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      guard bindRC == 0 else {
        let err = errno
        close(fd)
        throw Problem("Failed to bind \(options.host):\(options.port) (errno=\(err))")
      }
      guard Darwin.listen(fd, 64) == 0 else {
        let err = errno
        close(fd)
        throw Problem("Failed to listen on socket (errno=\(err))")
      }
      var bound4 = sockaddr_in()
      var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
      let nameRC = withUnsafeMutablePointer(to: &bound4) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          getsockname(fd, $0, &boundLen)
        }
      }
      resolvedPort = nameRC == 0 ? UInt16(bigEndian: bound4.sin_port) : options.port
    }

    stateLock.lock()
    self.listenFD = fd
    self.boundPortValue = resolvedPort
    self.stopped = false
    stateLock.unlock()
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

  func serveLoop() {
    while true {
      stateLock.lock()
      let fd = listenFD
      let done = stopped
      let v6 = isIPv6Bind
      stateLock.unlock()
      if done || fd < 0 { break }

      var storage = sockaddr_storage()
      var addrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
      let connFD = withUnsafeMutablePointer(to: &storage) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.accept(fd, $0, &addrLen)
        }
      }
      if connFD < 0 {
        if isStopped || errno == EBADF || errno == EINVAL { break }
        continue
      }

      let family = Int32(storage.ss_family)
      let peerIP: String = withUnsafePointer(to: &storage) { ptr in
        if v6 || family == AF_INET6 {
          return ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p6 in
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            var copyAddr = p6.pointee.sin6_addr
            if inet_ntop(AF_INET6, &copyAddr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
              return String(cString: buf)
            }
            return "::1"
          }
        } else {
          return ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p4 in
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var copyAddr = p4.pointee.sin_addr
            if inet_ntop(AF_INET, &copyAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
              return String(cString: buf)
            }
            return "127.0.0.1"
          }
        }
      }

      stateLock.lock()
      let admitted: Bool
      if activeConnections < maxTotalConnections {
        activeConnections += 1
        admitted = true
      } else {
        admitted = false
      }
      stateLock.unlock()

      if !admitted {
        var noSigPipe: Int32 = 1
        _ = setsockopt(connFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var sndTV = timeval(tv_sec: 0, tv_usec: 200_000)
        _ = setsockopt(connFD, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))
        writeGatewayError(
          fd: connFD,
          error: .serviceUnavailable(
            code: "server_busy",
            message: "Gateway concurrent connection limit reached; please retry shortly."
          ))
        var discard = [UInt8](repeating: 0, count: 4096)
        _ = Darwin.recv(connFD, &discard, discard.count, MSG_DONTWAIT)
        _ = Darwin.shutdown(connFD, SHUT_WR)
        close(connFD)
        continue
      }

      workQueue.async { [weak self] in
        guard let self else {
          close(connFD)
          return
        }
        defer { self.releaseConnectionSlot() }
        self.handleConnection(fd: connFD, peerIP: peerIP)
      }
    }
  }

  private func currentRegistry() -> APIKeyRegistryFile {
    let url = APIKeyStore.registryURL(in: client.dataDir)
    let fm = FileManager.default
    var auditWarning: String? = nil

    let result: APIKeyRegistryFile = {
      stateLock.lock()
      defer { stateLock.unlock() }
      guard fm.fileExists(atPath: url.path) else {
        cachedRegistry = APIKeyRegistryFile()
        cachedRegistryFingerprint = nil
        return cachedRegistry
      }
      guard let fp = Self.readRegistryFingerprint(at: url) else {
        cachedRegistry = APIKeyRegistryFile()
        cachedRegistryFingerprint = nil
        auditWarning = "registry_load_failed reason=stat_failed"
        return cachedRegistry
      }
      if fp == cachedRegistryFingerprint {
        return cachedRegistry
      }
      do {
        let data = try Data(contentsOf: url)
        let fresh = try JSONDecoder().decode(APIKeyRegistryFile.self, from: data)
        cachedRegistry = fresh
        cachedRegistryFingerprint = fp
        return fresh
      } catch {
        // Fail-closed: never fall back to a stale cached registry when api-keys.json is unreadable or corrupt.
        cachedRegistry = APIKeyRegistryFile()
        cachedRegistryFingerprint = fp
        auditWarning = "registry_load_failed reason=parse_error err=\(error.localizedDescription)"
        return cachedRegistry
      }
    }()

    if let auditWarning {
      auditLog(auditWarning)
    }
    return result
  }

  private func sanitizeGatewayText(_ text: String) -> String {
    GatewayRedactor.sanitizeText(text, extraPaths: [client.dataDir.path])
  }

  private static func stripLogControlChars(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    scalars.reserveCapacity(text.unicodeScalars.count)
    for scalar in text.unicodeScalars {
      if scalar.value < 0x20 || scalar.value == 0x7F {
        scalars.append(" ")
      } else {
        scalars.append(scalar)
      }
    }
    return String(scalars)
  }

  private func auditLog(_ line: String) {
    let iso = ISO8601DateFormatter()
    let stamp = iso.string(from: Date())
    let safeLine = Self.stripLogControlChars(sanitizeGatewayText(line))
    let entry = "[\(stamp)] \(safeLine)\n"
    let logURL = client.dataDir.appendingPathComponent("api-gateway.log")
    guard let data = entry.data(using: .utf8) else { return }
    let fm = FileManager.default
    stateLock.lock()
    defer { stateLock.unlock() }
    if fm.fileExists(atPath: logURL.path) {
      if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
        let currentSize = (attrs[.size] as? NSNumber)?.uint64Value,
        currentSize >= options.maxAuditLogBytes
      {
        let backupURL = client.dataDir.appendingPathComponent("api-gateway.log.1")
        try? fm.removeItem(at: backupURL)
        try? fm.moveItem(at: logURL, to: backupURL)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        try? data.write(to: logURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
        return
      }
      if let handle = try? FileHandle(forWritingTo: logURL) {
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(data)
      }
    } else {
      try? fm.createDirectory(
        at: client.dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try? data.write(to: logURL, options: .atomic)
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
    }
  }

  // MARK: - Low-Level HTTP Framing, Chunked Body Reader & Disconnect Detector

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
    let deadline = ProcessInfo.processInfo.systemUptime + max(0.1, options.readTimeoutSeconds)
    var sndTV = timeval(tv_sec: 30, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    let maxHeaderBytes = 16 * 1024
    let maxTrailerBytes = 4 * 1024
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
    var headerRange: Range<Data.Index>? = nil

    func readMore() throws -> Int {
      while true {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 {
          throw HTTPReadError.timeout
        }
        let sec = Int(remaining)
        let fracUsec = Int((remaining - Double(sec)) * 1_000_000.0)
        var rcvTV = timeval(
          tv_sec: sec,
          tv_usec: Int32(min(999_999, max(sec == 0 ? 10_000 : 0, fracUsec)))
        )
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))

        let n = Darwin.read(fd, &chunk, chunk.count)
        if n < 0 {
          if errno == EINTR { continue }
          if errno == EAGAIN || errno == EWOULDBLOCK { throw HTTPReadError.timeout }
          throw HTTPReadError.badRequest
        }
        if n == 0 { throw HTTPReadError.badRequest }
        buffer.append(contentsOf: chunk[0..<n])
        return n
      }
    }

    while headerRange == nil {
      _ = try readMore()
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
    // Reject bare LF or CR in request line or any header line (RFC 9112 smuggling defense).
    if lines.contains(where: { $0.contains("\n") || $0.contains("\r") }) {
      throw HTTPReadError.badRequest
    }
    guard let reqLine = lines.first else { throw HTTPReadError.badRequest }
    let reqParts = reqLine.split(separator: " ", omittingEmptySubsequences: false)
    guard reqParts.count == 3,
      !reqParts[0].isEmpty,
      !reqParts[1].isEmpty,
      reqParts[2].hasPrefix("HTTP/")
    else {
      throw HTTPReadError.badRequest
    }
    let method = String(reqParts[0]).uppercased()
    let target = String(reqParts[1])

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else {
        throw HTTPReadError.badRequest
      }
      let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      guard !k.isEmpty else { throw HTTPReadError.badRequest }
      if k == "content-length" {
        if headers[k] != nil {
          // Reject duplicate Content-Length headers unconditionally.
          throw HTTPReadError.badRequest
        }
        headers[k] = v
      } else if k == "x-forwarded-for" || k == "transfer-encoding" {
        if let existing = headers[k], !existing.isEmpty {
          headers[k] = "\(existing), \(v)"
        } else {
          headers[k] = v
        }
      } else {
        headers[k] = v
      }
    }

    // RFC 9112 §6.3: reject ambiguous requests carrying both Transfer-Encoding and Content-Length.
    if headers["transfer-encoding"] != nil && headers["content-length"] != nil {
      throw HTTPReadError.badRequest
    }

    // Strip consumed headers from buffer so remaining bytes are body start.
    buffer.removeSubrange(..<sep.upperBound)

    let body: Data
    if let teRaw = headers["transfer-encoding"] {
      let teTokens = teRaw
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        .filter { !$0.isEmpty }
      guard teTokens.last == "chunked" else {
        throw HTTPReadError.badRequest
      }
      var decoded = Data()
      let crlf = Data([0x0D, 0x0A])
      let maxBodyU64 = UInt64(max(0, options.maxBodyBytes))
      while true {
        var lineEnd = buffer.range(of: crlf)
        while lineEnd == nil {
          if buffer.count > 256 { throw HTTPReadError.badRequest }
          _ = try readMore()
          lineEnd = buffer.range(of: crlf)
        }
        guard let le = lineEnd,
          let sizeLine = String(data: buffer[..<le.lowerBound], encoding: .utf8),
          !sizeLine.contains("\n"), !sizeLine.contains("\r")
        else {
          throw HTTPReadError.badRequest
        }
        let hexToken = sizeLine.split(separator: ";", maxSplits: 1).first
          .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        guard !hexToken.isEmpty,
          hexToken.count <= 16,
          hexToken.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
          }),
          let chunkSizeU64 = UInt64(hexToken, radix: 16)
        else {
          throw HTTPReadError.badRequest
        }
        buffer.removeSubrange(..<le.upperBound)
        if chunkSizeU64 == 0 {
          // Strict RFC 9112 final chunk termination: either immediate CRLF or bounded trailers ending with CRLFCRLF.
          while buffer.count < 2 {
            _ = try readMore()
          }
          if buffer.starts(with: crlf) {
            buffer.removeSubrange(..<2)
            break
          }
          var trailerEnd = buffer.range(of: delimiter)
          while trailerEnd == nil {
            if buffer.count > maxTrailerBytes { throw HTTPReadError.badRequest }
            _ = try readMore()
            trailerEnd = buffer.range(of: delimiter)
          }
          guard let teEnd = trailerEnd,
            let trailerStr = String(data: buffer[..<teEnd.lowerBound], encoding: .utf8)
          else {
            throw HTTPReadError.badRequest
          }
          let trailerLines = trailerStr.components(separatedBy: "\r\n")
          if trailerLines.contains(where: { $0.contains("\n") || $0.contains("\r") || !$0.contains(":") }) {
            throw HTTPReadError.badRequest
          }
          buffer.removeSubrange(..<teEnd.upperBound)
          break
        }
        // Overflow-safe size check before converting to Int or adding CRLF length.
        if chunkSizeU64 > maxBodyU64 || UInt64(decoded.count) > maxBodyU64 - chunkSizeU64 {
          throw HTTPReadError.payloadTooLarge
        }
        let chunkSize = Int(chunkSizeU64)
        while buffer.count < chunkSize + 2 {
          _ = try readMore()
        }
        decoded.append(buffer.prefix(chunkSize))
        let trail = buffer[chunkSize..<(chunkSize + 2)]
        guard Data(trail) == crlf else { throw HTTPReadError.badRequest }
        buffer.removeSubrange(..<(chunkSize + 2))
      }
      body = decoded
    } else if let rawLen = headers["content-length"] {
      guard !rawLen.isEmpty,
        rawLen.utf8.allSatisfy({ (48...57).contains($0) }),
        let contentLength = Int(rawLen),
        contentLength >= 0
      else {
        throw HTTPReadError.badRequest
      }
      if contentLength > options.maxBodyBytes {
        throw HTTPReadError.payloadTooLarge
      }
      while buffer.count < contentLength {
        _ = try readMore()
      }
      body = Data(buffer.prefix(contentLength))
    } else {
      body = Data()
    }

    let targetParts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
    let rawPath = String(targetParts[0])
    var query: [String: String] = [:]
    if targetParts.count == 2 {
      for pair in targetParts[1].split(separator: "&") where !pair.isEmpty {
        let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let k = (String(kv[0]).removingPercentEncoding ?? String(kv[0])).lowercased()
        let v = kv.count == 2 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
        query[k] = v
      }
    }

    return ParsedHTTPRequest(
      method: method, path: rawPath, query: query, headers: headers, body: body)
  }

  @discardableResult
  private func writeAll(fd: Int32, data: Data) -> Bool {
    data.withUnsafeBytes { ptr -> Bool in
      guard let base = ptr.baseAddress else { return true }
      var sent = 0
      while sent < data.count {
        let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
        if n < 0 {
          if errno == EINTR { continue }
          return false
        }
        if n == 0 { return false }
        sent += n
      }
      return true
    }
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
    _ = writeAll(fd: fd, data: payload)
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
        withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
      ?? Data("{}".utf8)
    var headers = [("Content-Type", "application/json; charset=utf-8")]
    headers.append(contentsOf: extraHeaders)
    writeHTTPResponse(fd: fd, status: status, reason: reason, headers: headers, body: data)
  }

  private func writeGatewayError(
    fd: Int32,
    error: GatewayHTTPError,
    extraHeaders: [(String, String)] = []
  ) {
    var headers = extraHeaders
    if let retry = error.retryAfterSeconds, retry > 0 {
      headers.append(("Retry-After", String(retry)))
    }
    if error.status == 401 {
      headers.append(("WWW-Authenticate", "Bearer realm=\"gemini-worker-api\""))
    }
    if let jid = error.jobID, !jid.isEmpty {
      headers.append(("X-Gemini-Job-Id", jid))
    }
    writeJSONResponse(
      fd: fd,
      status: error.status,
      reason: error.reason,
      object: error.responseObject,
      extraHeaders: headers
    )
  }

  /// Non-blocking TCP peer disconnect probe using `poll` + `recv(..., MSG_PEEK | MSG_DONTWAIT)`.
  private func isClientDisconnected(fd: Int32) -> Bool {
    if isStopped { return true }
    var pfd = pollfd(
      fd: fd,
      events: Int16(POLLIN | POLLHUP | POLLERR),
      revents: 0
    )
    let rc = Darwin.poll(&pfd, 1, 0)
    if rc < 0 {
      return errno != EINTR
    }
    if rc == 0 {
      return false
    }
    if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
      return true
    }
    if (pfd.revents & Int16(POLLIN)) != 0 {
      var probe: UInt8 = 0
      let n = Darwin.recv(fd, &probe, 1, MSG_PEEK | MSG_DONTWAIT)
      if n == 0 {
        return true  // Peer sent FIN (EOF)
      }
      if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
        return true
      }
    }
    return false
  }

  private func resolveClientIP(peerIP: String, headers: [String: String]) -> String {
    // Phase 1 ignores X-Forwarded-For by default to prevent CIDR/Fail2Ban spoofing.
    // Only when --trust-proxy is explicitly enabled AND peerIP is loopback, use the rightmost valid IP.
    if options.trustProxy,
      RemoteMCPSecurity.isLoopbackIP(peerIP),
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

  // MARK: - Connection Dispatcher

  private static let forbiddenQueryCredentialParams: Set<String> = [
    "api_key", "apikey", "key", "token", "access_token",
  ]

  private func handleConnection(fd: Int32, peerIP: String) {
    defer { close(fd) }
    let req: ParsedHTTPRequest
    do {
      req = try readHTTPRequest(fd: fd)
    } catch HTTPReadError.payloadTooLarge {
      writeGatewayError(fd: fd, error: .payloadTooLarge(maxBytes: options.maxBodyBytes))
      return
    } catch HTTPReadError.timeout {
      writeGatewayError(
        fd: fd,
        error: GatewayHTTPError(
          status: 408, reason: "Request Timeout", type: "timeout_error",
          code: "request_timeout", param: nil, message: "Timed out reading HTTP request."))
      return
    } catch {
      writeGatewayError(
        fd: fd,
        error: .badRequest(code: "malformed_http_request", message: "Malformed HTTP request."))
      return
    }

    let clientIP = resolveClientIP(peerIP: peerIP, headers: req.headers)

    // 1. Validate Host & Origin headers.
    if let host = req.headers["host"] {
      if host.isEmpty
        || host.unicodeScalars.contains(where: {
          CharacterSet.whitespacesAndNewlines.contains($0)
            || CharacterSet.controlCharacters.contains($0)
        })
      {
        writeGatewayError(
          fd: fd,
          error: .badRequest(code: "invalid_host", message: "Invalid Host header."))
        return
      }
    }
    var corsHeaders: [(String, String)] = []
    if let origin = req.headers["origin"], !origin.isEmpty {
      guard options.allowedOrigins.contains(origin) else {
        auditLog("blocked_origin ip=\(clientIP) path=\(req.path)")
        writeGatewayError(
          fd: fd,
          error: .forbidden(
            code: "origin_not_allowed",
            message: "Cross-origin browser requests are not allowed."))
        return
      }
      corsHeaders.append(("Access-Control-Allow-Origin", origin))
      corsHeaders.append(("Vary", "Origin"))
    }

    if req.method == "OPTIONS", !corsHeaders.isEmpty {
      var preflight = corsHeaders
      preflight.append(("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS"))
      preflight.append(
        ("Access-Control-Allow-Headers", "Authorization, Content-Type, Idempotency-Key, X-Gemini-Parent-Job-Id, X-Cancel-On-Disconnect"))
      writeHTTPResponse(fd: fd, status: 204, reason: "No Content", headers: preflight)
      return
    }

    // 2. Fail2Ban check before processing any route.
    if fail2ban.isBanned(clientIP) {
      auditLog("blocked_ban ip=\(clientIP) method=\(req.method) path=\(req.path)")
      writeGatewayError(
        fd: fd,
        error: .forbidden(
          code: "ip_temporarily_banned",
          message: "Too many failed authentication attempts; IP is temporarily banned."),
        extraHeaders: corsHeaders
      )
      return
    }

    // 3. Hard block URL query API keys across all endpoints (prevents proxy/log leakage).
    if req.query.keys.contains(where: { Self.forbiddenQueryCredentialParams.contains($0) }) {
      let banned = fail2ban.recordFailure(clientIP)
      auditLog("auth_rejected_query_param ip=\(clientIP) path=\(req.path) banned=\(banned)")
      writeGatewayError(
        fd: fd,
        error: .unauthorized(
          code: "invalid_api_key",
          message: "Passing API keys via URL query parameters is forbidden. Use 'Authorization: Bearer <api_key>'."
        ),
        extraHeaders: corsHeaders
      )
      return
    }

    // 4. Optional zero-detail liveness probe /healthz.
    if req.path == "/healthz" {
      guard req.method == "GET" else {
        writeGatewayError(
          fd: fd, error: .methodNotAllowed(allowed: "GET"), extraHeaders: corsHeaders)
        return
      }
      writeJSONResponse(
        fd: fd, status: 200, reason: "OK", object: ["ok": true], extraHeaders: corsHeaders)
      return
    }

    // 5. Authenticate Bearer API Key on all other endpoints.
    var bearerToken: String? = nil
    if let auth = req.headers["authorization"] {
      let trimmed = auth.trimmingCharacters(in: .whitespaces)
      if trimmed.lowercased().hasPrefix("bearer ") {
        let candidate = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        if !candidate.isEmpty {
          bearerToken = candidate
        }
      }
    }

    guard let rawBearer = bearerToken else {
      let banned = fail2ban.recordFailure(clientIP)
      auditLog("auth_missing ip=\(clientIP) path=\(req.path) banned=\(banned)")
      writeGatewayError(
        fd: fd,
        error: .unauthorized(
          code: "invalid_api_key",
          message: "Missing or malformed Authorization: Bearer <api_key> header."
        ),
        extraHeaders: corsHeaders
      )
      return
    }

    let registry = currentRegistry()
    let keyRecord: APIKeyRecord
    switch APIKeyStore.authenticate(bearerToken: rawBearer, registry: registry, clientIP: clientIP) {
    case .failure(.invalidAPIKey):
      let banned = fail2ban.recordFailure(clientIP)
      auditLog("auth_failed ip=\(clientIP) path=\(req.path) banned=\(banned)")
      writeGatewayError(
        fd: fd,
        error: .unauthorized(
          code: "invalid_api_key",
          message: "Invalid, expired, or revoked API key."
        ),
        extraHeaders: corsHeaders
      )
      return
    case .failure(.ipNotAllowed):
      let banned = fail2ban.recordFailure(clientIP)
      auditLog("auth_cidr_denied ip=\(clientIP) path=\(req.path) banned=\(banned)")
      writeGatewayError(
        fd: fd,
        error: .forbidden(
          code: "ip_not_allowed",
          message: "Client IP '\(clientIP)' is not permitted by this API key's CIDR allowlist."
        ),
        extraHeaders: corsHeaders
      )
      return
    case .success(let verified):
      keyRecord = verified
    }

    // 6. Per-Key sliding-window RPM rate limit.
    let rpmCheck = rateLimiter.checkAndConsume(
      keyID: keyRecord.key_id, rpmLimit: keyRecord.rpm_limit)
    guard rpmCheck.allowed else {
      auditLog("rate_limited_rpm ip=\(clientIP) key=\(keyRecord.key_id) path=\(req.path)")
      writeGatewayError(
        fd: fd,
        error: .rateLimited(
          code: "rate_limit_exceeded",
          message:
            "Per-key request rate limit (\(keyRecord.rpm_limit) RPM) exceeded. Retry after \(rpmCheck.retryAfterSeconds)s.",
          retryAfterSeconds: rpmCheck.retryAfterSeconds,
          extra: ["x_limit_kind": "rpm"]
        ),
        extraHeaders: corsHeaders
      )
      return
    }

    // 7. Route dispatch with separated short-request vs long-connection concurrency gates.
    let isLongRoute =
      (req.method == "POST" && req.path == "/v1/chat/completions")
      || (req.method == "GET" && req.path.hasPrefix("/v1/jobs/")
        && (Int(req.query["wait_seconds"] ?? "0") ?? 0) > 0)
    let gate = isLongRoute ? longGate : shortGate
    guard gate.wait(timeout: .now() + 1.5) == .success else {
      writeGatewayError(
        fd: fd,
        error: .serviceUnavailable(
          code: "server_busy",
          message: "Gateway concurrent connection pool is full; please retry shortly."
        ),
        extraHeaders: corsHeaders
      )
      return
    }
    defer { gate.signal() }

    do {
      try routeAuthenticated(
        fd: fd, req: req, key: keyRecord, clientIP: clientIP, corsHeaders: corsHeaders)
    } catch let gwErr as GatewayHTTPError {
      auditLog(
        "http_err ip=\(clientIP) key=\(keyRecord.key_id) method=\(req.method) path=\(req.path) status=\(gwErr.status) code=\(gwErr.code)"
      )
      writeGatewayError(fd: fd, error: gwErr, extraHeaders: corsHeaders)
    } catch let prob as Problem {
      let safeMsg = sanitizeGatewayText(prob.message)
      auditLog(
        "problem_err ip=\(clientIP) key=\(keyRecord.key_id) method=\(req.method) path=\(req.path) err=\(safeMsg)"
      )
      writeGatewayError(
        fd: fd,
        error: .badRequest(code: "request_failed", message: safeMsg),
        extraHeaders: corsHeaders
      )
    } catch {
      let safeMsg = sanitizeGatewayText(error.localizedDescription)
      auditLog(
        "unexpected_err ip=\(clientIP) key=\(keyRecord.key_id) method=\(req.method) path=\(req.path) err=\(safeMsg)"
      )
      writeGatewayError(
        fd: fd,
        error: GatewayHTTPError(
          status: 500, reason: "Internal Server Error", type: "server_error",
          code: "internal_error", param: nil, message: "Internal gateway error."),
        extraHeaders: corsHeaders
      )
    }
  }

  private func requireScope(_ key: APIKeyRecord, _ scope: APIGatewayScope) throws {
    guard key.hasScope(scope) else {
      throw GatewayHTTPError.forbidden(
        code: "insufficient_scope",
        message: "API key '\(key.key_id)' lacks required scope '\(scope.rawValue)'."
      )
    }
  }

  private func parseJSONObjectBody(_ data: Data) throws -> [String: Any] {
    guard !data.isEmpty else {
      throw GatewayHTTPError.badRequest(
        code: "invalid_json", message: "Request body must be a non-empty JSON object.")
    }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw GatewayHTTPError.badRequest(
        code: "invalid_json", message: "Request body must be a valid JSON object.")
    }
    return obj
  }

  private func routeAuthenticated(
    fd: Int32,
    req: ParsedHTTPRequest,
    key: APIKeyRecord,
    clientIP: String,
    corsHeaders: [(String, String)]
  ) throws {
    switch req.path {
    case "/v1/models":
      guard req.method == "GET" else {
        throw GatewayHTTPError.methodNotAllowed(allowed: "GET")
      }
      let models = APIGatewayModelCatalog.listModels(client: client)
      auditLog("models_ok ip=\(clientIP) key=\(key.key_id)")
      writeJSONResponse(
        fd: fd,
        status: 200,
        reason: "OK",
        object: ["object": "list", "data": models],
        extraHeaders: corsHeaders
      )

    case "/v1/health":
      guard req.method == "GET" else {
        throw GatewayHTTPError.methodNotAllowed(allowed: "GET")
      }
      let payload = try buildSanitizedHealth(for: key)
      auditLog("health_ok ip=\(clientIP) key=\(key.key_id)")
      writeJSONResponse(
        fd: fd, status: 200, reason: "OK", object: payload, extraHeaders: corsHeaders)

    case "/v1/usage":
      guard req.method == "GET" else {
        throw GatewayHTTPError.methodNotAllowed(allowed: "GET")
      }
      try requireScope(key, .usageRead)
      let payload = try buildSanitizedUsage(for: key)
      auditLog("usage_ok ip=\(clientIP) key=\(key.key_id)")
      writeJSONResponse(
        fd: fd, status: 200, reason: "OK", object: payload, extraHeaders: corsHeaders)

    case "/v1/chat/completions":
      guard req.method == "POST" else {
        throw GatewayHTTPError.methodNotAllowed(allowed: "POST")
      }
      try requireScope(key, .chat)
      try handleChatCompletions(
        fd: fd, req: req, key: key, clientIP: clientIP, corsHeaders: corsHeaders)

    case "/v1/jobs":
      if req.method == "POST" {
        try requireScope(key, .chat)
        try handleCreateJob(
          fd: fd, req: req, key: key, clientIP: clientIP, corsHeaders: corsHeaders)
      } else if req.method == "GET" {
        try requireScope(key, .jobsRead)
        try handleListJobs(
          fd: fd, req: req, key: key, clientIP: clientIP, corsHeaders: corsHeaders)
      } else {
        throw GatewayHTTPError.methodNotAllowed(allowed: "GET, POST")
      }

    case "/v1/images/generations", "/v1/videos/generations":
      throw GatewayHTTPError.badRequest(
        code: "unsupported_in_p1",
        message: "Endpoint '\(req.path)' belongs to Phase 2 and is not enabled in Phase 1."
      )

    default:
      if req.path.hasPrefix("/v1/jobs/") {
        let suffix = String(req.path.dropFirst("/v1/jobs/".count))
        let segments = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if segments.count == 1, !segments[0].isEmpty {
          let jobID = segments[0]
          guard Self.isSafeJobIDToken(jobID) else {
            throw GatewayHTTPError.notFound(
              code: "job_not_found", message: "Job not found.")
          }
          if req.method == "GET" {
            try requireScope(key, .jobsRead)
            try handleGetJob(
              fd: fd, req: req, jobID: jobID, key: key, clientIP: clientIP,
              corsHeaders: corsHeaders)
            return
          } else if req.method == "DELETE" {
            try requireScope(key, .chat)
            try handleCancelJob(
              fd: fd, jobID: jobID, key: key, clientIP: clientIP, corsHeaders: corsHeaders)
            return
          } else {
            throw GatewayHTTPError.methodNotAllowed(allowed: "GET, DELETE")
          }
        } else if segments.count == 2, !segments[0].isEmpty, segments[1] == "cancel" {
          let jobID = segments[0]
          guard Self.isSafeJobIDToken(jobID) else {
            throw GatewayHTTPError.notFound(
              code: "job_not_found", message: "Job not found.")
          }
          guard req.method == "POST" else {
            throw GatewayHTTPError.methodNotAllowed(allowed: "POST")
          }
          try requireScope(key, .chat)
          try handleCancelJob(
            fd: fd, jobID: jobID, key: key, clientIP: clientIP, corsHeaders: corsHeaders)
          return
        }
      }
      throw GatewayHTTPError.notFound(
        code: "endpoint_not_found",
        message: "Unknown endpoint '\(req.method) \(req.path)'."
      )
    }
  }

  private static func isSafeJobIDToken(_ id: String) -> Bool {
    id.count <= 96 && id.range(of: #"^[A-Za-z0-9_-]{1,96}$"#, options: .regularExpression) != nil
  }

  // MARK: - Health, Usage & Upstream Guardrails

  private static func utcDayBounds(now: Date = Date()) -> (dateString: String, startTS: Double, secondsUntilNextDay: Int) {
    var cal = Calendar(identifier: .gregorian)
    let utc = TimeZone(secondsFromGMT: 0)!
    cal.timeZone = utc
    let comps = cal.dateComponents([.year, .month, .day], from: now)
    let startDate = cal.date(from: comps) ?? now
    let startTS = startDate.timeIntervalSince1970
    let nextDay = startTS + 86400.0
    let remaining = max(1, Int(ceil(nextDay - now.timeIntervalSince1970)))
    let y = comps.year ?? 1970
    let m = comps.month ?? 1
    let d = comps.day ?? 1
    let dateStr = String(format: "%04d-%02d-%02d", y, m, d)
    return (dateStr, startTS, remaining)
  }

  private func loadDecodedUsageSnapshot() -> UsageSnapshot? {
    let url = client.dataDir.appendingPathComponent("usage.json")
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(UsageSnapshot.self, from: data)
  }

  private func verifyUpstreamReadyAndQuotaForNewSubmission() throws {
    if client.isPaused() {
      throw GatewayHTTPError.serviceUnavailable(
        code: "worker_paused",
        message: "Gemini Worker dispatch is currently paused."
      )
    }
    if let snap = client.runnerSnapshot() {
      if let ws = snap["state"] as? String, !ws.isEmpty {
        if ws == "paused" {
          throw GatewayHTTPError.serviceUnavailable(
            code: "worker_paused",
            message: "Gemini Worker dispatch is currently paused."
          )
        }
        if !WorkerClient.normalStates.contains(ws) && !WorkerClient.composerWaitStates.contains(ws) {
          throw GatewayHTTPError.serviceUnavailable(
            code: "gemini_ui_blocked",
            message: "Gemini desktop UI is currently blocked (\(sanitizeGatewayText(ws)))."
          )
        }
      }
      if (snap["quota_exhausted"] as? Bool) == true {
        throw GatewayHTTPError.rateLimited(
          code: "upstream_quota_exhausted",
          message: "Upstream Gemini quota is currently exhausted.",
          extra: ["x_limit_kind": "upstream"]
        )
      }
    }
    if let usage = loadDecodedUsageSnapshot(),
      let quota = quotaExhaustionInfo(from: usage, maxAgeSeconds: 1800)
    {
      var extra: [String: Any] = [
        "x_limit_kind": "upstream",
        "x_window": quota.window,
      ]
      if let reset = quota.resetText, !reset.isEmpty {
        extra["x_reset_text"] = reset
      }
      let resetSuffix = quota.resetText.map { " (\($0))" } ?? ""
      throw GatewayHTTPError.rateLimited(
        code: "upstream_quota_exhausted",
        message: "Upstream Gemini quota exhausted: \(quota.summary)\(resetSuffix).",
        extra: extra
      )
    }
  }

  private func buildSanitizedHealth(for key: APIKeyRecord) throws -> [String: Any] {
    let db = try QueueStore(inDataDir: client.dataDir)
    let cfg = (try? client.loadSettings()) ?? [:]
    let rawMax = (cfg["max_running"] as? Int) ?? Preferences.defaultMaxRunning
    let maxRunning = min(
      max(rawMax, Preferences.maxRunningRange.lowerBound),
      Preferences.maxRunningRange.upperBound)

    let runnerOnline = client.isOnline()
    let paused = client.isPaused()
    let snap = client.runnerSnapshot()
    let workerState = snap?["state"] as? String

    let blockerCode: String?
    if paused || workerState == "paused" {
      blockerCode = "paused"
    } else if !runnerOnline {
      blockerCode = "runner_offline"
    } else if let ws = workerState, !ws.isEmpty,
      !WorkerClient.normalStates.contains(ws),
      !WorkerClient.composerWaitStates.contains(ws)
    {
      blockerCode = ws
    } else {
      blockerCode = nil
    }

    let geminiReady = runnerOnline && !paused && blockerCode == nil
    let status: String
    if geminiReady {
      status = "healthy"
    } else if runnerOnline {
      status = "degraded"
    } else {
      status = "offline"
    }

    let activeTotal = QueueStore.intValue(
      try db.query(
        "SELECT COUNT(*) AS c FROM jobs WHERE state IN ('starting','sending','running')"
      ).first?["c"])
    let queuedTotal = QueueStore.intValue(
      try db.query("SELECT COUNT(*) AS c FROM jobs WHERE state='queued'").first?["c"])
    let myActive = try db.countActiveOwnedJobs(ownerKeyID: key.key_id)
    let flowCircuitOpen = (snap?["flow_circuit_open"] as? Bool) ?? false

    return [
      "status": status,
      "version": client.clientVersion,
      "runner_online": runnerOnline,
      "paused": paused || workerState == "paused",
      "gemini_app_ready": geminiReady,
      "flow_upstream": [
        "circuit_open": flowCircuitOpen,
      ],
      "blocker_code": blockerCode ?? NSNull(),
      "queue": [
        "active_total": activeTotal,
        "queued_total": queuedTotal,
        "max_running": maxRunning,
        "my_active_jobs": myActive,
      ],
    ]
  }

  private func buildSanitizedUsage(for key: APIKeyRecord) throws -> [String: Any] {
    let db = try QueueStore(inDataDir: client.dataDir)
    let utc = Self.utcDayBounds()
    let activeJobs = try db.countActiveOwnedJobs(ownerKeyID: key.key_id)
    let jobsToday = try db.countDailyOwnedJobs(
      ownerKeyID: key.key_id, sinceUTCStart: utc.startTS, mediaOnly: false)
    let mediaToday = try db.countDailyOwnedJobs(
      ownerKeyID: key.key_id, sinceUTCStart: utc.startTS, mediaOnly: true)

    let keyUsage: [String: Any] = [
      "key_id": key.key_id,
      "date_utc": utc.dateString,
      "rpm_limit": key.rpm_limit,
      "active_jobs": activeJobs,
      "max_concurrent_jobs": key.max_concurrent_jobs,
      "jobs_used_today": jobsToday,
      "daily_job_quota": key.daily_job_quota,
      "media_jobs_used_today": mediaToday,
      "daily_media_quota": key.daily_media_quota,
    ]

    let upstreamDict: [String: Any]
    if let usage = loadDecodedUsageSnapshot() {
      let quota = quotaExhaustionInfo(from: usage, maxAgeSeconds: 1800)
      let windows: [[String: Any]] = usage.items.map { item in
        [
          "label": sanitizeGatewayText(item.label),
          "window": item.window,
          "percent_used": item.percent_used,
          "percent_remaining": item.percent_remaining,
          "reset_text": item.reset_text.map(sanitizeGatewayText) ?? NSNull(),
        ]
      }
      upstreamDict = [
        "available": true,
        "fetched_at_iso": usage.fetched_at_iso,
        "quota_exhausted": quota != nil,
        "exhausted_window": quota?.window ?? NSNull(),
        "reset_text": quota?.resetText.map(sanitizeGatewayText) ?? NSNull(),
        "credits_remaining": usage.credits_remaining ?? NSNull(),
        "windows": windows,
      ]
    } else {
      upstreamDict = [
        "available": false,
        "fetched_at_iso": NSNull(),
        "quota_exhausted": false,
        "exhausted_window": NSNull(),
        "reset_text": NSNull(),
        "credits_remaining": NSNull(),
        "windows": [],
      ]
    }

    return [
      "key_usage": keyUsage,
      "upstream_gemini": upstreamDict,
    ]
  }

  // MARK: - Atomic Tenant-Scoped Enqueue (Idempotency + Parent Isolation + Quotas)

  private struct EnqueuedGatewayJob {
    let row: JobRow
    let replayed: Bool
  }

  private func enqueueGatewayJob(
    db: QueueStore,
    key: APIKeyRecord,
    endpointScope: String,
    idempotencyKey: String?,
    payloadSHA256: String,
    prompt: String,
    modelSpec: GatewayModelSpec,
    parentJobID: String?,
    timeoutSeconds: Int
  ) throws -> EnqueuedGatewayJob {
    let scopedDedup: String?
    if let idempotencyKey {
      let digest = RemoteMCPSecurity.sha256Hex("\(endpointScope):\(idempotencyKey)")
      scopedDedup = "\(key.key_id):\(digest)"
    } else {
      scopedDedup = nil
    }

    // Fast pre-check for idempotent replay before touching upstream state checks:
    // allows an already-recorded idempotent call to replay cleanly even if upstream later paused.
    if let scopedDedup,
      let existingRaw = try db.query(
        "SELECT * FROM jobs WHERE dedup=? AND owner_key_id=?",
        [.text(scopedDedup), .text(key.key_id)]
      ).first
    {
      let existing = db.parseJob(existingRaw)
      let storedHash = Self.extractStoredPayloadHash(from: existing.request)
      guard storedHash == payloadSHA256 else {
        throw GatewayHTTPError.conflict(
          code: "idempotency_key_conflict",
          param: "Idempotency-Key",
          message: "Idempotency-Key was already used with a different request payload."
        )
      }
      return EnqueuedGatewayJob(row: existing, replayed: true)
    }

    // Check upstream worker availability & quota before acquiring write lock.
    try verifyUpstreamReadyAndQuotaForNewSubmission()

    // Build validated chat-only request via WorkerClient.plan (strictly mode="chat", zero folder/project/attachments).
    var basePlanned = try client.plan(
      prompt: prompt,
      mode: "chat",
      model: modelSpec.internalModel,
      thinking: modelSpec.defaultThinking,
      folder: nil,
      timeout: timeoutSeconds,
      project: nil,
      attachments: nil
    )
    basePlanned["gateway_requested_model"] = modelSpec.openAIID
    basePlanned["gateway_payload_sha256"] = payloadSHA256
    basePlanned["gateway_kind"] = "ask"

    let utc = Self.utcDayBounds()

    try db.exec("BEGIN IMMEDIATE")
    var committed = false
    defer {
      if !committed { try? db.exec("ROLLBACK") }
    }

    // Re-check idempotency inside transaction to prevent concurrent race on the same key.
    if let scopedDedup,
      let existingRaw = try db.query(
        "SELECT * FROM jobs WHERE dedup=? AND owner_key_id=?",
        [.text(scopedDedup), .text(key.key_id)]
      ).first
    {
      let existing = db.parseJob(existingRaw)
      let storedHash = Self.extractStoredPayloadHash(from: existing.request)
      guard storedHash == payloadSHA256 else {
        throw GatewayHTTPError.conflict(
          code: "idempotency_key_conflict",
          param: "Idempotency-Key",
          message: "Idempotency-Key was already used with a different request payload."
        )
      }
      try db.exec("COMMIT")
      committed = true
      return EnqueuedGatewayJob(row: existing, replayed: true)
    }

    // Validate parent ownership & continuation rules inside the transaction.
    var finalReq = basePlanned
    if let parentJobID {
      guard let prior = try db.getOwnedJob(parentJobID, ownerKeyID: key.key_id) else {
        // Return 404 even if job exists under another key or 'local' to prevent ID probing.
        throw GatewayHTTPError.notFound(
          code: "job_not_found",
          message: "Parent job '\(parentJobID)' not found."
        )
      }
      guard prior.state == "done",
        let conv = prior.conversation,
        !conv.isEmpty,
        !conv.hasPrefix("google-flow:")
      else {
        throw GatewayHTTPError.conflict(
          code: "parent_job_not_ready",
          param: "parent_job_id",
          message: "Parent job must be in 'done' state with an active Gemini chat conversation."
        )
      }
      if try db.query("SELECT id FROM jobs WHERE parent=?", [.text(parentJobID)]).first != nil {
        throw GatewayHTTPError.conflict(
          code: "conversation_already_branched",
          param: "parent_job_id",
          message: "Parent job '\(parentJobID)' already has a follow-up turn; continue from the latest job ID."
        )
      }

      let oldDict = Self.decodeRequestDict(prior.request)
      let oldPrompt = (oldDict["prompt"] as? String) ?? ""
      var effectivePrompt = (basePlanned["prompt"] as? String) ?? prompt
      // Guard against identical consecutive prompts which Desktop.swift cannot disambiguate in AX rows.
      if effectivePrompt == oldPrompt {
        let marker = "\n\n[turn-followup]"
        guard effectivePrompt.count + marker.count <= 24000 else {
          throw GatewayHTTPError.badRequest(
            code: "context_length_exceeded",
            param: "prompt",
            message: "Repeated consecutive prompt exceeds the 24000-character limit."
          )
        }
        effectivePrompt += marker
      }

      var merged = oldDict
      merged.removeValue(forKey: "imageOutputDirectory")
      merged.removeValue(forKey: "expectImage")
      merged.removeValue(forKey: "videoOutputDirectory")
      merged.removeValue(forKey: "expectVideo")
      merged.removeValue(forKey: "videoDuration")
      merged.removeValue(forKey: "videoAspectRatio")
      merged.removeValue(forKey: "videoFormat")
      merged.removeValue(forKey: "attachments")
      merged.removeValue(forKey: "project")
      merged["mode"] = "chat"
      merged["folder"] = NSNull()
      merged["prompt"] = effectivePrompt
      merged["timeout"] = timeoutSeconds
      merged["conversation"] = conv
      merged["previous"] = oldPrompt
      merged["gateway_requested_model"] =
        (oldDict["gateway_requested_model"] as? String) ?? modelSpec.openAIID
      merged["gateway_payload_sha256"] = payloadSHA256
      merged["gateway_kind"] = "ask"
      finalReq = merged
    }

    // Enforce per-Key active concurrency limit atomically.
    let activeForKey = try db.countActiveOwnedJobs(ownerKeyID: key.key_id)
    if key.max_concurrent_jobs > 0 && activeForKey >= key.max_concurrent_jobs {
      throw GatewayHTTPError.rateLimited(
        code: "rate_limit_exceeded",
        message:
          "Per-key concurrent job limit (\(key.max_concurrent_jobs)) reached. Wait for active jobs to complete or cancel queued jobs.",
        retryAfterSeconds: 4,
        extra: ["x_limit_kind": "max_concurrent_jobs"]
      )
    }

    // Enforce per-Key UTC daily job quota atomically.
    let usedToday = try db.countDailyOwnedJobs(
      ownerKeyID: key.key_id, sinceUTCStart: utc.startTS, mediaOnly: false)
    if key.daily_job_quota > 0 && usedToday >= key.daily_job_quota {
      throw GatewayHTTPError.rateLimited(
        code: "key_quota_exceeded",
        message: "Per-key daily job quota (\(key.daily_job_quota)) exhausted for \(utc.dateString) UTC.",
        retryAfterSeconds: utc.secondsUntilNextDay,
        extra: ["x_limit_kind": "daily_job_quota", "x_date_utc": utc.dateString]
      )
    }

    let reqData = try JSONSerialization.data(
      withJSONObject: finalReq, options: [.sortedKeys, .withoutEscapingSlashes])
    let reqJSON = String(decoding: reqData, as: UTF8.self)
    let newJobID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let nowTS = Date().timeIntervalSince1970

    try db.exec(
      """
      INSERT INTO jobs(id,created,changed,state,request,parent,dedup,owner_key_id)
      VALUES(?,?,?,'queued',?,?,?,?)
      """,
      [
        .text(newJobID),
        .double(nowTS),
        .double(nowTS),
        .text(reqJSON),
        parentJobID.map(SQLValue.text) ?? .null,
        scopedDedup.map(SQLValue.text) ?? .null,
        .text(key.key_id),
      ]
    )
    let createdRow = try db.getJob(newJobID)
    try db.exec("COMMIT")
    committed = true
    QueueNotify.postQueueChanged()
    return EnqueuedGatewayJob(row: createdRow, replayed: false)
  }

  private static func decodeRequestDict(_ json: String) -> [String: Any] {
    guard let data = json.data(using: .utf8),
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return [:] }
    return dict
  }

  private static func extractStoredPayloadHash(from requestJSON: String) -> String? {
    decodeRequestDict(requestJSON)["gateway_payload_sha256"] as? String
  }

  private func cancelJobOnDisconnectIfApplicable(
    db: QueueStore,
    jobID: String,
    ownerKeyID: String,
    cancelOnDisconnect: Bool
  ) {
    guard cancelOnDisconnect else { return }
    guard let row = try? db.getOwnedJob(jobID, ownerKeyID: ownerKeyID) else { return }

    if row.state == "queued" {
      // Immediately cancel queued job and release the tenant's concurrency slot.
      _ = try? db.exec(
        """
        UPDATE jobs SET state='canceled', error='client_disconnected', changed=?, parent=NULL
        WHERE id=? AND owner_key_id=? AND state='queued'
        """,
        [.double(Date().timeIntervalSince1970), .text(jobID), .text(ownerKeyID)]
      )
      if db.changes > 0 {
        QueueNotify.postQueueChanged()
        auditLog("disconnect_canceled_queued key=\(ownerKeyID) job=\(jobID)")
      }
    } else if row.state == "running" {
      // Never abort starting/sending mid-AX keystroke; for running jobs, signal cooperative .cancel.
      let cancelURL = client.dataDir.appendingPathComponent(jobID + ".cancel")
      try? Data().write(to: cancelURL, options: .atomic)
      QueueNotify.postQueueChanged()
      auditLog("disconnect_cancel_requested_running key=\(ownerKeyID) job=\(jobID)")
    }
  }

  private static func parseCancelOnDisconnectHeader(_ headers: [String: String]) -> Bool {
    guard let raw = headers["x-cancel-on-disconnect"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    else {
      return true
    }
    return !(raw == "false" || raw == "0" || raw == "no")
  }

  // MARK: - /v1/chat/completions (Non-Streaming & SSE Streaming with Keepalive)

  private func mapFailedJobToGatewayError(row: JobRow) -> GatewayHTTPError {
    let rawErr = row.error ?? row.state
    if rawErr == "quota_exhausted" || rawErr.hasPrefix("quota_exhausted:") {
      return GatewayHTTPError(
        status: 429, reason: "Too Many Requests", type: "rate_limit_error",
        code: "upstream_quota_exhausted", param: nil,
        message: "Upstream Gemini quota exhausted: \(sanitizeGatewayText(rawErr))",
        jobID: row.id
      )
    }
    if row.state == "canceled" {
      return GatewayHTTPError(
        status: 409, reason: "Conflict", type: "conflict_error",
        code: "job_canceled", param: nil,
        message: "Job '\(row.id)' was canceled.",
        jobID: row.id
      )
    }
    if rawErr == "stalled_timeout" || rawErr == "queue_expired" {
      return GatewayHTTPError(
        status: 504, reason: "Gateway Timeout", type: "timeout_error",
        code: rawErr, param: nil,
        message: "Upstream job timed out (\(rawErr)).",
        jobID: row.id
      )
    }
    let code = row.state == "unconfirmed" ? "unconfirmed_send" : "upstream_generation_failed"
    return GatewayHTTPError(
      status: 502, reason: "Bad Gateway", type: "upstream_error",
      code: code, param: nil,
      message: "Upstream Gemini execution did not complete (\(sanitizeGatewayText(rawErr))).",
      jobID: row.id
    )
  }

  private func handleChatCompletions(
    fd: Int32,
    req: ParsedHTTPRequest,
    key: APIKeyRecord,
    clientIP: String,
    corsHeaders: [(String, String)]
  ) throws {
    let body = try parseJSONObjectBody(req.body)
    let parsed = try APIGatewayPromptBuilder.parseChatCompletionRequest(
      body: body, headers: req.headers, client: client)

    let db = try QueueStore(inDataDir: client.dataDir)
    let enqueued = try enqueueGatewayJob(
      db: db,
      key: key,
      endpointScope: "chat.completions",
      idempotencyKey: parsed.idempotencyKey,
      payloadSHA256: parsed.canonicalPayloadHash,
      prompt: parsed.prompt,
      modelSpec: parsed.requestedModelSpec,
      parentJobID: parsed.parentJobID,
      timeoutSeconds: 600
    )

    let jobID = enqueued.row.id
    // Idempotent replay connections must never auto-cancel the original caller's shared job on disconnect.
    let cancelOnDisconnect = Self.parseCancelOnDisconnectHeader(req.headers) && !enqueued.replayed
    let effectiveWaitTimeout: TimeInterval
    if let override = parsed.waitTimeoutOverride {
      effectiveWaitTimeout = min(options.waitTimeoutSeconds, max(0.1, override))
    } else {
      effectiveWaitTimeout = options.waitTimeoutSeconds
    }

    auditLog(
      "chat_enqueued ip=\(clientIP) key=\(key.key_id) job=\(jobID) model=\(parsed.requestedModelSpec.openAIID) stream=\(parsed.stream) replayed=\(enqueued.replayed)"
    )

    if parsed.stream {
      streamChatCompletionSSE(
        fd: fd,
        db: db,
        initialRow: enqueued.row,
        replayed: enqueued.replayed,
        parsed: parsed,
        key: key,
        waitTimeout: effectiveWaitTimeout,
        cancelOnDisconnect: cancelOnDisconnect,
        corsHeaders: corsHeaders
      )
    } else {
      try respondChatCompletionSync(
        fd: fd,
        db: db,
        initialRow: enqueued.row,
        replayed: enqueued.replayed,
        parsed: parsed,
        key: key,
        waitTimeout: effectiveWaitTimeout,
        cancelOnDisconnect: cancelOnDisconnect,
        corsHeaders: corsHeaders
      )
    }
  }

  private func buildXGeminiMetadata(
    row: JobRow,
    requestedOpenAIModel: String,
    actualOpenAIModel: String,
    downgraded: Bool,
    ignoredParameters: [String]
  ) -> [String: Any] {
    var meta: [String: Any] = [
      "job_id": row.id,
      "requested_model": requestedOpenAIModel,
      "actual_model": actualOpenAIModel,
      "model_downgraded": downgraded,
      "usage_estimated": true,
    ]
    if !ignoredParameters.isEmpty {
      meta["ignored_parameters"] = ignoredParameters
    }
    return meta
  }

  private func respondChatCompletionSync(
    fd: Int32,
    db: QueueStore,
    initialRow: JobRow,
    replayed: Bool,
    parsed: APIGatewayPromptBuilder.AssembledChatPrompt,
    key: APIKeyRecord,
    waitTimeout: TimeInterval,
    cancelOnDisconnect: Bool,
    corsHeaders: [(String, String)]
  ) throws {
    let waiter = QueueWakeupWaiter()
    let deadline = ProcessInfo.processInfo.systemUptime + waitTimeout
    var current = initialRow

    while WorkerClient.busyStates.contains(current.state) {
      if isClientDisconnected(fd: fd) {
        cancelJobOnDisconnectIfApplicable(
          db: db, jobID: current.id, ownerKeyID: key.key_id, cancelOnDisconnect: cancelOnDisconnect)
        return
      }
      let nowMono = ProcessInfo.processInfo.systemUptime
      if nowMono >= deadline {
        throw GatewayHTTPError.gatewayTimeout(
          jobID: current.id,
          message:
            "Gateway wait timeout (\(Int(ceil(waitTimeout)))s) exceeded; job '\(current.id)' continues in the background and can be polled via GET /v1/jobs/\(current.id)."
        )
      }
      let step = min(0.25, max(0.05, deadline - nowMono))
      waiter.wait(seconds: step)
      do {
        if let refreshed = try db.getOwnedJob(current.id, ownerKeyID: key.key_id) {
          current = refreshed
        } else {
          throw GatewayHTTPError.notFound(code: "job_not_found", message: "Job not found.")
        }
      } catch let gwErr as GatewayHTTPError {
        throw gwErr
      } catch {
        // Transient SQLite contention (e.g. SQLITE_BUSY): back off and retry until deadline.
        auditLog("sync_poll_transient_db_err job=\(current.id) err=\(error.localizedDescription)")
        continue
      }
    }

    guard current.state == "done" else {
      throw mapFailedJobToGatewayError(row: current)
    }

    let reqDict = Self.decodeRequestDict(current.request)
    let requestedModel =
      (reqDict["gateway_requested_model"] as? String) ?? parsed.requestedModelSpec.openAIID
    let modelClass = APIGatewayModelCatalog.classifyActualModel(
      requestedOpenAIModel: requestedModel,
      internalRequestedModel: reqDict["model"] as? String,
      actualRawModel: current.actualModel
    )

    let answerText = current.answer ?? ""
    let promptTokens = APIGatewayPromptBuilder.estimateTokens(parsed.prompt)
    let completionTokens = APIGatewayPromptBuilder.estimateTokens(answerText)
    let finishReason = current.incomplete ? "length" : "stop"
    let createdTS = Int64(current.changed > 0 ? current.changed : current.created)

    let payload: [String: Any] = [
      "id": "chatcmpl-\(current.id)",
      "object": "chat.completion",
      "created": createdTS,
      "model": modelClass.actualOpenAIModel,
      "choices": [
        [
          "index": 0,
          "message": [
            "role": "assistant",
            "content": answerText,
          ],
          "finish_reason": finishReason,
        ]
      ],
      "usage": [
        "prompt_tokens": promptTokens,
        "completion_tokens": completionTokens,
        "total_tokens": promptTokens + completionTokens,
      ],
      "x_gemini": buildXGeminiMetadata(
        row: current,
        requestedOpenAIModel: requestedModel,
        actualOpenAIModel: modelClass.actualOpenAIModel,
        downgraded: modelClass.downgraded,
        ignoredParameters: parsed.ignoredParameters
      ),
    ]

    var headers = corsHeaders
    headers.append(("X-Gemini-Job-Id", current.id))
    if replayed {
      headers.append(("X-Idempotent-Replayed", "true"))
    }
    writeJSONResponse(
      fd: fd, status: 200, reason: "OK", object: payload, extraHeaders: headers)
  }

  private func streamChatCompletionSSE(
    fd: Int32,
    db: QueueStore,
    initialRow: JobRow,
    replayed: Bool,
    parsed: APIGatewayPromptBuilder.AssembledChatPrompt,
    key: APIKeyRecord,
    waitTimeout: TimeInterval,
    cancelOnDisconnect: Bool,
    corsHeaders: [(String, String)]
  ) {
    var head = "HTTP/1.1 200 OK\r\n"
    head += "Content-Type: text/event-stream; charset=utf-8\r\n"
    head += "Cache-Control: no-cache, no-transform\r\n"
    head += "Connection: close\r\n"
    head += "X-Accel-Buffering: no\r\n"
    head += "X-Gemini-Job-Id: \(initialRow.id)\r\n"
    if replayed {
      head += "X-Idempotent-Replayed: true\r\n"
    }
    for (k, v) in corsHeaders {
      head += "\(k): \(v)\r\n"
    }
    head += "\r\n"

    guard writeAll(fd: fd, data: Data(head.utf8)) else {
      cancelJobOnDisconnectIfApplicable(
        db: db, jobID: initialRow.id, ownerKeyID: key.key_id, cancelOnDisconnect: cancelOnDisconnect)
      return
    }

    func encodeSSEData(_ obj: [String: Any]) -> Data {
      let json =
        (try? JSONSerialization.data(
          withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]))
        ?? Data("{}".utf8)
      var frame = Data("data: ".utf8)
      frame.append(json)
      frame.append(contentsOf: "\n\n".utf8)
      return frame
    }

    let reqDictInitial = Self.decodeRequestDict(initialRow.request)
    let requestedModel =
      (reqDictInitial["gateway_requested_model"] as? String) ?? parsed.requestedModelSpec.openAIID
    let initialCreated = Int64(initialRow.created)

    // 1. Handshake role chunk immediately after HTTP 200 headers.
    let roleChunk: [String: Any] = [
      "id": "chatcmpl-\(initialRow.id)",
      "object": "chat.completion.chunk",
      "created": initialCreated,
      "model": requestedModel,
      "choices": [
        [
          "index": 0,
          "delta": [
            "role": "assistant",
            "content": "",
          ],
          "finish_reason": NSNull(),
        ]
      ],
    ]
    guard writeAll(fd: fd, data: encodeSSEData(roleChunk)) else {
      cancelJobOnDisconnectIfApplicable(
        db: db, jobID: initialRow.id, ownerKeyID: key.key_id, cancelOnDisconnect: cancelOnDisconnect)
      return
    }

    let waiter = QueueWakeupWaiter()
    let startedMono = ProcessInfo.processInfo.systemUptime
    let deadline = startedMono + waitTimeout
    var lastKeepaliveMono = startedMono
    var current = initialRow

    // 2. Event-driven wait + periodic SSE comment keepalive + TCP disconnect check.
    while WorkerClient.busyStates.contains(current.state) {
      if isClientDisconnected(fd: fd) {
        cancelJobOnDisconnectIfApplicable(
          db: db, jobID: current.id, ownerKeyID: key.key_id, cancelOnDisconnect: cancelOnDisconnect)
        return
      }
      let nowMono = ProcessInfo.processInfo.systemUptime
      if nowMono >= deadline {
        let timeoutErr = GatewayHTTPError.gatewayTimeout(
          jobID: current.id,
          message:
            "Gateway wait timeout (\(Int(ceil(waitTimeout)))s) exceeded; job '\(current.id)' continues in the background and can be polled via GET /v1/jobs/\(current.id)."
        )
        _ = writeAll(fd: fd, data: encodeSSEData(timeoutErr.responseObject))
        _ = writeAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
        return
      }

      if nowMono - lastKeepaliveMono >= options.keepaliveIntervalSeconds {
        let iso = ISO8601DateFormatter()
        let stamp = iso.string(from: Date())
        let keepalive = ": keepalive \(stamp) state=\(current.state)\n\n"
        guard writeAll(fd: fd, data: Data(keepalive.utf8)) else {
          cancelJobOnDisconnectIfApplicable(
            db: db, jobID: current.id, ownerKeyID: key.key_id, cancelOnDisconnect: cancelOnDisconnect)
          return
        }
        lastKeepaliveMono = nowMono
      }

      let untilKeepalive = max(0.05, options.keepaliveIntervalSeconds - (nowMono - lastKeepaliveMono))
      let untilDeadline = max(0.05, deadline - nowMono)
      let waitStep = min(0.25, min(untilKeepalive, untilDeadline))
      waiter.wait(seconds: waitStep)

      do {
        if let refreshed = try db.getOwnedJob(current.id, ownerKeyID: key.key_id) {
          current = refreshed
        } else {
          let notFoundErr = GatewayHTTPError.notFound(
            code: "job_not_found", message: "Job not found.")
          _ = writeAll(fd: fd, data: encodeSSEData(notFoundErr.responseObject))
          _ = writeAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
          return
        }
      } catch {
        // Transient SQLite contention (e.g. SQLITE_BUSY): back off and retry until deadline instead of aborting stream.
        auditLog("sse_poll_transient_db_err job=\(current.id) err=\(error.localizedDescription)")
        let backoff = min(0.2, max(0.05, deadline - ProcessInfo.processInfo.systemUptime))
        if backoff > 0 { waiter.wait(seconds: backoff) }
        continue
      }
    }

    // 3. Terminal error / canceled mid-stream -> emit error event JSON + [DONE].
    guard current.state == "done" else {
      let gwErr = mapFailedJobToGatewayError(row: current)
      _ = writeAll(fd: fd, data: encodeSSEData(gwErr.responseObject))
      _ = writeAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
      return
    }

    // 4. Lossless UTF-8 ~1024-char chunked content emission + final usage/finish_reason + [DONE].
    let reqDict = Self.decodeRequestDict(current.request)
    let modelClass = APIGatewayModelCatalog.classifyActualModel(
      requestedOpenAIModel: requestedModel,
      internalRequestedModel: reqDict["model"] as? String,
      actualRawModel: current.actualModel
    )
    let doneCreated = Int64(current.changed > 0 ? current.changed : current.created)
    let answerText = current.answer ?? ""
    let chunks = APIGatewayPromptBuilder.splitUTF8Chunks(answerText, targetChars: 1024)

    for piece in chunks {
      let chunkObj: [String: Any] = [
        "id": "chatcmpl-\(current.id)",
        "object": "chat.completion.chunk",
        "created": doneCreated,
        "model": modelClass.actualOpenAIModel,
        "choices": [
          [
            "index": 0,
            "delta": ["content": piece],
            "finish_reason": NSNull(),
          ]
        ],
      ]
      guard writeAll(fd: fd, data: encodeSSEData(chunkObj)) else { return }
    }

    let promptTokens = APIGatewayPromptBuilder.estimateTokens(parsed.prompt)
    let completionTokens = APIGatewayPromptBuilder.estimateTokens(answerText)
    let finishReason = current.incomplete ? "length" : "stop"
    let finalChunk: [String: Any] = [
      "id": "chatcmpl-\(current.id)",
      "object": "chat.completion.chunk",
      "created": doneCreated,
      "model": modelClass.actualOpenAIModel,
      "choices": [
        [
          "index": 0,
          "delta": [String: Any](),
          "finish_reason": finishReason,
        ]
      ],
      "usage": [
        "prompt_tokens": promptTokens,
        "completion_tokens": completionTokens,
        "total_tokens": promptTokens + completionTokens,
      ],
      "x_gemini": buildXGeminiMetadata(
        row: current,
        requestedOpenAIModel: requestedModel,
        actualOpenAIModel: modelClass.actualOpenAIModel,
        downgraded: modelClass.downgraded,
        ignoredParameters: parsed.ignoredParameters
      ),
    ]
    _ = writeAll(fd: fd, data: encodeSSEData(finalChunk))
    _ = writeAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
  }

  // MARK: - /v1/jobs Asynchronous REST Lifecycle

  private func serializeSanitizedJob(
    row: JobRow,
    db: QueueStore,
    ownerKeyID: String,
    includeAnswer: Bool
  ) throws -> [String: Any] {
    let reqDict = Self.decodeRequestDict(row.request)
    let internalModel = reqDict["model"] as? String
    let requestedModel =
      (reqDict["gateway_requested_model"] as? String)
      ?? ((try? APIGatewayModelCatalog.resolveModel(raw: internalModel, client: client).openAIID)
        ?? (internalModel ?? "gemini-thinking"))
    let modelClass = APIGatewayModelCatalog.classifyActualModel(
      requestedOpenAIModel: requestedModel,
      internalRequestedModel: internalModel,
      actualRawModel: row.actualModel
    )
    let kind: String
    if (reqDict["expectImage"] as? Bool) == true {
      kind = "generate_image"
    } else if (reqDict["expectVideo"] as? Bool) == true {
      kind = "generate_video"
    } else {
      kind = "ask"
    }

    var out: [String: Any] = [
      "job_id": row.id,
      "object": "job",
      "kind": kind,
      "state": row.state,
      "requested_model": requestedModel,
      "actual_model": row.state == "done" || row.actualModel != nil
        ? modelClass.actualOpenAIModel : NSNull(),
      "model_downgraded": modelClass.downgraded,
      "incomplete": row.incomplete,
      "created_at": Int64(row.created),
      "updated_at": Int64(row.changed > 0 ? row.changed : row.created),
      "parent_job_id": row.parent ?? NSNull(),
      "links": [
        "self": "/v1/jobs/\(row.id)",
        "cancel": "/v1/jobs/\(row.id)/cancel",
      ],
    ]

    if row.state == "queued" {
      let pos = try db.queuePositionForOwnedJob(row.id, ownerKeyID: ownerKeyID)
      out["queue_position_for_key"] = pos.forKey
      out["global_queue_depth"] = pos.globalDepth
      out["poll_after_seconds"] = 4
    } else if WorkerClient.busyStates.contains(row.state) {
      out["poll_after_seconds"] = 4
      let cancelPath = client.dataDir.appendingPathComponent(row.id + ".cancel").path
      if FileManager.default.fileExists(atPath: cancelPath) {
        out["cancel_requested"] = true
      }
    }

    if let err = row.error, !err.isEmpty {
      out["error"] = sanitizeGatewayText(err)
    } else {
      out["error"] = NSNull()
    }

    if includeAnswer {
      if row.state == "done" {
        out["answer"] = row.answer ?? ""
        out["media"] = [Any]()
      } else if !WorkerClient.busyStates.contains(row.state),
        let partial = row.answer, !partial.isEmpty
      {
        out["partial_answer"] = partial
        out["media"] = [Any]()
      }
    }
    return out
  }

  private func handleCreateJob(
    fd: Int32,
    req: ParsedHTTPRequest,
    key: APIKeyRecord,
    clientIP: String,
    corsHeaders: [(String, String)]
  ) throws {
    let body = try parseJSONObjectBody(req.body)

    for field in body.keys.sorted() {
      if APIGatewayPromptBuilder.forbiddenTopLevelFields.contains(field) {
        throw GatewayHTTPError.badRequest(
          code: "forbidden_parameter",
          param: field,
          message: "Parameter '\(field)' and mode 'task' are strictly disabled on the HTTP API Gateway."
        )
      }
    }

    let kindRaw: String
    if let rawKind = body["kind"], !(rawKind is NSNull) {
      guard let s = rawKind as? String else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter", param: "kind", message: "Parameter 'kind' must be a string.")
      }
      kindRaw = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    } else {
      kindRaw = "ask"
    }

    switch kindRaw {
    case "ask":
      break
    case "task":
      throw GatewayHTTPError.badRequest(
        code: "forbidden_parameter",
        param: "kind",
        message: "Job kind 'task' is strictly forbidden on the HTTP API Gateway."
      )
    case "generate_image", "generate_video":
      throw GatewayHTTPError.badRequest(
        code: "unsupported_in_p1",
        param: "kind",
        message: "Media job kind '\(kindRaw)' belongs to Phase 2 and is not enabled in Phase 1."
      )
    default:
      throw GatewayHTTPError.badRequest(
        code: "invalid_parameter",
        param: "kind",
        message: "Unsupported job kind '\(kindRaw)'. Phase 1 supports kind='ask'."
      )
    }

    guard let rawPrompt = body["prompt"] as? String else {
      throw GatewayHTTPError.badRequest(
        code: "invalid_parameter",
        param: "prompt",
        message: "Parameter 'prompt' is required and must be a string."
      )
    }
    try APIGatewayPromptBuilder.validatePromptSafety(rawPrompt, param: "prompt")
    let cleanedPrompt = rawPrompt
      .replacingOccurrences(of: "\r\n", with: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if cleanedPrompt.isEmpty {
      throw GatewayHTTPError.badRequest(
        code: "invalid_prompt",
        param: "prompt",
        message: "Parameter 'prompt' must be non-empty."
      )
    }
    if cleanedPrompt.count > 24000 {
      throw GatewayHTTPError.badRequest(
        code: "context_length_exceeded",
        param: "prompt",
        message: "Prompt length (\(cleanedPrompt.count)) exceeds the 24000-character limit."
      )
    }

    var rawModelStr: String? = nil
    if let m = body["model"], !(m is NSNull) {
      guard let s = m as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter", param: "model", message: "Parameter 'model' must be a non-empty string.")
      }
      rawModelStr = s
    }
    let modelSpec: GatewayModelSpec
    do {
      modelSpec = try APIGatewayModelCatalog.resolveModel(raw: rawModelStr, client: client)
    } catch APIGatewayModelCatalog.ModelResolveError.unsupportedPhase2Media(let name) {
      throw GatewayHTTPError.badRequest(
        code: "unsupported_in_p1",
        param: "model",
        message: "Media model '\(name)' is not enabled in Phase 1 HTTP API Gateway."
      )
    } catch APIGatewayModelCatalog.ModelResolveError.modelNotFound(let name) {
      throw GatewayHTTPError.badRequest(
        code: "model_not_found",
        param: "model",
        message: "Unknown model '\(name)'. Call GET /v1/models for supported model IDs."
      )
    }

    var parentJobID: String? = nil
    if let rawParent = body["parent_job_id"], !(rawParent is NSNull) {
      guard let s = rawParent as? String else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "parent_job_id",
          message: "Parameter 'parent_job_id' must be a string or null."
        )
      }
      let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { parentJobID = trimmed }
    }

    var timeoutSeconds = 600
    if let rawTimeout = body["timeout_seconds"], !(rawTimeout is NSNull) {
      guard let parsed = APIGatewayPromptBuilder.asStrictInt(rawTimeout),
        (30...3600).contains(parsed)
      else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "timeout_seconds",
          message: "Parameter 'timeout_seconds' must be an integer between 30 and 3600."
        )
      }
      timeoutSeconds = parsed
    }

    let headerIdem = try APIGatewayPromptBuilder.validateIdempotencyKey(req.headers["idempotency-key"])
    var bodyIdem: String? = nil
    if let rawBodyIdem = body["idempotency_key"], !(rawBodyIdem is NSNull) {
      guard let s = rawBodyIdem as? String else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_idempotency_key",
          param: "idempotency_key",
          message: "idempotency_key must be a string."
        )
      }
      bodyIdem = try APIGatewayPromptBuilder.validateIdempotencyKey(s)
    }
    if let h = headerIdem, let b = bodyIdem, h != b {
      throw GatewayHTTPError.badRequest(
        code: "invalid_idempotency_key",
        param: "idempotency_key",
        message: "Idempotency-Key header and body idempotency_key must match when both are provided."
      )
    }
    let effectiveIdem = headerIdem ?? bodyIdem

    let canonicalPayload: [String: Any] = [
      "endpoint": "jobs.create",
      "kind": kindRaw,
      "model": modelSpec.openAIID,
      "prompt": cleanedPrompt,
      "parent_job_id": parentJobID ?? NSNull(),
      "timeout_seconds": timeoutSeconds,
    ]
    let payloadHash = try APIGatewayPromptBuilder.canonicalSHA256(canonicalPayload)

    let db = try QueueStore(inDataDir: client.dataDir)
    let enqueued = try enqueueGatewayJob(
      db: db,
      key: key,
      endpointScope: "jobs.create",
      idempotencyKey: effectiveIdem,
      payloadSHA256: payloadHash,
      prompt: cleanedPrompt,
      modelSpec: modelSpec,
      parentJobID: parentJobID,
      timeoutSeconds: timeoutSeconds
    )

    let jobObj = try serializeSanitizedJob(
      row: enqueued.row,
      db: db,
      ownerKeyID: key.key_id,
      includeAnswer: !WorkerClient.busyStates.contains(enqueued.row.state)
    )
    auditLog(
      "job_created ip=\(clientIP) key=\(key.key_id) job=\(enqueued.row.id) replayed=\(enqueued.replayed)"
    )

    var headers = corsHeaders
    headers.append(("X-Gemini-Job-Id", enqueued.row.id))
    if enqueued.replayed {
      headers.append(("X-Idempotent-Replayed", "true"))
    }
    let status = WorkerClient.busyStates.contains(enqueued.row.state) ? 202 : 200
    let reason = status == 202 ? "Accepted" : "OK"
    writeJSONResponse(
      fd: fd, status: status, reason: reason, object: jobObj, extraHeaders: headers)
  }

  private func handleListJobs(
    fd: Int32,
    req: ParsedHTTPRequest,
    key: APIKeyRecord,
    clientIP: String,
    corsHeaders: [(String, String)]
  ) throws {
    var limit = 20
    if let rawLimit = req.query["limit"], !rawLimit.isEmpty {
      guard let parsed = Int(rawLimit), (1...100).contains(parsed) else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "limit",
          message: "Query parameter 'limit' must be an integer between 1 and 100."
        )
      }
      limit = parsed
    }

    var stateFilter: String? = nil
    if let rawState = req.query["state"], !rawState.isEmpty {
      let lower = rawState.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard WorkerClient.knownStates.contains(lower) else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "state",
          message:
            "Unknown state '\(rawState)'. Expected one of: queued, starting, sending, running, done, error, canceled, unconfirmed."
        )
      }
      stateFilter = lower
    }

    let db = try QueueStore(inDataDir: client.dataDir)
    let rows = try db.listOwnedJobs(ownerKeyID: key.key_id, state: stateFilter, limit: limit)
    let items = try rows.map {
      try serializeSanitizedJob(row: $0, db: db, ownerKeyID: key.key_id, includeAnswer: false)
    }
    auditLog("jobs_list ip=\(clientIP) key=\(key.key_id) count=\(items.count)")
    writeJSONResponse(
      fd: fd,
      status: 200,
      reason: "OK",
      object: ["object": "list", "data": items],
      extraHeaders: corsHeaders
    )
  }

  private func handleGetJob(
    fd: Int32,
    req: ParsedHTTPRequest,
    jobID: String,
    key: APIKeyRecord,
    clientIP: String,
    corsHeaders: [(String, String)]
  ) throws {
    var waitSeconds = 0
    if let rawWait = req.query["wait_seconds"], !rawWait.isEmpty {
      guard let parsed = Int(rawWait), (0...30).contains(parsed) else {
        throw GatewayHTTPError.badRequest(
          code: "invalid_parameter",
          param: "wait_seconds",
          message: "Query parameter 'wait_seconds' must be an integer between 0 and 30."
        )
      }
      waitSeconds = parsed
    }

    let db = try QueueStore(inDataDir: client.dataDir)
    guard var current = try db.getOwnedJob(jobID, ownerKeyID: key.key_id) else {
      throw GatewayHTTPError.notFound(code: "job_not_found", message: "Job not found.")
    }

    if waitSeconds > 0 && WorkerClient.busyStates.contains(current.state) {
      let waiter = QueueWakeupWaiter()
      let deadline = ProcessInfo.processInfo.systemUptime + Double(waitSeconds)
      while WorkerClient.busyStates.contains(current.state) {
        if isClientDisconnected(fd: fd) {
          return
        }
        let nowMono = ProcessInfo.processInfo.systemUptime
        if nowMono >= deadline { break }
        let step = min(0.25, max(0.05, deadline - nowMono))
        waiter.wait(seconds: step)
        do {
          guard let refreshed = try db.getOwnedJob(jobID, ownerKeyID: key.key_id) else {
            throw GatewayHTTPError.notFound(code: "job_not_found", message: "Job not found.")
          }
          current = refreshed
        } catch let gwErr as GatewayHTTPError {
          throw gwErr
        } catch {
          auditLog("job_poll_transient_db_err job=\(jobID) err=\(error.localizedDescription)")
          continue
        }
      }
    }

    let payload = try serializeSanitizedJob(
      row: current, db: db, ownerKeyID: key.key_id, includeAnswer: true)
    auditLog("job_get ip=\(clientIP) key=\(key.key_id) job=\(jobID) state=\(current.state)")
    writeJSONResponse(
      fd: fd,
      status: 200,
      reason: "OK",
      object: payload,
      extraHeaders: corsHeaders + [("X-Gemini-Job-Id", current.id)]
    )
  }

  private func handleCancelJob(
    fd: Int32,
    jobID: String,
    key: APIKeyRecord,
    clientIP: String,
    corsHeaders: [(String, String)]
  ) throws {
    let db = try QueueStore(inDataDir: client.dataDir)
    try db.exec("BEGIN IMMEDIATE")
    var committed = false
    defer {
      if !committed { try? db.exec("ROLLBACK") }
    }

    guard let row = try db.getOwnedJob(jobID, ownerKeyID: key.key_id) else {
      throw GatewayHTTPError.notFound(code: "job_not_found", message: "Job not found.")
    }

    if row.state == "done" || row.state == "error" || row.state == "unconfirmed" {
      throw GatewayHTTPError.conflict(
        code: "job_not_cancellable",
        message: "Job '\(jobID)' is already in terminal state '\(row.state)' and cannot be canceled."
      )
    }

    var signaledRunnerCancel = false
    if row.state == "queued" {
      try db.exec(
        """
        UPDATE jobs SET state='canceled', changed=?, parent=NULL
        WHERE id=? AND owner_key_id=? AND state='queued'
        """,
        [.double(Date().timeIntervalSince1970), .text(jobID), .text(key.key_id)]
      )
    } else if WorkerClient.busyStates.contains(row.state) {
      let cancelURL = client.dataDir.appendingPathComponent(jobID + ".cancel")
      try? Data().write(to: cancelURL, options: .atomic)
      signaledRunnerCancel = true
    }

    try db.exec("COMMIT")
    committed = true
    QueueNotify.postQueueChanged()

    if signaledRunnerCancel {
      let waiter = QueueWakeupWaiter()
      let deadline = ProcessInfo.processInfo.systemUptime + 0.4
      while ProcessInfo.processInfo.systemUptime < deadline {
        if let latest = try db.getOwnedJob(jobID, ownerKeyID: key.key_id),
          !WorkerClient.busyStates.contains(latest.state)
        {
          break
        }
        waiter.wait(seconds: 0.1)
      }
    }

    guard let updated = try db.getOwnedJob(jobID, ownerKeyID: key.key_id) else {
      throw GatewayHTTPError.notFound(code: "job_not_found", message: "Job not found.")
    }
    let payload = try serializeSanitizedJob(
      row: updated, db: db, ownerKeyID: key.key_id, includeAnswer: true)
    auditLog("job_cancel ip=\(clientIP) key=\(key.key_id) job=\(jobID) state=\(updated.state)")
    writeJSONResponse(
      fd: fd,
      status: 200,
      reason: "OK",
      object: payload,
      extraHeaders: corsHeaders + [("X-Gemini-Job-Id", updated.id)]
    )
  }
}
