import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

let defaultBundleID = "io.github.ginhoor.gemini-worker"

final class GeminiMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let menu = NSMenu()
  private let worker = DesktopQueue()
  private let state = MenuState()
  private var settingsWindow: NSWindow?
  private let headline = NSMenuItem(
    title: L(
      "Gemini Worker v\(resolvedAppVersion) · 正在启动",
      "Gemini Worker v\(resolvedAppVersion) · Starting"),
    action: nil, keyEquivalent: "")
  private let updateNotice = NSMenuItem(
    title: "", action: #selector(openReleasePage), keyEquivalent: "")
  private let counts = NSMenuItem(title: "", action: nil, keyEquivalent: "")
  private let usageLine = NSMenuItem(
    title: L("额度 · 尚未读取", "Usage · Not Loaded"), action: nil, keyEquivalent: "")
  private let pause = NSMenuItem(
    title: L("暂停派单", "Pause Dispatch"), action: #selector(toggleDispatch), keyEquivalent: "")
  private let checkUpdatesItem = NSMenuItem(
    title: L("检查更新…", "Check for Updates…"),
    action: #selector(checkForUpdatesManually), keyEquivalent: "")
  private var updateTimer: Timer?
  private var currentSymbol = ""

  private let status = NSMenuItem(
    title: L("正在连接 Gemini…", "Connecting to Gemini…"), action: nil, keyEquivalent: "")
  private let review = NSMenuItem(
    title: L("打开 Gemini 处理授权…", "Open Gemini to Approve…"),
    action: #selector(reviewCurrent), keyEquivalent: "")
  private var monitor: Monitor?
  private var escapeMonitor: GlobalEscapeMonitor?
  private var activePID: pid_t?
  private var connection = UUID()
  private var rules: ApprovalRules?
  private var approving = false
  private var runningLocalScript = false
  private var stabilityCheckWork: DispatchWorkItem?
  private var reconnectWork: DispatchWorkItem?
  private var reconnectPID: pid_t?
  private var reconnectAttempts = 0
  private var scriptStability: [String: Date] = [:]
  private var pendingLocalScripts: [CommandReview] = []
  private var presentedReviews: [CommandReview] = []
  private var attemptedReviews: [CommandReview] = []
  private var panel: CommandReviewPanel?
  private var toastPanel: ScriptToastPanel?
  private var toastDismissWork: DispatchWorkItem?
  private lazy var reviewSound = NSSound(named: "Tink")
  private lazy var successSound = NSSound(named: "Hero")
  private lazy var failureSound = NSSound(named: "Basso")
  private var pendingGeminiCardsCount = 0
  private var pendingLocalScriptsCount = 0
  private var pendingCount: Int { pendingGeminiCardsCount + pendingLocalScriptsCount }
  private static let handledScriptHashesKey = "handledLocalScriptHashes"
  private var handledScriptHashes: [String] =
    UserDefaults.standard.stringArray(forKey: handledScriptHashesKey) ?? []

  func applicationDidFinishLaunching(_ notification: Notification) {
    menu.delegate = self
    menu.autoenablesItems = false
    status.target = self
    review.target = self
    rules = try? ApprovalRules.loadOrMigrate()

    let settings = NSMenuItem(
      title: L("设置…", "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
    settings.target = self
    pause.target = self
    updateNotice.target = self
    updateNotice.isHidden = true
    checkUpdatesItem.target = self
    headline.isEnabled = false
    counts.isEnabled = false
    usageLine.isEnabled = false
    menu.addItem(headline)
    menu.addItem(updateNotice)
    menu.addItem(counts)
    menu.addItem(usageLine)
    menu.addItem(status)
    menu.addItem(.separator())
    menu.addItem(pause)
    menu.addItem(review)
    menu.addItem(.separator())
    menu.addItem(settings)
    menu.addItem(checkUpdatesItem)
    let quit = NSMenuItem(
      title: L("退出 Gemini Worker", "Quit Gemini Worker"),
      action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    quit.target = NSApp
    menu.addItem(quit)
    statusItem.menu = menu
    statusItem.autosaveName = "GeminiWorkerMenu"

    if let cachedUpdate = UpdateChecker.loadCached() {
      state.update = cachedUpdate
    }
    scheduleAutomaticUpdateChecks()

    worker.onStatus = { [weak self] value in
      guard let self else { return }
      self.state.snapshot = value
      self.refreshSystemPermissions()
      self.refreshIcon()
      if self.state.accessibilityTrusted
        && !NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID).isEmpty
      {
        if self.monitor == nil {
          self.connect()
        } else if let registered = self.monitor?.registeredAppNotificationCount,
          registered == 0
            || (shouldRetryAXObserverRegistration(
              registeredCount: registered,
              expectedCount: Monitor.expectedAppNotificationCount) && self.reconnectAttempts == 0),
          self.reconnectWork == nil,
          value.state != "open_gemini" && value.state != "starting"
        {
          self.connect(force: true)
        }
      }
    }
    worker.onUsage = { [weak self] usage in
      guard let self else { return }
      self.state.usage = usage
      self.refreshIcon()
    }
    worker.onRequestAXReconnect = { [weak self] in
      self?.connect(force: true)
    }
    let escMon = GlobalEscapeMonitor(
      isEnabled: {
        (try? Preferences.load().doubleEscKillSwitch) ?? Preferences.defaultDoubleEscKillSwitch
      },
      onTrigger: { [weak self] in
        DispatchQueue.main.async {
          self?.refreshIcon()
          self?.showToast(
            title: L("双击 Esc 急停已触发", "Double-Esc Emergency Stop Triggered"),
            subtitle: L("已暂停派单并中止当前 AX 等待，点菜单栏「恢复派单」继续。", "Dispatch paused and active AX wait aborted. Resume from menu bar."),
            succeeded: false
          )
        }
      }
    )
    escMon.start()
    escapeMonitor = escMon
    worker.start()
    if Array(CommandLine.arguments.dropFirst()) == ["--settings"] {
      openSettings()
    }

    let notifications = NSWorkspace.shared.notificationCenter
    for name in [
      NSWorkspace.didLaunchApplicationNotification,
      NSWorkspace.didTerminateApplicationNotification,
    ] {
      notifications.addObserver(
        self, selector: #selector(workspaceChanged), name: name, object: nil)
    }
    connect()
  }

  deinit {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    updateTimer?.invalidate()
    stabilityCheckWork?.cancel()
    reconnectWork?.cancel()
    escapeMonitor?.stop()
    monitor?.stopObserving()
  }

  func menuWillOpen(_ menu: NSMenu) {
    reloadRules()
    refreshIcon()
    connect()
    monitor?.scheduleScan()
  }

  @objc private func workspaceChanged(_ notification: Notification) {
    guard
      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
      app.bundleIdentifier == geminiBundleID
    else { return }
    DispatchQueue.main.async { [weak self] in self?.connect() }
  }

  @objc private func refreshConnection() {
    connect(force: true)
  }

  @objc private func openAccessibilitySettings() {
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
      ),
      NSWorkspace.shared.open(url)
    else {
      updateStatus(
        L("无法打开辅助功能设置，点此重试", "Could not open Accessibility settings — click to retry"),
        action: #selector(openAccessibilitySettings))
      return
    }
  }

  private func markScriptHandled(_ id: String) {
    guard !handledScriptHashes.contains(id) else { return }
    handledScriptHashes.append(id)
    if handledScriptHashes.count > 100 {
      handledScriptHashes = Array(handledScriptHashes.suffix(100))
    }
    UserDefaults.standard.set(handledScriptHashes, forKey: Self.handledScriptHashesKey)
  }

  private func reloadRules() {
    let current = try? ApprovalRules.load()
    if current != rules {
      rules = current
    }
    monitor?.readScriptsEnabled = (rules?.markedScriptsEnabled == true)
  }

  private func refreshApprovalStatus() {
    guard monitor != nil, !approving, !runningLocalScript else { return }
    if rules == nil {
      updateStatus(L("规则 JSON 无法读取，自动放行已暂停", "Cannot read rules.json; auto-allow paused"))
    } else if rules?.autoApprovesGeminiCard() == true {
      updateStatus(
        pendingGeminiCardsCount > 0
          ? L(
            "\(pendingGeminiCardsCount) 条 Gemini 授权 · 直通自动放行中",
            "\(pendingGeminiCardsCount) Gemini card(s) · Pass-through auto-allowing")
          : L("正在监听 Gemini（全部自动允许）", "Watching Gemini (Auto-Allow On)"))
    } else if pendingGeminiCardsCount > 0 {
      updateStatus(
        L(
          "\(pendingGeminiCardsCount) 条 Gemini 授权待你在客户端处理",
          "\(pendingGeminiCardsCount) Gemini approval(s) waiting in Gemini.app"))
    } else if pendingLocalScriptsCount > 0 {
      updateStatus(
        L(
          "\(pendingLocalScriptsCount) 条本机脚本待审核",
          "\(pendingLocalScriptsCount) local script(s) pending review"))
    } else {
      updateStatus(
        L(
          "正在监听 Gemini（授权由你在客户端决定）",
          "Watching Gemini (Manual Approval in Gemini)"))
    }
  }

  private func refreshSystemPermissions() {
    let trusted = AXIsProcessTrusted()
    if state.accessibilityTrusted != trusted {
      state.accessibilityTrusted = trusted
    }
    let loginStatus = SMAppService.mainApp.status
    if state.login != loginStatus {
      state.login = loginStatus
    }
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    refreshSystemPermissions()
    connect()
  }

  private func connect(force: Bool = false) {
    refreshSystemPermissions()
    let trusted = state.accessibilityTrusted
    let apps =
      trusted ? NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID) : []
    let pid = apps.count == 1 ? apps.first?.processIdentifier : nil
    if !force && pid != nil && pid == activePID && monitor != nil { return }

    monitor?.stopObserving()
    reconnectWork?.cancel()
    reconnectWork = nil
    monitor = nil
    activePID = nil
    if pid != reconnectPID {
      reconnectPID = pid
      reconnectAttempts = 0
    }
    pendingGeminiCardsCount = 0
    pendingLocalScriptsCount = 0
    pendingLocalScripts.removeAll()
    presentedReviews.removeAll()
    attemptedReviews.removeAll()
    approving = false
    hideReview()
    connection = UUID()
    guard trusted else {
      updateStatus(
        L("打开辅助功能设置…", "Open Accessibility Settings…"),
        action: #selector(openAccessibilitySettings))
      return
    }
    guard let pid else {
      updateStatus(L("等待 Gemini 启动", "Waiting for Gemini"))
      return
    }

    let currentConnection = connection
    let newMonitor = Monitor(
      pid: pid,
      readScriptsEnabled: rules?.markedScriptsEnabled == true
    ) { [weak self] count, reviews in
      guard let self, self.connection == currentConnection else { return }
      self.updatePending(count: count, reviews: reviews)
    }
    guard newMonitor.observe(pid: pid) else {
      updateStatus(
        L("连接失败，点此重连", "Connection failed — click to retry"),
        action: #selector(refreshConnection))
      return
    }
    monitor = newMonitor
    activePID = pid
    if !shouldRetryAXObserverRegistration(
      registeredCount: newMonitor.registeredAppNotificationCount,
      expectedCount: Monitor.expectedAppNotificationCount)
    {
      reconnectAttempts = 0
    } else if let delay = axReconnectRetryDelay(attempt: reconnectAttempts) {
      reconnectAttempts += 1
      let expectedPID = pid
      let work = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.reconnectWork = nil
        if self.activePID == expectedPID,
          let registered = self.monitor?.registeredAppNotificationCount,
          shouldRetryAXObserverRegistration(
            registeredCount: registered,
            expectedCount: Monitor.expectedAppNotificationCount)
        {
          self.connect(force: true)
        }
      }
      reconnectWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    updateStatus(L("正在检查 Gemini…", "Inspecting Gemini…"))
    newMonitor.scheduleScan()
  }

  private func updateStatus(_ title: String, action: Selector? = nil) {
    if status.title != title { status.title = title }
    status.action = action
    status.isEnabled = action != nil
    let busy = approving || runningLocalScript
    review.isHidden = pendingCount == 0
    if pendingLocalScriptsCount > 0 {
      review.title = L("审核本机脚本…", "Review Local Script…")
    } else {
      review.title = L("打开 Gemini 处理授权…", "Open Gemini to Approve…")
    }
    review.isEnabled = monitor != nil && !busy
    refreshIcon()
  }

  private func refreshIcon() {
    guard let button = statusItem.button else { return }
    let value = state.snapshot
    let paused = FileManager.default.fileExists(atPath: WorkerPaths.paused.path)
    pause.title = paused ? L("继续派单", "Resume Dispatch") : L("暂停派单", "Pause Dispatch")
    let subtitle = paused ? L("已暂停派单", "Dispatch Paused") : value.description
    headline.title = "Gemini Worker v\(resolvedAppVersion) · " + subtitle
    if let upd = state.update, upd.isUpdateAvailable(for: resolvedAppVersion) {
      updateNotice.title = L(
        "✨ 发现新版本 v\(upd.latest_version)（点击查看）",
        "✨ Update Available: v\(upd.latest_version)")
      updateNotice.toolTip = L(
        "当前版本 v\(resolvedAppVersion)，点击打开 GitHub Release 页面。",
        "Current v\(resolvedAppVersion). Click to open GitHub Releases.")
      updateNotice.isHidden = false
      updateNotice.isEnabled = true
    } else {
      updateNotice.isHidden = true
    }
    checkUpdatesItem.isEnabled = !state.isCheckingUpdate
    checkUpdatesItem.title =
      state.isCheckingUpdate
      ? L("正在检查更新…", "Checking for Updates…")
      : L("检查更新…", "Check for Updates…")
    counts.title = L(
      "运行中 \(value.running) / \(value.limit)    排队 \(value.waiting)",
      "Running \(value.running) / \(value.limit)    Queued \(value.waiting)")
    if let usage = state.usage {
      usageLine.title = L("额度 · ", "Usage · ") + usage.summary
      var tips = usage.items.map { item in
        let reset = item.reset_text.map { " (\($0))" } ?? ""
        return L(
          "\(item.label)：已用 \(item.percent_used)% / 剩余 \(item.percent_remaining)%\(reset)",
          "\(item.label): \(item.percent_used)% used / \(item.percent_remaining)% left\(reset)")
      }
      if let credits = usage.credits_remaining {
        tips.append(L("剩余点数：\(credits)", "Credits remaining: \(credits)"))
      }
      if let updated = usage.updated_text {
        tips.append(updated)
      }
      usageLine.toolTip = tips.joined(separator: "\n")
    } else {
      usageLine.title = L("额度 · 尚未读取", "Usage · Not Loaded")
      usageLine.toolTip = L(
        "有任务运行时每 1 分钟、空闲时每 30 分钟自动读取 Gemini 用量限额。",
        "Polls Gemini usage limits every 1 min while active and every 30 min while idle.")
    }
    let symbol: String
    if pendingCount > 0 {
      symbol = "exclamationmark.shield"
    } else if paused {
      symbol = "pause.circle.fill"
    } else if value.running > 0 {
      symbol = "sparkles.rectangle.stack.fill"
    } else if value.state == "ready" {
      symbol = "sparkles"
    } else if value.state == "open_gemini" || value.state == "starting" {
      symbol = "moon.zzz"
    } else {
      symbol = "exclamationmark.circle"
    }
    if currentSymbol != symbol {
      button.image =
        NSImage(systemSymbolName: symbol, accessibilityDescription: subtitle)
        ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: subtitle)
      currentSymbol = symbol
    }
    var tooltipParts = [headline.title, counts.title]
    if let upd = state.update, upd.isUpdateAvailable(for: resolvedAppVersion) {
      tooltipParts.append(L("有新版本 v\(upd.latest_version)", "Update v\(upd.latest_version)"))
    }
    if let usage = state.usage { tooltipParts.append(L("额度 ", "Usage ") + usage.summary) }
    tooltipParts.append(status.title)
    let tooltip = tooltipParts.joined(separator: " · ")
    button.toolTip = tooltip
    button.setAccessibilityLabel(tooltip)
  }

  @objc private func toggleDispatch() {
    do {
      let url = WorkerPaths.paused
      if FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
        EmergencyStop.shared.clear()
      } else {
        try Data().write(to: url, options: .atomic)
      }
      QueueNotify.postQueueChanged()
      refreshIcon()
    } catch {
      NSAlert(error: error).runModal()
    }
  }

  @objc private func openReleasePage() {
    let raw = state.update?.release_url
    guard let url = URL(string: UpdateChecker.validatedReleaseURL(raw)) else { return }
    NSWorkspace.shared.open(url)
  }

  private func scheduleAutomaticUpdateChecks() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
      self?.runBackgroundUpdateCheckIfDue()
    }
    updateTimer?.invalidate()
    updateTimer = Timer.scheduledTimer(
      withTimeInterval: UpdateChecker.autoCheckInterval, repeats: true
    ) { [weak self] _ in
      self?.runBackgroundUpdateCheckIfDue()
    }
  }

  private func runBackgroundUpdateCheckIfDue() {
    guard !state.isCheckingUpdate else { return }
    let enabled = (try? Preferences.load().checkForUpdates) ?? Preferences.defaultCheckForUpdates
    let cached = state.update ?? UpdateChecker.loadCached()
    guard UpdateChecker.isAutoCheckDue(cached: cached, enabled: enabled) else { return }
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let (snap, _) = try? UpdateChecker.checkNow(
        dataDir: WorkerPaths.data, currentVersion: resolvedAppVersion, force: false)
      else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.state.update = snap
        self.refreshIcon()
      }
    }
  }

  @objc private func checkForUpdatesManually() {
    guard !state.isCheckingUpdate else { return }
    state.isCheckingUpdate = true
    refreshIcon()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      do {
        let (snap, _) = try UpdateChecker.checkNow(
          dataDir: WorkerPaths.data, currentVersion: resolvedAppVersion, force: true)
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          self.state.isCheckingUpdate = false
          self.state.update = snap
          self.refreshIcon()
          NSApp.activate(ignoringOtherApps: true)
          let alert = NSAlert()
          if snap.isUpdateAvailable(for: resolvedAppVersion) {
            alert.messageText = L(
              "发现新版本 v\(snap.latest_version)",
              "Update Available: v\(snap.latest_version)")
            alert.informativeText = L(
              "当前已安装 v\(resolvedAppVersion)。为保护本地签名与辅助功能授权，Gemini Worker 不会静默替换程序；请前往 GitHub Release 下载，或通过 Homebrew / 源码升级。",
              "You are running v\(resolvedAppVersion). To preserve your local code signature and Accessibility trust, Gemini Worker never silently self-replaces; open GitHub Releases or upgrade via Homebrew / source.")
            alert.addButton(withTitle: L("打开下载页", "Open Release Page"))
            alert.addButton(withTitle: L("复制升级命令", "Copy Upgrade Command"))
            alert.addButton(withTitle: L("稍后", "Later"))
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
              if let url = URL(string: UpdateChecker.validatedReleaseURL(snap.release_url)) {
                NSWorkspace.shared.open(url)
              }
            } else if response == .alertSecondButtonReturn {
              let pb = NSPasteboard.general
              pb.clearContents()
              pb.setString(UpdateChecker.defaultUpgradeCommand, forType: .string)
            }
          } else {
            alert.messageText = L(
              "当前已是最新版本",
              "You Are Up to Date")
            alert.informativeText = L(
              "Gemini Worker v\(resolvedAppVersion) 已是当前最新正式版本。",
              "Gemini Worker v\(resolvedAppVersion) is already the latest stable release.")
            alert.addButton(withTitle: L("好", "OK"))
            alert.runModal()
          }
        }
      } catch {
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          self.state.isCheckingUpdate = false
          self.refreshIcon()
          NSApp.activate(ignoringOtherApps: true)
          let msg = (error as? Problem)?.message ?? error.localizedDescription
          let alert = NSAlert()
          alert.messageText = L("无法检查更新", "Unable to Check for Updates")
          alert.informativeText = L(
            "查询 GitHub Releases 失败（\(msg)）。请稍后重试，或直接访问 \(UpdateChecker.releasesPageURL)。",
            "Failed to query GitHub Releases (\(msg)). Please try again later or visit \(UpdateChecker.releasesPageURL).")
          alert.addButton(withTitle: L("好", "OK"))
          alert.addButton(withTitle: L("打开 Releases 页面", "Open Releases Page"))
          if alert.runModal() == .alertSecondButtonReturn,
            let url = URL(string: UpdateChecker.releasesPageURL)
          {
            NSWorkspace.shared.open(url)
          }
        }
      }
    }
  }

  @objc private func openSettings() {
    NSApp.activate(ignoringOtherApps: true)
    refreshSystemPermissions()
    if let w = settingsWindow, w.isVisible {
      w.makeKeyAndOrderFront(nil)
      return
    }
    do {
      let prefs = try Preferences.load()
      reloadRules()
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 660, height: 600),
        styleMask: [.titled, .closable, .miniaturizable],
        backing: .buffered,
        defer: false)
      window.title = L(
        "Gemini Worker 设置 · v\(resolvedAppVersion)",
        "Gemini Worker Settings · v\(resolvedAppVersion)", lang: prefs.language)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(
        rootView: SettingsView(
          state: state,
          saved: prefs,
          savedRules: rules,
          backgroundVisits: Monitor.backgroundEnabled,
          onRulesChanged: { [weak self] in
            guard let self else { return }
            self.reloadRules()
            self.refreshApprovalStatus()
            self.monitor?.scheduleScan()
          },
          onOpenAccessibility: { [weak self] in self?.openAccessibilitySettings() },
          onUpdateChanged: { [weak self] in self?.refreshIcon() }
        ) { [weak window] in window?.close() })
      window.center()
      window.makeKeyAndOrderFront(nil)
      settingsWindow = window
    } catch {
      let alert = NSAlert()
      alert.messageText = L("无法加载 Worker 设置", "Failed to Load Worker Settings")
      alert.informativeText = L("请检查 ", "Please check ") + WorkerPaths.config.path
      alert.runModal()
    }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    openSettings()
    return true
  }

  private func scheduleStabilityCheck(after delay: TimeInterval) {
    stabilityCheckWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.stabilityCheckWork = nil
      self?.monitor?.scheduleScan()
    }
    stabilityCheckWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0.2, delay), execute: work)
  }

  private func updatePending(count cardCount: Int, reviews allReviews: [CommandReview]) {
    if cardCount > 0 || !allReviews.isEmpty { reloadRules() }
    let allowMarked = rules?.markedScriptsEnabled ?? false
    let reviews = allReviews.filter { item in
      guard let script = item.localScript else { return true }
      guard allowMarked && !handledScriptHashes.contains(script.id) else { return false }
      if QueueStore.isMarkedScriptBlockedForSession(
        conversationID: item.conversationID, inDataDir: WorkerPaths.data)
      {
        axLog.notice(
          "Blocked # gemini-worker:run marked local script in non-local API Gateway session")
        return false
      }
      return true
    }
    let cardReviews = reviews.filter { !$0.isLocalScript }
    let localScripts = reviews.filter { $0.isLocalScript }
    let activeScriptIDs = Set(localScripts.compactMap { $0.localScript?.id })
    scriptStability = scriptStability.filter { activeScriptIDs.contains($0.key) }
    if localScripts.isEmpty {
      stabilityCheckWork?.cancel()
      stabilityCheckWork = nil
    }
    pendingGeminiCardsCount = cardCount
    pendingLocalScriptsCount = localScripts.count
    pendingLocalScripts = localScripts
    presentedReviews.removeAll { old in !localScripts.contains(where: old.matches) }
    attemptedReviews.removeAll { old in !reviews.contains(where: old.matches) }
    if let displayed = panel?.review, !localScripts.contains(where: displayed.matches) {
      if !runningLocalScript { hideReview() }
    }
    guard !approving && !runningLocalScript else { return }
    refreshApprovalStatus()

    // Pure pass-through for Gemini inline cards when Auto-Allow All is enabled:
    // zero secondary content validation, never blocked by unreadable text or local script UI.
    if let rules, rules.autoApprovesGeminiCard(),
      let next = cardReviews.first(where: { candidate in
        !attemptedReviews.contains(where: candidate.matches)
      })
    {
      approveGeminiCard(next)
      return
    }

    // Never pop up a secondary review window for Gemini cards when Auto-Allow is disabled;
    // the user approves directly in Gemini.app.
    guard allowMarked, panel == nil else { return }

    for candidate in localScripts where !attemptedReviews.contains(where: candidate.matches) {
      if let script = candidate.localScript, !script.isComplete {
        let nowDate = Date()
        let firstSeen = scriptStability[script.id] ?? nowDate
        scriptStability[script.id] = firstSeen
        let elapsed = nowDate.timeIntervalSince(firstSeen)
        if elapsed < 1.5 {
          updateStatus(
            L("检测到 # gemini-worker:run 脚本，等待输出稳定…", "Detected # gemini-worker:run script; waiting for output…")
          )
          scheduleStabilityCheck(after: 1.5 - elapsed + 0.1)
          continue
        }
      }
      if let rules, rules.autoApprovesUnderYolo(candidate.command, isLocalScript: true) {
        axLog.notice("Auto-executing marked local script under opt-in allow-all mode")
        executeLocalScript(candidate)
        return
      }
      if !presentedReviews.contains(where: candidate.matches) {
        showLocalScriptReview(candidate)
        return
      }
    }
  }

  @objc private func reviewCurrent() {
    guard !approving, !runningLocalScript else { return }
    if let panel {
      panel.orderFrontRegardless()
      return
    }
    if let script = pendingLocalScripts.first {
      showLocalScriptReview(script)
      return
    }
    if let gemini = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID).first {
      gemini.activate()
    }
  }

  private func executeLocalScript(_ candidate: CommandReview) {
    guard let script = candidate.localScript, !runningLocalScript,
      !attemptedReviews.contains(where: candidate.matches)
    else { return }
    if QueueStore.isMarkedScriptBlockedForSession(
      conversationID: candidate.conversationID, inDataDir: WorkerPaths.data)
    {
      axLog.notice(
        "Refused to execute # gemini-worker:run local script for non-local API Gateway session")
      return
    }
    axLog.notice("Executing marked local script")
    runningLocalScript = true
    attemptedReviews.append(candidate)
    markScriptHandled(script.id)
    panel?.setProgress(L("正在本机 zsh 中执行脚本…", "Running script in local zsh…"), canApprove: false)
    updateStatus(L("正在本机执行脚本…", "Running local script…"))
    Task { @MainActor [weak self] in
      let result = await LocalScriptRunner.run(candidate.command)
      guard let self else { return }
      self.runningLocalScript = false
      self.pendingLocalScriptsCount = max(0, self.pendingLocalScriptsCount - 1)
      self.pendingLocalScripts.removeAll { $0.matches(candidate) }
      let summaryLine = result.output
        .split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .last { !$0.isEmpty }
      if result.succeeded {
        self.hideReview()
        self.successSound?.play()
        self.updateStatus(L("本机脚本执行成功", "Local script succeeded"))
        self.showToast(
          title: L("本机脚本执行成功", "Local Script Succeeded"),
          subtitle: summaryLine ?? L("点击查看完整日志", "Click to open full log"),
          succeeded: true)
      } else {
        self.failureSound?.play()
        let reason =
          result.timedOut
          ? L("执行超时（180s）", "Timed out (180s)")
          : L("退出码 \(result.exitCode)", "Exit code \(result.exitCode)")
        self.updateStatus(L("本机脚本执行失败（\(reason)）", "Local script failed (\(reason))"))
        self.showToast(
          title: L("本机脚本执行失败（\(reason)）", "Local Script Failed (\(reason))"),
          subtitle: summaryLine ?? L("点击查看错误日志", "Click to open error log"),
          succeeded: false)
        if self.panel != nil {
          let snippet =
            result.output.isEmpty ? L("无输出", "no output") : String(result.output.suffix(240))
          self.panel?.setProgress(
            L("执行失败（\(reason)）：\(snippet)", "Failed (\(reason)): \(snippet)"), canApprove: false)
        }
      }
      self.monitor?.scheduleScan()
    }
  }

  private func showLocalScriptReview(_ candidate: CommandReview) {
    guard candidate.isLocalScript else { return }
    if let panel, panel.review.matches(candidate) {
      panel.orderFrontRegardless()
      return
    }
    hideReview()
    let firstPresentation: Bool
    if !presentedReviews.contains(where: candidate.matches) {
      presentedReviews.append(candidate)
      firstPresentation = true
    } else {
      firstPresentation = false
    }
    let window = CommandReviewPanel(
      review: candidate,
      onApprove: { [weak self] in
        self?.executeLocalScript(candidate)
      },
      onDismiss: { [weak self] in
        if let script = candidate.localScript {
          self?.markScriptHandled(script.id)
        }
        self?.hideReview()
      })
    panel = window
    axLog.notice("Showing local marked script review")
    window.center()
    window.orderFrontRegardless()
    if firstPresentation {
      reviewSound?.play()
    }
  }

  private func hideReview() {
    panel?.orderOut(nil)
    panel = nil
  }

  private func approveGeminiCard(_ candidate: CommandReview) {
    guard let monitor, !approving, !candidate.isLocalScript,
      !attemptedReviews.contains(where: candidate.matches)
    else { return }
    axLog.notice("Submitting Gemini command approval")
    approving = true
    attemptedReviews.append(candidate)
    updateStatus(L("正在直通放行 Gemini 授权…", "Passing through Gemini approval…"))
    monitor.approveReview(candidate) { [weak self, weak monitor] result in
      guard let self, let monitor, self.monitor === monitor else { return }
      self.approving = false
      var refresh = true
      switch result {
      case .changed:
        self.updateStatus(L("当前卡片已变化", "Approval card changed"))
      case .pressed(_, true):
        log(
          candidate.isPermissionCard
            ? "已自动放行前台会话中的 Gemini 权限确认卡片。"
            : "已自动放行前台会话中的 Gemini 命令确认卡片。")
        self.pendingGeminiCardsCount = max(0, self.pendingGeminiCardsCount - 1)
        self.updateStatus(
          candidate.isPermissionCard
            ? L("已确认 Gemini 权限卡片关闭", "Permission card approved & dismissed")
            : L("已确认原命令卡片关闭", "Command card approved & dismissed"))
      case .pressed(let error, false):
        let uncertain = error == .success || error == .cannotComplete
        if !uncertain {
          self.attemptedReviews.removeAll(where: candidate.matches)
          refresh = false
        }
        log("自动放行 Gemini 卡片未确认关闭（AXError \(error.rawValue)）。")
        self.updateStatus(
          L("AXPress 返回 \(error.rawValue)，请查看 Gemini", "AXPress returned \(error.rawValue); check Gemini"))
      }
      if refresh {
        monitor.scheduleScan()
      }
    }
  }
}

