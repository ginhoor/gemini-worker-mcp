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

struct ProcessGroupResult {
    let exitCode: Int32
    let data: Data
    let timedOut: Bool
    let cancelled: Bool
    let truncated: Bool
    let captureCapped: Bool
    let totalBytes: Int
    let launchError: String?
    let elapsedMs: Int
}

private final class PipeCaptureState {
    private let lock = NSLock()
    private let maxBytes: Int
    private var collected = Data()
    private var captureCapped = false
    private var totalBytes = 0
    private var finalized = false

    init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
    }

    func append(_ bytes: UnsafeRawBufferPointer) {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !finalized else { return }
        totalBytes += bytes.count
        if collected.count < maxBytes {
            let take = min(bytes.count, maxBytes - collected.count)
            collected.append(base.assumingMemoryBound(to: UInt8.self), count: take)
            if take < bytes.count { captureCapped = true }
        } else {
            captureCapped = true
        }
    }

    func finalizeAndSnapshot() -> (data: Data, captureCapped: Bool, totalBytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        finalized = true
        return (collected, captureCapped, totalBytes)
    }
}

enum ProcessGroupLauncher {
    /// Spawns `executable` in an isolated process group (`POSIX_SPAWN_SETPGROUP`), redirects child
    /// stdin to `/dev/null`, validates all `posix_spawn_*` return codes, pins the leader PID until
    /// group signalling finishes (preventing PID reuse and cleaning up `trap "" TERM` descendants),
    /// and captures stdout+stderr via a lock-guarded reader source up to `maxCaptureBytes`.
    static func runSync(
        executable: String,
        arguments: [String],
        cwd: String? = nil,
        cwdFD: Int32 = -1,
        environment: [String: String],
        timeout: TimeInterval,
        maxCaptureBytes: Int,
        killGraceSeconds: TimeInterval = 1.5,
        pollForCancel: Bool = false,
        isCancelled: () -> Bool = { false }
    ) -> ProcessGroupResult {
        let startNanos = DispatchTime.now().uptimeNanoseconds
        func elapsedMs() -> Int {
            let now = DispatchTime.now().uptimeNanoseconds
            return Int((now >= startNanos ? (now - startNanos) : 0) / 1_000_000)
        }
        func failResult(_ message: String) -> ProcessGroupResult {
            ProcessGroupResult(
                exitCode: -1,
                data: Data(),
                timedOut: false,
                cancelled: false,
                truncated: false,
                captureCapped: false,
                totalBytes: 0,
                launchError: message,
                elapsedMs: elapsedMs()
            )
        }

        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            return failResult(L("无法创建管道。", "Failed to create pipe."))
        }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)

        // Set readFD non-blocking so DispatchSourceRead drains cleanly without stalling.
        let readFlags = fcntl(readFD, F_GETFL, 0)
        if readFlags >= 0 {
            _ = fcntl(readFD, F_SETFL, readFlags | O_NONBLOCK)
        }

        let argvStrings = [executable] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in argv { free(ptr) }
            for ptr in envp { free(ptr) }
        }

        var actions: posix_spawn_file_actions_t?
        let initActionsRC = posix_spawn_file_actions_init(&actions)
        guard initActionsRC == 0 else {
            close(readFD)
            close(writeFD)
            return failResult("posix_spawn_file_actions_init failed: \(String(cString: strerror(initActionsRC)))")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var attr: posix_spawnattr_t?
        let initAttrRC = posix_spawnattr_init(&attr)
        guard initAttrRC == 0 else {
            close(readFD)
            close(writeFD)
            return failResult("posix_spawnattr_init failed: \(String(cString: strerror(initAttrRC)))")
        }
        defer { posix_spawnattr_destroy(&attr) }

        func checkSpawnRC(_ rc: Int32, _ op: String) -> ProcessGroupResult? {
            guard rc == 0 else {
                close(readFD)
                close(writeFD)
                return failResult("\(op) failed: \(String(cString: strerror(rc)))")
            }
            return nil
        }

        // Redirect child stdin to /dev/null so spawned commands can never steal MCP stdio input.
        if let err = checkSpawnRC(
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
            "posix_spawn_file_actions_addopen(/dev/null)"
        ) { return err }
        if let err = checkSpawnRC(
            posix_spawn_file_actions_adddup2(&actions, writeFD, STDOUT_FILENO),
            "posix_spawn_file_actions_adddup2(stdout)"
        ) { return err }
        if let err = checkSpawnRC(
            posix_spawn_file_actions_adddup2(&actions, writeFD, STDERR_FILENO),
            "posix_spawn_file_actions_adddup2(stderr)"
        ) { return err }
        if let err = checkSpawnRC(
            posix_spawn_file_actions_addclose(&actions, readFD),
            "posix_spawn_file_actions_addclose(readFD)"
        ) { return err }
        if let err = checkSpawnRC(
            posix_spawn_file_actions_addclose(&actions, writeFD),
            "posix_spawn_file_actions_addclose(writeFD)"
        ) { return err }

        if cwdFD >= 0 {
            let fchdirRC: Int32
            if #available(macOS 26.0, *) {
                fchdirRC = posix_spawn_file_actions_addfchdir(&actions, cwdFD)
            } else {
                fchdirRC = posix_spawn_file_actions_addfchdir_np(&actions, cwdFD)
            }
            if let err = checkSpawnRC(fchdirRC, "posix_spawn_file_actions_addfchdir") {
                return err
            }
        } else if let cwd, !cwd.isEmpty {
            let chdirRC: Int32
            if #available(macOS 26.0, *) {
                chdirRC = posix_spawn_file_actions_addchdir(&actions, cwd)
            } else {
                chdirRC = posix_spawn_file_actions_addchdir_np(&actions, cwd)
            }
            if let err = checkSpawnRC(chdirRC, "posix_spawn_file_actions_addchdir") {
                return err
            }
        }

        // Place child in its own process group (pgid == child pid) so timeout/cancel kills the whole subtree.
        if let err = checkSpawnRC(
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP)),
            "posix_spawnattr_setflags"
        ) { return err }
        if let err = checkSpawnRC(
            posix_spawnattr_setpgroup(&attr, 0),
            "posix_spawnattr_setpgroup"
        ) { return err }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, executable, &actions, &attr, &argv, &envp)
        close(writeFD)
        guard spawnStatus == 0, pid > 0 else {
            close(readFD)
            let errMsg = String(cString: strerror(spawnStatus))
            return failResult(L("无法启动 \(executable)：\(errMsg)", "Failed to launch \(executable): \(errMsg)"))
        }

        // Lock-guarded pipe capture via DispatchSourceRead so cancel closes readFD exactly once.
        let captureState = PipeCaptureState(maxBytes: maxCaptureBytes)
        let readQueue = DispatchQueue(label: "GeminiWorker.proc.read.\(pid)", qos: .utility)
        let readDone = DispatchSemaphore(value: 0)
        let readClosedLock = NSLock()
        var readSourceCancelled = false
        let readSource = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: readQueue)

        func cancelReadSource() {
            readClosedLock.lock()
            let shouldCancel = !readSourceCancelled
            readSourceCancelled = true
            readClosedLock.unlock()
            if shouldCancel {
                readSource.cancel()
            }
        }

        readSource.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = Darwin.read(readFD, &buffer, buffer.count)
                if n > 0 {
                    buffer.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            captureState.append(UnsafeRawBufferPointer(start: base, count: n))
                        }
                    }
                } else if n == 0 {
                    cancelReadSource()
                    break
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                } else {
                    cancelReadSource()
                    break
                }
            }
        }
        readSource.setCancelHandler {
            close(readFD)
            readDone.signal()
        }
        readSource.resume()

        // Single lifecycle owner: observe leader exit via kqueue WITHOUT calling waitpid yet.
        // Keeping the zombie un-reaped pins `pid` and PGID `-pid` in the kernel so PID reuse
        // cannot occur during SIGTERM/SIGKILL escalation against surviving descendants.
        let procQueue = DispatchQueue(label: "GeminiWorker.proc.exit.\(pid)", qos: .userInitiated)
        let exitSem = DispatchSemaphore(value: 0)
        let procSource = DispatchSource.makeProcessSource(
            identifier: pid, eventMask: .exit, queue: procQueue)
        procSource.setEventHandler {
            exitSem.signal()
        }
        procSource.resume()

        let effectiveTimeout = max(0.2, timeout)
        let deadline = DispatchTime.now() + effectiveTimeout
        var timedOut = false
        var cancelled = false
        var leaderExited = false

        if pollForCancel {
            while true {
                if isCancelled() {
                    cancelled = true
                    break
                }
                let now = DispatchTime.now()
                if now >= deadline {
                    timedOut = true
                    break
                }
                let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000.0
                let slice = min(0.05, max(0.005, remaining))
                if exitSem.wait(timeout: .now() + slice) == .success {
                    leaderExited = true
                    break
                }
            }
        } else {
            if exitSem.wait(timeout: deadline) == .success {
                leaderExited = true
            } else {
                timedOut = true
            }
        }

        var readFinished = false
        if timedOut || cancelled {
            // Leader is guaranteed un-reaped here -> PGID `-pid` is pinned in the kernel.
            _ = kill(-pid, SIGTERM)
            if !leaderExited {
                if exitSem.wait(timeout: .now() + max(0.1, killGraceSeconds)) == .success {
                    leaderExited = true
                }
            }
            // Always escalate SIGKILL to the process group if the leader survived OR any
            // descendant (e.g. `trap "" TERM`) still lives in the group.
            if !leaderExited || kill(-pid, 0) == 0 {
                _ = kill(-pid, SIGKILL)
                if !leaderExited {
                    _ = exitSem.wait(timeout: .now() + 2.0)
                }
                // Wait briefly for killed descendants to release the pipe write end.
                if readDone.wait(timeout: .now() + 0.5) == .success {
                    readFinished = true
                }
            }
        }

        procSource.cancel()
        var rawStatus: Int32 = 0
        while true {
            let waited = waitpid(pid, &rawStatus, 0)
            if waited == pid || (waited < 0 && errno != EINTR) {
                break
            }
        }

        // Wait up to 2.0s for remaining pipe bytes, then cancel reader source and snapshot safely.
        if !readFinished {
            if readDone.wait(timeout: .now() + 2.0) == .timedOut {
                cancelReadSource()
                _ = readDone.wait(timeout: .now() + 0.5)
            }
        }
        let snapshot = captureState.finalizeAndSnapshot()

        let exitCode: Int32
        if timedOut || cancelled {
            exitCode = -1
        } else if (rawStatus & 0x7f) == 0 {
            exitCode = (rawStatus >> 8) & 0xff
        } else {
            exitCode = 128 + (rawStatus & 0x7f)
        }
        return ProcessGroupResult(
            exitCode: exitCode,
            data: snapshot.data,
            timedOut: timedOut,
            cancelled: cancelled,
            truncated: snapshot.captureCapped,
            captureCapped: snapshot.captureCapped,
            totalBytes: snapshot.totalBytes,
            launchError: nil,
            elapsedMs: elapsedMs()
        )
    }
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
        var env = ProcessInfo.processInfo.environment
        let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(extraPaths):\(existing)"
        } else {
            env["PATH"] = extraPaths
        }

        let res = ProcessGroupLauncher.runSync(
            executable: "/bin/zsh",
            arguments: ["-lc", command],
            cwd: nil,
            environment: env,
            timeout: timeout,
            maxCaptureBytes: 16_384,
            killGraceSeconds: 2.0
        )
        if let err = res.launchError {
            return LocalScriptResult(exitCode: -1, output: err, timedOut: false)
        }
        var text = String(decoding: res.data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if res.truncated {
            text += "\n... (output truncated)"
        }
        return LocalScriptResult(exitCode: res.exitCode, output: text, timedOut: res.timedOut)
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
