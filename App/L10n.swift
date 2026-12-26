import Foundation
import os

let workerAppVersion = "4.0.2"

var resolvedAppVersion: String {
  if Bundle.main.bundleURL.pathExtension == "app",
    let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
    !ver.isEmpty
  {
    return ver
  }
  return workerAppVersion
}

var resolvedBundleIdentifier: String {
  if Bundle.main.bundleURL.pathExtension == "app",
    let id = Bundle.main.bundleIdentifier,
    !id.isEmpty
  {
    return id
  }
  return defaultBundleID
}

enum ResolvedLanguage: String, Equatable {
  case zh
  case en
}

enum AppLanguage: String, Codable, Equatable, CaseIterable {
  case auto
  case en
  case zh

  static func parse(_ raw: String?) -> AppLanguage {
    guard let raw else { return .auto }
    switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "zh", "zh-hans", "zh-cn", "zh-hant", "zh-tw", "chinese":
      return .zh
    case "en", "en-us", "en-gb", "english":
      return .en
    default:
      return .auto
    }
  }

  var resolved: ResolvedLanguage {
    switch self {
    case .zh: return .zh
    case .en: return .en
    case .auto:
      let preferred = Locale.preferredLanguages.first?.lowercased() ?? ""
      return preferred.hasPrefix("zh") ? .zh : .en
    }
  }

  static var current: AppLanguage {
    if let env = ProcessInfo.processInfo.environment["GEMINI_WORKER_LANG"], !env.isEmpty {
      return parse(env)
    }
    let configURL = WorkerPaths.resolvedClientConfig()
    if let data = try? Data(contentsOf: configURL),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let raw = json["language"] as? String
    {
      return parse(raw)
    }
    return .auto
  }
}

func L(_ zh: String, _ en: String, lang: AppLanguage? = nil) -> String {
  let effective = (lang ?? AppLanguage.current).resolved
  return effective == .zh ? zh : en
}

func L(_ zh: String, _ en: String, resolved: ResolvedLanguage) -> String {
  resolved == .zh ? zh : en
}

func detectPromptLanguage(_ text: String, configured: AppLanguage = AppLanguage.current)
  -> ResolvedLanguage
{
  if configured != .auto {
    return configured.resolved
  }
  var hasCJK = false
  var hasLatin = false
  for scalar in text.unicodeScalars {
    let v = scalar.value
    if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
      || (0xF900...0xFAFF).contains(v)
    {
      hasCJK = true
      break
    }
    if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
      hasLatin = true
    }
  }
  if hasCJK { return .zh }
  if hasLatin { return .en }
  return configured.resolved
}

// MARK: - Unified Runtime Logging (os.Logger + Rotating User Log File)

enum WorkerLogger {
  private static let queue = DispatchQueue(label: "GeminiWorker.logger", qos: .utility)
  private static let maxLogBytes: UInt64 = 2 * 1024 * 1024
  private static let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    f.timeZone = .current
    return f
  }()

  static let runtime = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? defaultBundleID, category: "Runtime")

  static var logDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/Gemini Worker", isDirectory: true)
  }

  static var logFile: URL {
    logDirectory.appendingPathComponent("worker.log")
  }

  static func info(_ message: String) {
    let scrubbed = SecretRedactor.redactForLogs(message)
    runtime.info("\(scrubbed, privacy: .private)")
    appendToFile(level: "INFO", message: scrubbed)
  }

  static func notice(_ message: String) {
    let scrubbed = SecretRedactor.redactForLogs(message)
    runtime.notice("\(scrubbed, privacy: .private)")
    appendToFile(level: "NOTICE", message: scrubbed)
  }

  static func error(_ message: String) {
    let scrubbed = SecretRedactor.redactForLogs(message)
    runtime.error("\(scrubbed, privacy: .private)")
    appendToFile(level: "ERROR", message: scrubbed)
  }

  private static func appendToFile(level: String, message: String) {
    // Only write daemon log file when running as the menu-bar app (never clutter test runs or CLI stdout).
    guard Bundle.main.bundleURL.pathExtension == "app",
      ProcessInfo.processInfo.environment["GEMINI_WORKER_DATA_DIR"] == nil
    else { return }
    let stamp = isoFormatter.string(from: Date())
    let line = "[\(stamp)] [\(level)] \(message)\n"
    queue.async {
      let fm = FileManager.default
      do {
        try fm.createDirectory(
          at: logDirectory, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        if let attrs = try? fm.attributesOfItem(atPath: logFile.path),
          let size = attrs[.size] as? NSNumber,
          size.uint64Value >= maxLogBytes
        {
          let rotated = logDirectory.appendingPathComponent("worker.log.1")
          try? fm.removeItem(at: rotated)
          try? fm.moveItem(at: logFile, to: rotated)
        }
        let data = Data(line.utf8)
        if fm.fileExists(atPath: logFile.path) {
          let handle = try FileHandle(forWritingTo: logFile)
          defer { try? handle.close() }
          handle.seekToEndOfFile()
          handle.write(data)
        } else {
          try data.write(to: logFile, options: .atomic)
          try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path)
        }
      } catch {
        // Never crash on log write failures.
      }
    }
  }
}