private final class CommandReviewPanel: NSPanel, NSWindowDelegate {
  let review: CommandReview
  private let onApprove: () -> Void
  private let onDismiss: () -> Void
  private let progress = NSTextField(wrappingLabelWithString: "")
  private var approvalButtons: [NSButton] = []

  init(
    review: CommandReview,
    onApprove: @escaping () -> Void,
    onDismiss: @escaping () -> Void
  ) {
    self.review = review
    self.onApprove = onApprove
    self.onDismiss = onDismiss
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 620, height: 390),
      styleMask: [.titled, .closable, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    title = L("审核本机执行脚本", "Review Local Script")
    level = .floating
    collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    becomesKeyOnlyIfNeeded = true
    delegate = self

    let description = NSTextField(
      wrappingLabelWithString: L(
        "核对下方带 # gemini-worker:run 标记的脚本，再决定是否在本机执行。",
        "Review the # gemini-worker:run script below before running it locally."))
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.borderType = .bezelBorder
    let command = NSTextView(frame: NSRect(x: 0, y: 0, width: 578, height: 240))
    command.autoresizingMask = [.width]
    command.isEditable = false
    command.isVerticallyResizable = true
    command.textContainer?.widthTracksTextView = true
    command.textContainerInset = NSSize(width: 10, height: 8)
    command.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    command.string = review.displayCommand
    command.setAccessibilityLabel(L("本机脚本内容", "Local script content"))
    scroll.documentView = command

    let later = ReviewButton(title: L("稍后", "Later"), target: self, action: #selector(dismiss))
    let allow = ReviewButton(
      title: L("在本机执行", "Run Locally"), target: self, action: #selector(runScript))
    approvalButtons.append(allow)
    let buttons = NSStackView(views: [later, allow])
    buttons.spacing = 8

    progress.stringValue = L(
      "将在本机 zsh 中执行（支持联网），输出记录在 last-run.log。",
      "Will execute in local /bin/zsh; output is saved to last-run.log.")
    progress.textColor = .secondaryLabelColor
    let stack = addContent([description, scroll, progress, buttons])
    NSLayoutConstraint.activate([
      scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
      progress.widthAnchor.constraint(equalTo: stack.widthAnchor),
      scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
    ])
  }

  private func addContent(_ views: [NSView]) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false
    if let contentView {
      contentView.addSubview(stack)
      NSLayoutConstraint.activate([
        stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
        stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
        stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
        stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -18),
      ])
    }
    return stack
  }

