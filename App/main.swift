import AppKit
import ApplicationServices

let arguments = Array(CommandLine.arguments.dropFirst())
if (arguments.isEmpty || arguments == ["--settings"]) && Bundle.main.bundleIdentifier != nil {
    umask(0o077)
    WorkerPaths.migrateLegacyStorageIfNeeded()
    WorkerPaths.ensureDefaultSettingsIfNeeded()
    guard DesktopQueue.takeOwnership() else { exit(73) }
    let app = NSApplication.shared
    let menu = GeminiMenu()
    app.setActivationPolicy(.accessory)
    app.delegate = menu
    withExtendedLifetime(menu) { app.run() }
    exit(0)
}

switch arguments {
case ["--help"], ["-h"]:
    log(
        """
        Gemini Worker \(workerAppVersion) — macOS Menu-Bar Scheduler, CLI & stdio MCP Server
        Usage:
          GeminiWorker [--settings]                  Run menu-bar app (inside Gemini Worker.app)
          GeminiWorker mcp                           Start stdio MCP server (gemini_worker)
          GeminiWorker health                        Check worker health, queue and usage
          GeminiWorker submit [--mode chat|task] [--model ...] [--project DIR] [--prompt TEXT]
          GeminiWorker followup <job_id> [--prompt TEXT]
          GeminiWorker status <job_id>
          GeminiWorker result <job_id> [--wait N]
          GeminiWorker watch [job_ids...] [--all-active] [--poll SEC] [--max-wait SEC] [--idle-alert SEC]
          GeminiWorker recover <job_id> [--current-only]
          GeminiWorker cancel <job_id>
          GeminiWorker clear-blocker --confirm [--keep-draft] [--cancel-queued]
          GeminiWorker usage [--refresh]
          GeminiWorker history [--limit N] [--state STATE] [--stats]
          GeminiWorker prune [--days N] [--keep N] [--dry-run] [--vacuum]
          GeminiWorker sync-skills                   Copy bundled SKILL.md to local agent skill dirs
          GeminiWorker install-cli                   Symlink ~/.local/bin/gemini-worker
          GeminiWorker serve                         Ensure menu-bar app is running
          GeminiWorker --check | --version | --help
        """)
    exit(0)
case ["--version"], ["-v"]:
    let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? workerAppVersion
    print(version)
    exit(0)
case ["--check"]:
    try checkQueue()
    try checkWorkerClient()
    try checkMCPServer()
    precondition(SidebarQueue.needsAttention("“后台测试”，需要注意"))
    precondition(SidebarQueue.needsAttention("“Test”, Needs attention"))
    precondition(!SidebarQueue.needsAttention("“标题，需要注意”"))
    var queue = SidebarQueue()
    queue.deferVisit("error", until: 90)
    precondition(queue.next(["error", "waiting", "other"], now: 3, excluding: ["waiting"]) == "other")
    precondition(queue.next(["error", "waiting"], now: 4) == "waiting")
    queue.deferVisit("waiting", until: 10)
    precondition(queue.next(["waiting", "error"], now: 8) == nil)
    precondition(queue.next(["error", "waiting"], now: 10) == "waiting")
    precondition(queue.next([], now: 11) == nil)
    precondition(queue.next(["error"], now: 12) == "error")
    precondition(readOnlyCommands.allSatisfy { allowsReadOnlyCommand($0) })
    for command in [nil, "pwd", "/bin/pwd\n", "/bin/pwd && id", "/usr/bin/uname -a", "adb devices"] {
        precondition(!allowsReadOnlyCommand(command))
    }
    for batch in ["/bin/pwd && /usr/bin/uname -m", "/bin/pwd; /usr/bin/true",
                  "/bin/pwd\n/usr/bin/true", "/bin/pwd&&/usr/bin/uname -m ; /usr/bin/true"] {
        precondition(allowsReadOnlyCommand(batch))
    }
    for batch in ["/bin/pwd; /usr/bin/uname -m > report.txt", "/bin/pwd && echo $HOME",
                  "/bin/pwd | /usr/bin/true", "/bin/pwd && ; /usr/bin/true",
                  "/bin/pwd && /usr/bin/true &&", "/bin/pwd; /usr/bin/uname -m extra",
                  "/bin/pwd\r\n/usr/bin/true"] {
        precondition(!allowsReadOnlyCommand(batch))
    }
    for command in ["/usr/bin/sw_vers -productVersion", "/bin/pwd -L",
                    "adb -s 192.0.2.1:5555 get-state", "adb -s 192.0.2.1:5555 shell wm size"] {
        precondition(canRememberCommand(command))
    }
    for command in ["/bin/pwd\n", "/bin/pwd && id", "adb devices",
                    "adb -s 192.0.2.1:5555 shell wm size 1080x1920",
                    "adb -s 192.0.2.1:5555 exec-out screencap -p > photo.png",
                    "adb -s 192.0.2.999:5555 get-state", "adb -s 192.0.2.1:+5555 get-state"] {
        precondition(!canRememberCommand(command))
    }
    let directoryBatch = "/bin/ls -la && /bin/pwd"
    var jevRules = ApprovalRules()
    precondition(!jevRules.shouldReviewWithJev(directoryBatch))
    precondition(!jevRules.shouldReviewWithJev("git status"))
    jevRules.jevEnabled = true
    precondition(jevRules.shouldReviewWithJev(directoryBatch))
    precondition(jevRules.shouldReviewWithJev("git status"))
    precondition(jevRules.shouldReviewWithJev("rm -rf /tmp/test"))
    precondition(jevRules.allows("/bin/pwd") && !jevRules.shouldReviewWithJev("/bin/pwd"))
    jevRules.allowedCommands = ["/bin/ls -la"]
    precondition(jevRules.allows(directoryBatch) && !jevRules.shouldReviewWithJev(directoryBatch))
    jevRules.reviewCommands = ["git status"]
    precondition(!jevRules.shouldReviewWithJev("git status"))
    jevRules.autoAllowBuiltInDiagnostics = false
    precondition(!jevRules.allows("/bin/pwd") && jevRules.shouldReviewWithJev("/bin/pwd"))
    let saved = Set(rememberableCommandParts(directoryBatch) ?? [])
    precondition(saved == ["/bin/ls -la", "/bin/pwd"])
    precondition(isRememberedCommand("/bin/pwd; /bin/ls -la", remembered: saved, builtIns: []))
    precondition(!isRememberedCommand("/bin/ls -l", remembered: saved, builtIns: defaultReadOnlyCommands))
    precondition(!isRememberedCommand("/bin/ls -la; git status", remembered: saved, builtIns: defaultReadOnlyCommands))
    let jevRequest = try JevReview.request(for: "git status", key: "offline-test-key")
    let payload = String(decoding: jevRequest.httpBody!, as: UTF8.self)
    precondition(payload.contains("git status") && payload.contains("safe_to_auto_allow"))
    precondition(!payload.contains("offline-test-key"))
    let positive = Data(#"{"answers":{"safe_to_auto_allow":{"type":"noul","noul":0.95}}}"#.utf8)
    let uncertain = Data(#"{"answers":{"safe_to_auto_allow":{"type":"noul","noul":0.79}}}"#.utf8)
    precondition(JevReview.evaluate(positive, status: 200) == .approved(score: 0.95))
    precondition(JevReview.evaluate(positive, status: 503) == .unavailable(reason: "HTTP 503"))
    precondition(JevReview.evaluate(uncertain, status: 200) == .rejected(score: 0.79))
    precondition(JevReview.evaluate(uncertain, status: 200, threshold: 0.75) == .approved(score: 0.79))
    let host = "192.0.2.1"
    let setup = [
        #"export ANDROID_HOME="$HOME/android-sdk""#,
        #"export ANDROID_USER_HOME="$HOME/.android""#,
        "unset ANDROID_PREFS_ROOT",
        #"export PATH="$ANDROID_HOME/platform-tools:$PATH""#,
    ]
    let deviceAndDiagnostic = (setup + ["adb devices", "/usr/bin/whoami"]).joined(separator: "\n")
    precondition(jevRules.shouldReviewWithJev(deviceAndDiagnostic))
    jevRules.trustedADBHosts = [host]
    precondition(jevRules.shouldReviewWithJev(deviceAndDiagnostic))
    precondition(jevRules.shouldReviewWithJev("adb connect \(host):41327 && /usr/bin/whoami"))
    precondition(!jevRules.shouldReviewWithJev("adb connect \(host):41327"))
    for separator in ["\n", "; ", "  "] {
        let workflow = (setup + ["adb connect \(host):41327 || true", "adb devices"]).joined(separator: separator)
        precondition(adbConnectionHost(workflow) == host)
        precondition(isTrustedADBConnection(workflow, hosts: [host]))
        precondition(!isTrustedADBConnection(workflow, hosts: ["192.0.2.2"]))
        let listing = (setup + ["adb devices"]).joined(separator: separator)
        precondition(isTrustedADBConnection(listing, hosts: [host]))
        precondition(!isTrustedADBConnection(listing, hosts: []))
        precondition(!isTrustedADBConnection(listing, hosts: [host], sdkRoots: ["Library/Android/sdk"]))
    }
    precondition(isTrustedADBConnection("adb connect \(host):5555 && adb devices -l", hosts: [host]))
    precondition(isTrustedADBConnection("adb devices", hosts: [host]))
    for command in [
        "adb connect \(host):0", "adb connect \(host):70000", "adb connect 192.0.2.01:5555",
        "adb connect \(host):5555; adb shell id",
        "adb connect \(host):5555 || /usr/bin/true",
        "adb connect \(host):5555 && adb connect 192.0.2.2:5555",
        "export PATH=/tmp:$PATH; adb connect \(host):5555",
        "adb connect \(host):5555 > result.txt", "adb pair \(host):5555 123456",
    ] {
        precondition(!isTrustedADBConnection(command, hosts: [host]))
    }
    var policy = ApprovalRules()
    precondition(policy.trustedADBHosts.isEmpty && policy.jevConfigurationPath == nil)
    policy.allowedDiagnostics = ["/bin/pwd"]
    policy.allowedCommands = ["/bin/ls -la", "git status"]
    policy.reviewCommands = ["/bin/pwd"]
    precondition(policy.allows("/bin/ls -la"))
    precondition(!policy.allows("/bin/pwd; /bin/ls -la"))
    precondition(!policy.allows("git status") && !policy.allows("/usr/bin/true"))
    policy.trustedADBHosts = [host]
    policy.adbSDKRoots = ["Android/local-sdk"]
    var customSDK = setup
    customSDK[0] = #"export ANDROID_HOME="$HOME/Android/local-sdk""#
    precondition(policy.allows((customSDK + ["adb connect \(host):5555"]).joined(separator: "\n")))
    precondition(!policy.allows((setup + ["adb connect \(host):5555"]).joined(separator: "\n")))
    policy.reviewCommands.append("adb devices")
    precondition(!policy.allows((customSDK + ["adb connect \(host):5555 || true", "adb devices"]).joined(separator: "  ")))
    var composed = ApprovalRules()
    composed.trustedADBHosts = [host]
    composed.allowedCommands = ["/bin/ls -la"]
    let mixed = "/bin/pwd && /bin/ls -la;\n adb connect \(host):41327 || true\n adb devices"
    let withSetup = (setup + ["adb connect \(host):5555 || true", "adb devices", "/bin/ls -la"])
        .joined(separator: ";\n")
    precondition(composed.allows(mixed) && composed.allows(withSetup))
    let listWithSetup = (setup + ["adb devices", "/bin/ls -la"]).joined(separator: ";\n")
    precondition(composed.allows(listWithSetup))
    precondition(!composed.allows("/bin/pwd && adb connect 192.0.2.2:5555"))
    precondition(!composed.allows(mixed + "\n adb shell id"))
    let newListing = "adb connect \(host):41327 && /bin/ls -l"
    precondition(!composed.allows(newListing))
    composed.recordManualApproval(newListing, remember: true)
    precondition(composed.allowedCommands.contains("/bin/ls -l") && composed.allows(newListing))
    composed.reviewCommands = [setup[3]]
    precondition(!composed.allows(withSetup))
    composed.reviewCommands = ["adb devices"]
    precondition(!composed.allows(mixed) && !composed.allows(withSetup) && !composed.allows(listWithSetup))
    composed.recordManualApproval(mixed, remember: true)
    composed.recordManualApproval(mixed, remember: false)
    precondition(composed.approvalHistory == [newListing, mixed, mixed])
    precondition(!composed.allows(mixed))
    var yolo = ApprovalRules()
    precondition(!yolo.allowsEverything && !yolo.autoApprovesUnderYolo("/bin/pwd"))
    yolo.autoAllowAllCommands = true
    precondition(yolo.allowsEverything && yolo.autoApprovesUnderYolo("rm -rf /tmp/test"))
    yolo.reviewCommands = ["git status"]
    precondition(!yolo.autoApprovesUnderYolo("git status"))
    let encodedYolo = try JSONEncoder().encode(yolo)
    let decodedYolo = try JSONDecoder().decode(ApprovalRules.self, from: encodedYolo)
    precondition(decodedYolo == yolo && decodedYolo.allowsEverything)
    let legacyJSON = Data(#"""
        {"version":1,"autoAllowBuiltInDiagnostics":true,"allowedDiagnostics":[],"allowedCommands":[],
         "trustedADBHosts":[],"adbSDKRoots":["Library/Android/sdk"],"reviewCommands":[],"jevEnabled":false}
        """#.utf8)
    let legacyRules = try JSONDecoder().decode(ApprovalRules.self, from: legacyJSON)
    precondition(!legacyRules.allowsEverything)
    let encodedRules = try JSONEncoder().encode(policy)
    let decodedRules = try JSONDecoder().decode(ApprovalRules.self, from: encodedRules)
    precondition(decodedRules == policy)
    precondition(decodedRules.markedScriptsEnabled)
    precondition(extractMarkedLocalScript(from: "请加上 # gemini-worker:run 标记\ngit push") == nil)
    precondition(extractMarkedLocalScript(from: "# gemini-worker:run\n# only comment") == nil)
    let workerPartial = extractMarkedLocalScript(from: "# gemini-worker:run\ngit push origin main\n")
    precondition(workerPartial?.command == "git push origin main" && workerPartial?.isComplete == false)
    let workerComplete = extractMarkedLocalScript(from: "# gemini-worker:run\ngit push origin main\n# gemini-worker:end\n")
    precondition(workerComplete?.command == "git push origin main" && workerComplete?.isComplete == true)
    precondition(workerPartial?.id == workerComplete?.id)
    // Legacy # gemini-ax:run / # gemini-ax:end compatibility
    precondition(extractMarkedLocalScript(from: "请加上 # gemini-ax:run 标记\ngit push") == nil)
    precondition(extractMarkedLocalScript(from: "# gemini-ax:run\n# only comment") == nil)
    let partialScript = extractMarkedLocalScript(from: "# gemini-ax:run\ngit push origin main\n")
    precondition(partialScript?.command == "git push origin main" && partialScript?.isComplete == false)
    let completeScript = extractMarkedLocalScript(from: "# gemini-ax:run\ngit push origin main\n# gemini-ax:end\n")
    precondition(completeScript?.command == "git push origin main" && completeScript?.isComplete == true)
    precondition(partialScript?.id == completeScript?.id && completeScript?.id == workerComplete?.id)
    let mdSample = """
    下面这条 # gemini-worker:run 脚本将自动执行：

    ```bash
    # gemini-worker:run
    echo "hello"
    # gemini-worker:end
    ```

    ```bash
    echo "normal example"
    ```
    """
    let mdScripts = extractMarkedLocalScripts(fromMarkdown: mdSample)
    precondition(mdScripts.count == 1 && mdScripts[0].command == #"echo "hello""# && mdScripts[0].isComplete)
    log("命令匹配测试通过。")
    exit(0)
default:
    umask(0o077)
    do {
        let code = try runWorkerCLI(arguments)
        exit(code)
    } catch let e as Problem {
        fputs("Error: \(e.message)\n", stderr)
        exit(1)
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
