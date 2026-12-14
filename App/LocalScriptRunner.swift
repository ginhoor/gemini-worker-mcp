import CryptoKit
import Darwin
import Foundation

struct MarkedLocalScript: Equatable {
    let id: String
    let command: String
    let isComplete: Bool
}

struct LocalScriptResult {
    let exitCode: Int32
    let output: String
    let timedOut: Bool

    var succeeded: Bool { !timedOut && exitCode == 0 }
}

func localScriptHash(_ command: String) -> String {
    let digest = SHA256.hash(data: Data(command.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

func isMarkedLocalScriptHeader(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    for tag in ["# gemini-worker:run", "# gemini-ax:run"] {
        if trimmed == tag || trimmed.hasPrefix(tag + " ") {
            return true
        }
    }
    return false
}

func isMarkedLocalScriptFooter(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    return trimmed == "# gemini-worker:end" || trimmed == "# gemini-ax:end"
}

func containsMarkedLocalScriptTag(_ text: String) -> Bool {
    text.contains("gemini-worker:run") || text.contains("gemini-ax:run")
}

func extractMarkedLocalScript(from text: String) -> MarkedLocalScript? {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    guard let firstIndex = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
        return nil
    }
    guard isMarkedLocalScriptHeader(lines[firstIndex]) else {
        return nil
    }
    var bodyLines = Array(lines[(firstIndex + 1)...])
    var isComplete = false
    if let endIndex = bodyLines.firstIndex(where: isMarkedLocalScriptFooter) {
        bodyLines = Array(bodyLines[..<endIndex])
        isComplete = true
    }
    let hasExecutableLine = bodyLines.contains { line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && !trimmed.hasPrefix("#")
    }
    guard hasExecutableLine else { return nil }
    let command = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !command.isEmpty else { return nil }
    return MarkedLocalScript(id: localScriptHash(command), command: command, isComplete: isComplete)
}

func extractMarkedLocalScripts(fromMarkdown markdown: String) -> [MarkedLocalScript] {
    let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var scripts: [MarkedLocalScript] = []
    var seenIDs: Set<String> = []
    var inFence = false
    var fenceBuffer: [String] = []
    for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            if inFence {
                let block = fenceBuffer.joined(separator: "\n")
                if let script = extractMarkedLocalScript(from: block),
                   seenIDs.insert(script.id).inserted {
                    scripts.append(MarkedLocalScript(id: script.id, command: script.command, isComplete: true))
                }
                fenceBuffer.removeAll()
                inFence = false
            } else {
                inFence = true
                fenceBuffer.removeAll()
            }
        } else if inFence {
            fenceBuffer.append(line)
        }
    }
    if !scripts.isEmpty { return scripts }

    // Fallback: Copy response may copy plain text without ``` fences.
    var index = 0
    while index < lines.count {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        if isMarkedLocalScriptHeader(trimmed) {
            var end = index + 1
            while end < lines.count {
                if isMarkedLocalScriptFooter(lines[end]) {
                    let block = lines[index...end].joined(separator: "\n")
                    if let script = extractMarkedLocalScript(from: block),
                       seenIDs.insert(script.id).inserted {
                        scripts.append(MarkedLocalScript(id: script.id, command: script.command, isComplete: true))
                    }
                    index = end
                    break
                }
                end += 1
            }
        }
        index += 1
    }
    return scripts
}

enum LocalScriptRunner {
    static var logFile: URL {
        WorkerPaths.data.appendingPathComponent("last-run.log")
    }

    static func run(_ command: String, timeout: TimeInterval = 180) async -> LocalScriptResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = executeSync(command, timeout: timeout)
                saveLog(command: command, result: result)
                continuation.resume(returning: result)
            }
        }
    }

    private static func executeSync(_ command: String, timeout: TimeInterval) -> LocalScriptResult {
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            return LocalScriptResult(exitCode: -1, output: L("无法创建管道。", "Failed to create pipe."), timedOut: false)
        }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)

        var env = ProcessInfo.processInfo.environment
        let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(extraPaths):\(existing)"
        } else {
            env["PATH"] = extraPaths
        }

        let argvStrings = ["/bin/zsh", "-lc", command]
        let envStrings = env.map { "\($0.key)=\($0.value)" }
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in argv { free(ptr) }
            for ptr in envp { free(ptr) }
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, writeFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, writeFD, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, readFD)
        posix_spawn_file_actions_addclose(&actions, writeFD)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Place child in its own process group (pgid == child pid) so timeout kills the whole subtree.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, "/bin/zsh", &actions, &attr, &argv, &envp)
        close(writeFD)
        guard spawnStatus == 0, pid > 0 else {
            close(readFD)
            let errMsg = String(cString: strerror(spawnStatus))
            return LocalScriptResult(
                exitCode: -1,
                output: L("无法启动 /bin/zsh：\(errMsg)", "Failed to launch /bin/zsh: \(errMsg)"),
                timedOut: false
            )
        }

        // Read bounded output in chunks so runaway stdout cannot exhaust memory.
        let maxCaptureBytes = 16_384
        var collected = Data()
        var truncated = false
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global(qos: .utility).async {
            defer {
                close(readFD)
                reader.leave()
            }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(readFD, &buffer, buffer.count)
                if n > 0 {
                    if collected.count < maxCaptureBytes {
                        let take = min(n, maxCaptureBytes - collected.count)
                        collected.append(contentsOf: buffer[0..<take])
                        if take < n { truncated = true }
                    } else {
                        truncated = true
                    }
                } else if n == 0 {
                    break
                } else if errno != EINTR {
                    break
                }
            }
        }

        var rawStatus: Int32 = 0
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let waited = waitpid(pid, &rawStatus, 0)
                if waited == pid || (waited < 0 && errno != EINTR) {
                    break
                }
            }
            done.signal()
        }

        let timedOut = done.wait(timeout: .now() + max(0.2, timeout)) == .timedOut
        if timedOut {
            _ = kill(-pid, SIGTERM)
            _ = kill(pid, SIGTERM)
            if done.wait(timeout: .now() + 2.0) == .timedOut {
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
                _ = done.wait(timeout: .now() + 2.0)
            }
        }
        _ = reader.wait(timeout: .now() + 2.0)

        var text = String(decoding: collected, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if truncated {
            text += "\n... (output truncated)"
        }
        let exitCode: Int32
        if timedOut {
            exitCode = -1
        } else if (rawStatus & 0x7f) == 0 {
            exitCode = (rawStatus >> 8) & 0xff
        } else {
            exitCode = 128 + (rawStatus & 0x7f)
        }
        return LocalScriptResult(exitCode: exitCode, output: text, timedOut: timedOut)
    }

    private static func saveLog(command: String, result: LocalScriptResult) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let status = result.timedOut ? "TIMEOUT" : "EXIT \(result.exitCode)"
        let entry = """
        [\(timestamp)] \(status)
        --- COMMAND ---
        \(command)
        --- OUTPUT ---
        \(result.output.isEmpty ? L("(无输出)", "(no output)") : result.output)
        """
        do {
            try FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try (entry + "\n").write(to: logFile, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path)
        } catch {
            axLog.notice("Failed to write local script log")
        }
    }
}