  func setProgress(_ message: String, canApprove: Bool) {
    progress.stringValue = message
    approvalButtons.forEach { $0.isEnabled = canApprove }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    onDismiss()
    return false
  }

  @objc private func dismiss() { onDismiss() }
  @objc private func runScript() { onApprove() }
}

private final class ReviewButton: NSButton {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private extension GeminiMenu {
  func showToast(title: String, subtitle: String, succeeded: Bool) {
    toastDismissWork?.cancel()
    toastPanel?.orderOut(nil)
    let toast = ScriptToastPanel(title: title, subtitle: subtitle, succeeded: succeeded) {
      [weak self] in
      self?.dismissToast()
      if FileManager.default.fileExists(atPath: LocalScriptRunner.logFile.path) {
        NSWorkspace.shared.open(LocalScriptRunner.logFile)
      }
    }
    toastPanel = toast
    toast.showAnimated()
    let duration: TimeInterval = succeeded ? 3.8 : 5.8
    let work = DispatchWorkItem { [weak self] in
      self?.dismissToast()
    }
    toastDismissWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
  }

  func dismissToast() {
    toastDismissWork?.cancel()
    toastDismissWork = nil
    guard let toast = toastPanel else { return }
    toastPanel = nil
    toast.fadeOutAndClose()
  }
}

private final class ScriptToastPanel: NSPanel {
  private let onClick: () -> Void

