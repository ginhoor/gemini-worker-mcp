import Foundation

/// Raised for CLI argument or schema usage mistakes so the CLI exits with standard code 2.
struct CLIUsageError: Error {
  let message: String
  init(_ message: String) {
    self.message = message
  }
}

/// Zero-dependency JSON Schema validator (subset aligned with Draft-07 / 2020-12 structured outputs).
enum JSONSchemaValidator {
  static let maxSchemaBytes = 1024 * 1024

  private static func isJSONBool(_ value: Any) -> Bool {
    CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
  }

  private static func isJSONInteger(_ value: Any) -> Bool {
    guard !isJSONBool(value) else { return false }
    if value is Int || value is Int64 || value is Int32 { return true }
    if let d = value as? Double, d.isFinite, d.rounded() == d { return true }
    return false
  }

  private static func isJSONNumber(_ value: Any) -> Bool {
    guard !isJSONBool(value) else { return false }
    if let d = value as? Double { return d.isFinite }
    return value is Int || value is Int64 || value is Int32 || value is Float
  }

  private static func numericValue(_ value: Any) -> Double? {
    guard !isJSONBool(value) else { return nil }
    if let d = value as? Double { return d.isFinite ? d : nil }
    if let i = value as? Int { return Double(i) }
    if let i = value as? Int64 { return Double(i) }
    if let f = value as? Float { return f.isFinite ? Double(f) : nil }
    return nil
  }

  private static func jsonEqual(_ lhs: Any, _ rhs: Any) -> Bool {
    if lhs is NSNull && rhs is NSNull { return true }
    if isJSONBool(lhs) || isJSONBool(rhs) {
      guard isJSONBool(lhs) && isJSONBool(rhs),
        let lb = lhs as? Bool, let rb = rhs as? Bool
      else { return false }
      return lb == rb
    }
    if let ln = numericValue(lhs), let rn = numericValue(rhs) {
      return ln == rn
    }
    if let ls = lhs as? String, let rs = rhs as? String {
      return ls == rs
    }
    if let la = lhs as? [Any], let ra = rhs as? [Any] {
      guard la.count == ra.count else { return false }
      return zip(la, ra).allSatisfy(jsonEqual)
    }
    if let lo = lhs as? [String: Any], let ro = rhs as? [String: Any] {
      guard lo.count == ro.count else { return false }
      for (k, lv) in lo {
        guard let rv = ro[k], jsonEqual(lv, rv) else { return false }
      }
      return true
    }
    return false
  }

