import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

let defaultBundleID = "io.github.ginhoor.gemini-worker"

final class GeminiMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private enum ApprovalTrigger {
    case automatic
    case user(remember: Bool)
  }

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
    title: L("审核当前命令…", "Review Command…"), action: #selector(reviewCurrent), keyEquivalent: "")
  private var monitor: Monitor?
  private var escapeMonitor: GlobalEscapeMonitor?
  private var activePID: pid_t?
  private var connection = UUID()
  private var rules: ApprovalRules?
  private var jevRequest: (id: UUID, candidate: CommandReview, task: Task<Void, Never>)?
  private var approving = false
  private var runningLocalScript = false
  private var manualReviewRequested = false
  private var unreadableNoticeDismissed = false
  private var unreadableNoticeWork: DispatchWorkItem?
  private var stabilityCheckWork: DispatchWorkItem?
  private var reconnectWork: DispatchWorkItem?
  private var reconnectPID: pid_t?
  private var reconnectAttempts = 0
  private var scriptStability: [String: Date] = [:]
  private var presentedReviews: [CommandReview] = []
  private var attemptedReviews: [CommandReview] = []
  private var panel: CommandReviewPanel?
  private var toastPanel: ScriptToastPanel?
  private var toastDismissWork: DispatchWorkItem?
  private lazy var reviewSound = NSSound(named: "Tink")
  private lazy var successSound = NSSound(named: "Hero")
  private lazy var failureSound = NSSound(named: "Basso")
  private var pendingCount = 0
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
    jevRequest?.task.cancel()
    unreadableNoticeWork?.cancel()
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
      cancelJev()
      rules = current
    }
    monitor?.readScriptsEnabled = (rules?.markedScriptsEnabled == true)
  }

  private func refreshApprovalStatus() {
    guard monitor != nil, !approving, !runningLocalScript else { return }
    if rules == nil {
      updateStatus(L("规则 JSON 无法读取，自动放行已暂停", "Cannot read rules.json; auto-allow paused"))
    } else if rules?.allowsEverything == true {
      updateStatus(
        pendingCount > 0
          ? L("\(pendingCount) 条 Gemini 命令 · 全部自动允许中", "\(pendingCount) Gemini command(s) · Auto-allowing")
          : L("正在监听 Gemini（全部自动允许）", "Watching Gemini (Auto-Allow On)"))
    } else {
      updateStatus(
        pendingCount > 0
          ? L("\(pendingCount) 条 Gemini 命令待审核", "\(pendingCount) Gemini command(s) pending review")
          : L("正在监听 Gemini", "Watching Gemini"))
    }
  }

  @discardableResult
  private func modifyRules(_ edit: (inout ApprovalRules) -> Void) -> Bool {
    reloadRules()
    guard var current = rules else {
      updateStatus(L("规则 JSON 无法读取", "Cannot read rules.json"))
      return false
    }
    edit(&current)
    do {
      try current.save()
      reloadRules()
      monitor?.scheduleScan()
      return true
    } catch {
      updateStatus(L("无法保存规则 JSON", "Failed to save rules.json"))
      return false
    }
  }

  private func cancelJev() {
    jevRequest?.task.cancel()
    jevRequest = nil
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
    cancelJev()
    monitor = nil
    activePID = nil
    if pid != reconnectPID {
      reconnectPID = pid
      reconnectAttempts = 0
    }
    pendingCount = 0
    presentedReviews.removeAll()
    attemptedReviews.removeAll()
    manualReviewRequested = false
    unreadableNoticeDismissed = false
    cancelUnreadableNotice()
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
      autoAllowReadOnly: false,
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
      return allowMarked && !handledScriptHashes.contains(script.id)
    }
    let cardReviews = reviews.filter { !$0.isLocalScript }
    let localScripts = reviews.filter { $0.isLocalScript }
    let activeScriptIDs = Set(localScripts.compactMap { $0.localScript?.id })
    scriptStability = scriptStability.filter { activeScriptIDs.contains($0.key) }
    if localScripts.isEmpty {
      stabilityCheckWork?.cancel()
      stabilityCheckWork = nil
    }
    pendingCount = cardCount + localScripts.count
    presentedReviews.removeAll { old in !reviews.contains(where: old.matches) }
    attemptedReviews.removeAll { old in !reviews.contains(where: old.matches) }
    let unreadable = cardCount > cardReviews.count
    if let request = jevRequest, !reviews.contains(where: request.candidate.matches) {
      cancelJev()
    }
    if !unreadable {
      unreadableNoticeDismissed = false
      cancelUnreadableNotice()
    }
    if let displayed = panel?.review, !reviews.contains(where: displayed.matches) {
      if !runningLocalScript { hideReview() }
    } else if panel != nil && panel?.review == nil && !unreadable {
      hideReview()
    }
    guard !approving && !runningLocalScript else { return }
    if rules == nil {
      updateStatus(L("规则 JSON 无法读取，自动放行已暂停", "Cannot read rules.json; auto-allow paused"))
    } else if unreadable {
      updateStatus(L("已检测到请求，暂时读不到命令正文", "Command card detected; waiting for readable text"))
    } else if rules?.allowsEverything == true {
      updateStatus(
        pendingCount > 0
          ? L("\(pendingCount) 条 Gemini 命令 · 全部自动允许中", "\(pendingCount) Gemini command(s) · Auto-allowing")
          : L("正在监听 Gemini（全部自动允许）", "Watching Gemini (Auto-Allow On)"))
    } else {
      updateStatus(
        pendingCount > 0
          ? L("\(pendingCount) 条 Gemini 命令待审核", "\(pendingCount) Gemini command(s) pending review")
          : L("正在监听 Gemini", "Watching Gemini"))
    }

    if manualReviewRequested {
      manualReviewRequested = false
      if pendingCount > 0 {
        showReview(reviews.first)
      } else {
        updateStatus(L("暂无待审核命令", "No pending commands"))
      }
      return
    }
    // An unreadable card or review in one window must not stall other windows.
    if panel?.review == nil, jevRequest == nil, let rules, rules.allowsEverything,
      let next = cardReviews.first(where: { candidate in
        rules.autoApprovesUnderYolo(candidate.command, isLocalScript: false)
          && !attemptedReviews.contains(where: candidate.matches)
      })
    {
      submitApproval(next, trigger: .automatic)
      return
    }
    guard panel == nil else { return }
    if jevRequest != nil {
      updateStatus(L("Jev 正在审核命令…", "Jev is reviewing command…"))
      return
    }
    if unreadable && !unreadableNoticeDismissed {
      scheduleUnreadableNotice()
      return
    }

    for candidate in reviews where !attemptedReviews.contains(where: candidate.matches) {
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
      if let rules,
        rules.autoApprovesUnderYolo(candidate.command, isLocalScript: candidate.isLocalScript)
      {
        axLog.notice("Auto-allowing command under allow-all mode")
        submitApproval(candidate, trigger: .automatic)
        return
      }
      if !candidate.isLocalScript && !candidate.isPermissionCard && rules?.allows(candidate.command) == true {
        submitApproval(candidate, trigger: .automatic)
        return
      }
      if !presentedReviews.contains(where: candidate.matches) {
        if !candidate.isLocalScript && !candidate.isPermissionCard,
          let rules, rules.shouldReviewWithJev(candidate.command)
        {
          reviewWithJev(candidate, rules: rules)
          return
        }
        showReview(candidate)
        return
      }
    }
  }

  private func cancelUnreadableNotice() {
    unreadableNoticeWork?.cancel()
    unreadableNoticeWork = nil
  }

  private func scheduleUnreadableNotice() {
    guard unreadableNoticeWork == nil else { return }
    let notice = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.unreadableNoticeWork = nil
      guard self.pendingCount > 0, !self.approving, !self.runningLocalScript, self.panel == nil,
        !self.unreadableNoticeDismissed
      else { return }
      self.showReview(nil)
    }
    unreadableNoticeWork = notice
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(700), execute: notice)
  }

  @objc private func reviewCurrent() {
    guard let monitor, !approving, !runningLocalScript else { return }
    if let panel {
      panel.orderFrontRegardless()
      return
    }
    cancelJev()
    manualReviewRequested = true
    updateStatus(L("正在读取当前命令…", "Reading current command…"))
    monitor.scheduleScan()
  }

  private func submitApproval(_ candidate: CommandReview, trigger: ApprovalTrigger) {
    if candidate.isLocalScript {
      executeLocalScript(candidate, trigger: trigger)
    } else {
      approve(candidate, trigger: trigger)
    }
  }

  private func reviewWithJev(_ candidate: CommandReview, rules initialRules: ApprovalRules) {
    let id = UUID()
    let configuration = JevReview.configurationURL(at: initialRules.jevConfigurationPath)
    let threshold = initialRules.effectiveJevThreshold
    let instructions = initialRules.jevInstructions
    updateStatus(L("Jev 正在审核命令…", "Jev is reviewing command…"))
    let task = Task { @MainActor [weak self] in
      let decision = await JevReview.review(
        command: candidate.command, configuration: configuration,
        threshold: threshold, instructions: instructions)
      guard let self, self.jevRequest?.id == id else { return }
      self.jevRequest = nil
      self.reloadRules()
      if self.rules?.allows(candidate.command) == true {
        self.submitApproval(candidate, trigger: .automatic)
      } else if case .approved(let score) = decision, let rules = self.rules,
        rules.shouldReviewWithJev(candidate.command),
        JevReview.configurationURL(at: rules.jevConfigurationPath) == configuration
      {
        axLog.notice("Jev approved command (score: \(score, privacy: .public))")
        self.submitApproval(candidate, trigger: .automatic)
      } else {
        let notice: String
        switch decision {
        case .rejected(let score):
          axLog.notice("Jev rejected command (score: \(score, privacy: .public))")
          let formatted = String(format: "%.2f", score)
          notice = L(
            "Jev 未通过审核（安全分 \(formatted)），请人工核对下方命令。",
            "Jev rejected this command (score \(formatted)). Please review manually.")
        case .unavailable(let reason):
          axLog.notice("Jev review unavailable: \(reason, privacy: .public)")
          notice = L(
            "Jev 审核未通过（\(reason)），请人工核对下方命令。",
            "Jev review unavailable (\(reason)). Please review manually.")
        case .approved:
          notice = L("规则已变更，请人工核对下方命令。", "Rules changed during review. Please review manually.")
        }
        self.updateStatus(
          L("\(self.pendingCount) 条 Gemini 命令待审核", "\(self.pendingCount) Gemini command(s) pending review")
        )
        self.showReview(candidate, notice: notice)
      }
    }
    jevRequest = (id, candidate, task)
  }

  private func executeLocalScript(_ candidate: CommandReview, trigger: ApprovalTrigger) {
    guard let script = candidate.localScript, !runningLocalScript,
      !attemptedReviews.contains(where: candidate.matches)
    else { return }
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
      self.pendingCount = max(0, self.pendingCount - 1)
      let summaryLine = result.output
        .split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .last { !$0.isEmpty }
      if result.succeeded {
        self.hideReview()
        if case .user(let remember) = trigger {
          _ = self.modifyRules { $0.recordManualApproval(candidate.command, remember: remember) }
        }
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

  private func showReview(_ candidate: CommandReview?, notice: String? = nil) {
    cancelUnreadableNotice()
    if let panel,
      (candidate == nil && panel.review == nil)
        || (candidate.flatMap { panel.review?.matches($0) } == true)
    {
      panel.orderFrontRegardless()
      return
    }
    hideReview()
    let firstPresentation: Bool
    if let candidate, !presentedReviews.contains(where: candidate.matches) {
      presentedReviews.append(candidate)
      firstPresentation = true
    } else {
      firstPresentation = false
    }
    let isLocal = candidate?.isLocalScript == true
    let isPermission = candidate?.isPermissionCard == true
    let rememberAllowed =
      !isLocal && !isPermission && (candidate.map { rules?.requiresReview($0.command) == false } ?? false)
    let adbHost =
      rememberAllowed
      ? candidate.flatMap { adbConnectionHost($0.command, sdkRoots: rules?.sdkRoots ?? []) } : nil
    let canRememberParts =
      !isLocal && !isPermission && (candidate.flatMap { rules?.rememberableParts(in: $0.command) } != nil)
    let window = CommandReviewPanel(
      review: candidate, rememberAllowed: canRememberParts, adbHost: adbHost,
      notice: notice,
      onApprove: { [weak self] remember in
        guard let candidate else { return }
        self?.submitApproval(candidate, trigger: .user(remember: remember))
      },
      onRetry: { [weak self] in
        self?.monitor?.scheduleScan()
      },
      onDismiss: { [weak self] in
        if candidate == nil {
          self?.unreadableNoticeDismissed = true
        } else if let script = candidate?.localScript {
          self?.markScriptHandled(script.id)
        }
        self?.hideReview()
      })
    panel = window
    axLog.notice("Showing Gemini command review")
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

  private func approve(_ candidate: CommandReview, trigger: ApprovalTrigger) {
    guard let monitor, !approving,
      !attemptedReviews.contains(where: candidate.matches)
    else { return }
    axLog.notice("Submitting Gemini command approval")
    approving = true
    attemptedReviews.append(candidate)
    panel?.setProgress(L("正在向 Gemini 发送允许…", "Sending Allow to Gemini…"), canApprove: false)
    updateStatus(L("正在确认当前命令…", "Confirming command…"))
    monitor.approveReview(candidate) { [weak self, weak monitor] result in
      guard let self, let monitor, self.monitor === monitor else { return }
      self.approving = false
      var refresh = true
      switch result {
      case .changed:
        self.panel?.setProgress(
          L("Gemini 的命令卡片已变化。请重新打开审核。", "Command card changed in Gemini. Reopen review."),
          canApprove: false)
        self.updateStatus(L("当前命令已变化", "Command card changed"))
      case .pressed(_, true):
        self.hideReview()
        var saved = true
        if case .user(let remember) = trigger {
          saved = self.modifyRules { rules in
            rules.recordManualApproval(candidate.command, remember: remember)
          }
        } else {
          log(
            candidate.isPermissionCard
              ? "已自动放行前台会话中的 Gemini 权限确认卡片。"
              : "已自动放行前台会话中的 Gemini 命令确认卡片。")
        }
        self.pendingCount = max(0, self.pendingCount - 1)
        self.updateStatus(
          saved
            ? (candidate.isPermissionCard
              ? L("已确认 Gemini 权限卡片关闭", "Permission card approved & dismissed")
              : L("已确认原命令卡片关闭", "Command card approved & dismissed"))
            : L("已允许，但审批记录未保存", "Allowed, but failed to save rules"))
      case .pressed(let error, false):
        let uncertain = error == .success || error == .cannotComplete
        if !uncertain {
          if self.panel == nil {
            self.showReview(candidate)
          }
          self.attemptedReviews.removeAll(where: candidate.matches)
          refresh = false
        }
        self.panel?.setProgress(
          uncertain
            ? L("已向 Gemini 发送允许，尚未确认关闭。请检查 Gemini。", "Sent Allow, waiting for dismissal. Check Gemini.")
            : L("Gemini 未接受点击（\(error.rawValue)）。可再点一次。", "Click rejected (\(error.rawValue)). Try again."),
          canApprove: !uncertain)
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
  let review: CommandReview?
  private let onApprove: (Bool) -> Void
  private let onRetry: () -> Void
  private let onDismiss: () -> Void
  private let progress = NSTextField(wrappingLabelWithString: "")
  private var approvalButtons: [NSButton] = []

  init(
    review: CommandReview?, rememberAllowed: Bool, adbHost: String?, notice: String? = nil,
    onApprove: @escaping (Bool) -> Void, onRetry: @escaping () -> Void,
    onDismiss: @escaping () -> Void
  ) {
    self.review = review
    self.onApprove = onApprove
    self.onRetry = onRetry
    self.onDismiss = onDismiss
    super.init(
      contentRect: NSRect(
        x: 0, y: 0, width: review == nil ? 440 : 620, height: review == nil ? 120 : 390),
      styleMask: [.titled, .closable, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    title =
      review?.isLocalScript == true
      ? L("审核本机执行脚本", "Review Local Script")
      : (review?.isPermissionCard == true
        ? L("审核 Gemini 权限请求", "Review Gemini Permission")
        : L("审核 Gemini 命令", "Review Gemini Command"))
    level = .floating
    collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    becomesKeyOnlyIfNeeded = true
    delegate = self

    guard let review else {
      let message = NSTextField(
        wrappingLabelWithString: L(
          "检测到待审请求，但 Gemini 暂未提供可读的命令正文。",
          "Pending approval detected, but Gemini has not exposed readable command text yet."))
      let dismiss = ReviewButton(title: L("关闭", "Close"), target: self, action: #selector(dismiss))
      let retry = ReviewButton(title: L("重新读取", "Retry"), target: self, action: #selector(retry))
      let buttons = NSStackView(views: [dismiss, retry])
      buttons.spacing = 8
      let stack = addContent([message, buttons])
      message.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
      return
    }

    let defaultDescription =
      review.isLocalScript
      ? L(
        "核对下方带 # gemini-worker:run 标记的脚本，再决定是否在本机执行。",
        "Review the # gemini-worker:run script below before running it locally.")
      : (review.isPermissionCard
        ? L(
          "核对下方 Gemini 内嵌权限请求，再决定是否点击「允许」。",
          "Review the inline Gemini permission request below before clicking Allow.")
        : L("核对下方命令，再决定是否允许这次执行。", "Review the command below before approving it."))
    let description = NSTextField(wrappingLabelWithString: notice ?? defaultDescription)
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
    command.setAccessibilityLabel(L("Gemini 命令内容", "Gemini command content"))
    scroll.documentView = command

    let rememberable = rememberAllowed
    let later = ReviewButton(title: L("稍后", "Later"), target: self, action: #selector(dismiss))
    let allowTitle =
      review.isLocalScript
      ? L("在本机执行", "Run Locally")
      : (rememberable ? L("允许并记住", "Allow & Remember") : L("允许", "Allow"))
    let allow = ReviewButton(
      title: allowTitle, target: self,
      action: rememberable ? #selector(rememberAndAllow) : #selector(allowOnce))
    approvalButtons.append(allow)
    let buttons = NSStackView(views: [later, allow])
    buttons.spacing = 8

    if review.isLocalScript {
      progress.stringValue = L(
        "将在本机 zsh 中执行（支持联网），输出记录在 last-run.log。",
        "Will execute in local /bin/zsh; output is saved to last-run.log.")
    } else if let adbHost {
      let rememberDevice = ReviewButton(
        title: L("允许并记住设备地址", "Allow & Trust ADB Host"),
        target: self, action: #selector(rememberAndAllow))
      buttons.addArrangedSubview(rememberDevice)
      approvalButtons.append(rememberDevice)
      progress.stringValue = L(
        "记住 \(adbHost) 的 ADB 连接和设备列表，端口变化后仍可放行。",
        "Remember ADB connect & device listing for \(adbHost) across port changes.")
    } else {
      progress.stringValue =
        review.isPermissionCard
        ? L("仅适用于当前这张 Gemini 权限确认卡片。", "Applies only to this Gemini permission card.")
        : (rememberable
          ? L("会分别记住每条完整命令，下次组合时仍可复用。", "Each exact command will be remembered for reuse.")
          : L("适用于当前这张命令卡片。", "Applies only to this command card."))
    }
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
  @objc private func retry() { onRetry() }
  @objc private func allowOnce() { onApprove(false) }
  @objc private func rememberAndAllow() { onApprove(true) }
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