  init(title: String, subtitle: String, succeeded: Bool, onClick: @escaping () -> Void) {
    self.onClick = onClick
    let width: CGFloat = 340
    let height: CGFloat = 76
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: width, height: height),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    level = .statusBar
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    isReleasedWhenClosed = false
    hidesOnDeactivate = false

    let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
    effect.material = .hudWindow
    effect.blendingMode = .behindWindow
    effect.state = .active
    effect.wantsLayer = true
    effect.layer?.cornerRadius = 14
    effect.layer?.masksToBounds = true
    effect.layer?.borderWidth = 0.5
    effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

    let symbolName = succeeded ? "checkmark.circle.fill" : "xmark.circle.fill"
    let iconView = NSImageView()
    if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
      let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
      iconView.image = img.withSymbolConfiguration(config)
    }
    iconView.contentTintColor = succeeded ? .systemGreen : .systemRed
    iconView.setContentHuggingPriority(.required, for: .horizontal)

    let titleField = NSTextField(labelWithString: title)
    titleField.font = .systemFont(ofSize: 13, weight: .semibold)
    titleField.textColor = .labelColor
    titleField.lineBreakMode = .byTruncatingTail

    let subtitleField = NSTextField(wrappingLabelWithString: subtitle)
    subtitleField.font = .systemFont(ofSize: 11.5, weight: .regular)
    subtitleField.textColor = .secondaryLabelColor
    subtitleField.maximumNumberOfLines = 2
    subtitleField.lineBreakMode = .byTruncatingTail

    let textStack = NSStackView(views: [titleField, subtitleField])
    textStack.orientation = .vertical
    textStack.alignment = .leading
    textStack.spacing = 2

    let row = NSStackView(views: [iconView, textStack])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 12
    row.translatesAutoresizingMaskIntoConstraints = false
    effect.addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
      row.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
      row.topAnchor.constraint(equalTo: effect.topAnchor, constant: 12),
      row.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -12),
    ])

    let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
    effect.addGestureRecognizer(click)
    contentView = effect
  }

  func showAnimated() {
    if let screen = NSScreen.main ?? NSScreen.screens.first {
      let visible = screen.visibleFrame
      let origin = NSPoint(x: visible.maxX - frame.width - 16, y: visible.maxY - frame.height - 14)
      setFrameOrigin(origin)
    }
    alphaValue = 0
    orderFrontRegardless()
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.18
      animator().alphaValue = 1
    }
  }

  func fadeOutAndClose() {
    NSAnimationContext.runAnimationGroup(
      { context in
        context.duration = 0.22
        animator().alphaValue = 0
      },
      completionHandler: { [weak self] in
        self?.orderOut(nil)
      })
  }

  @objc private func handleClick() { onClick() }
}