  /// Load a JSON Schema object from an inline JSON string or a local file path (optional `@` prefix).
  static func loadSchema(from argument: String) throws -> [String: Any] {
    let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw CLIUsageError("Empty --schema argument. Provide inline JSON or a local .json schema file path.")
    }
    let data: Data
    if trimmed.hasPrefix("{") {
      data = Data(trimmed.utf8)
    } else {
      let path = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
      let expanded = (path as NSString).expandingTildeInPath
      let resolved: String
      if expanded.hasPrefix("/") {
        resolved = expanded
      } else {
        resolved = URL(
          fileURLWithPath: expanded,
          relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        ).standardizedFileURL.path
      }
      do {
        data = try SafeAttachmentReader.readRegularFileBounded(
          path: resolved, maxBytes: maxSchemaBytes, allowSecretPaths: false
        ).data
      } catch let e as Problem {
        throw CLIUsageError("Invalid --schema file: \(e.message)")
      }
    }
    guard let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
      let schema = parsed as? [String: Any]
    else {
      throw CLIUsageError("Invalid --schema JSON: expected a JSON Schema object.")
    }
    return schema
  }

  /// Extract a JSON value from either raw JSON text or a fenced ```json ... ``` Markdown block.
  static func extractJSON(from rawText: String) -> (value: Any, source: String)? {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let directData = trimmed.data(using: .utf8),
      let direct = try? JSONSerialization.jsonObject(with: directData, options: [.fragmentsAllowed])
    {
      return (direct, "raw")
    }

    // Search fenced code blocks (prefer ```json blocks, scanning from last to first for final answer).
    let pattern = #"```(?:json|JSON)?\s*\n([\s\S]*?)```"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
    let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
    let matches = regex.matches(in: trimmed, options: [], range: fullRange)
    for match in matches.reversed() {
      guard match.numberOfRanges >= 2, let bodyRange = Range(match.range(at: 1), in: trimmed) else {
        continue
      }
      let candidate = String(trimmed[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !candidate.isEmpty, let data = candidate.data(using: .utf8),
        let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
      else { continue }
      return (obj, "code_fence")
    }
    return nil
  }

  private static func matchesType(_ value: Any, typeName: String) -> Bool {
    switch typeName {
    case "null": return value is NSNull
    case "boolean": return isJSONBool(value)
    case "integer": return isJSONInteger(value)
    case "number": return isJSONNumber(value)
    case "string": return value is String
    case "array": return value is [Any]
    case "object": return value is [String: Any]
    default: return true
    }
  }

  static func validate(value: Any, schema: [String: Any], path: String = "$") -> [String] {
    var errors: [String] = []

    if let typeStr = schema["type"] as? String {
      if !matchesType(value, typeName: typeStr) {
        errors.append("\(path): expected type '\(typeStr)'")
        return errors
      }
    } else if let typeArr = schema["type"] as? [String], !typeArr.isEmpty {
      if !typeArr.contains(where: { matchesType(value, typeName: $0) }) {
        errors.append("\(path): expected one of types \(typeArr.joined(separator: ", "))")
        return errors
      }
    }

    if let allowed = schema["enum"] as? [Any] {
      if !allowed.contains(where: { jsonEqual(value, $0) }) {
        errors.append("\(path): value is not in allowed enum")
      }
    }

    if let expectedConst = schema["const"] {
      if !jsonEqual(value, expectedConst) {
        errors.append("\(path): value does not match const")
      }
    }

    if let anyOf = schema["anyOf"] as? [[String: Any]], !anyOf.isEmpty {
      let matched = anyOf.contains { validate(value: value, schema: $0, path: path).isEmpty }
      if !matched {
        errors.append("\(path): value did not satisfy anyOf")
      }
    }

    if let oneOf = schema["oneOf"] as? [[String: Any]], !oneOf.isEmpty {
      let matchCount = oneOf.filter { validate(value: value, schema: $0, path: path).isEmpty }.count
      if matchCount != 1 {
        errors.append("\(path): value matched \(matchCount) schemas in oneOf (expected 1)")
      }
    }

    if let s = value as? String {
      if let minLen = schema["minLength"] as? Int, s.count < minLen {
        errors.append("\(path): string length \(s.count) < minLength \(minLen)")
      }
      if let maxLen = schema["maxLength"] as? Int, s.count > maxLen {
        errors.append("\(path): string length \(s.count) > maxLength \(maxLen)")
      }
      if let pattern = schema["pattern"] as? String {
        if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
          let range = NSRange(s.startIndex..., in: s)
          if regex.firstMatch(in: s, options: [], range: range) == nil {
            errors.append("\(path): string does not match pattern '\(pattern)'")
          }
        }
      }
    }

    if let n = numericValue(value) {
      if let minVal = schema["minimum"].flatMap(numericValue), n < minVal {
        errors.append("\(path): number \(n) < minimum \(minVal)")
      }
      if let maxVal = schema["maximum"].flatMap(numericValue), n > maxVal {
        errors.append("\(path): number \(n) > maximum \(maxVal)")
      }
    }

    if let arr = value as? [Any] {
      if let minItems = schema["minItems"] as? Int, arr.count < minItems {
        errors.append("\(path): array length \(arr.count) < minItems \(minItems)")
      }
      if let maxItems = schema["maxItems"] as? Int, arr.count > maxItems {
        errors.append("\(path): array length \(arr.count) > maxItems \(maxItems)")
      }
      if let itemSchema = schema["items"] as? [String: Any] {
        for (idx, item) in arr.enumerated() {
          errors.append(contentsOf: validate(value: item, schema: itemSchema, path: "\(path)[\(idx)]"))
        }
      }
    }

    if let obj = value as? [String: Any] {
      if let req = schema["required"] as? [String] {
        for key in req where obj[key] == nil {
          errors.append("\(path): missing required property '\(key)'")
        }
      }
      let props = (schema["properties"] as? [String: [String: Any]]) ?? [:]
      for (key, propSchema) in props {
        if let propVal = obj[key] {
          errors.append(contentsOf: validate(value: propVal, schema: propSchema, path: "\(path).\(key)"))
        }
      }
      if let addProps = schema["additionalProperties"] {
        if isJSONBool(addProps), let allowExtra = addProps as? Bool, !allowExtra {
          for key in obj.keys.sorted() where props[key] == nil {
            errors.append("\(path): unexpected additional property '\(key)'")
          }
        } else if let addSchema = addProps as? [String: Any] {
          for key in obj.keys.sorted() where props[key] == nil {
            if let propVal = obj[key] {
              errors.append(contentsOf: validate(value: propVal, schema: addSchema, path: "\(path).\(key)"))
            }
          }
        }
      }
    }

    return errors
  }

  static func validateReplyText(_ text: String, against schema: [String: Any])
    -> (valid: Bool, parsed: Any?, source: String?, errors: [String])
  {
    guard let extracted = extractJSON(from: text) else {
      return (false, nil, nil, ["$: reply does not contain valid JSON (raw or fenced ```json block)"])
    }
    let errs = validate(value: extracted.value, schema: schema, path: "$")
    return (errs.isEmpty, extracted.value, extracted.source, errs)
  }
}
