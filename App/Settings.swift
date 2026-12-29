import ApplicationServices
import ServiceManagement
import SwiftUI

struct Preferences: Equatable {
  static let defaultMaxRunning = 5
  // Official Gemini macOS desktop app enforces a hard concurrency ceiling of 15 active tasks.
  static let maxRunningRange = 1...15
  static let defaultAutoRestartGeminiMB = 3072
  static let autoRestartGeminiRange = 1024...16384
  static let autoRestartPresetsMB = [2048, 3072, 4096, 6144]
  static let defaultSelfHealAutoRestart = true
  static let defaultGoogleFlowEnabled = true
  static let defaultGoogleFlowVideoResolution = "720p"
  static let defaultGoogleFlowMaxCredits = 100
  static let googleFlowMaxCreditsRange = 0...1000
  static let googleFlowVideoResolutions = ["720p", "360p"]
  static let defaultDoubleEscKillSwitch = true
  static let defaultPhysicalConfirmGate = false
  static let defaultRetentionDays = 30
  static let retentionDaysRange = 1...3650
  static let defaultRetentionMaxJobs = 1000
  static let retentionMaxJobsRange = 10...100000
  static let defaultQueueExpireSeconds = 600
  static let queueExpireRange = 60...86400
  static let queueExpirePresets = [300, 600, 900, 1800, 3600]
  static let defaultSerializedQueueExpireSeconds = 1800
  static let serializedQueueExpireRange = 300...86400
  static let serializedQueueExpirePresets = [600, 900, 1800, 3600, 7200]
  static let defaultCheckForUpdates = true
  static let models = ["hydrogen", "neon", "carbon"]

  var language: AppLanguage = .auto
  var chat = "carbon"
  var level = "low"
  var task = "carbon"
  var folder = ""
  var maxRunning = Preferences.defaultMaxRunning
  var autoRestartGeminiMB = Preferences.defaultAutoRestartGeminiMB
  var selfHealAutoRestart = Preferences.defaultSelfHealAutoRestart
  var googleFlowEnabled = Preferences.defaultGoogleFlowEnabled
  var googleFlowCommand = ""
  var googleFlowVideoResolution = Preferences.defaultGoogleFlowVideoResolution
  var googleFlowMaxCredits = Preferences.defaultGoogleFlowMaxCredits
  var doubleEscKillSwitch = Preferences.defaultDoubleEscKillSwitch
  var physicalConfirmGate = Preferences.defaultPhysicalConfirmGate
  var retentionDays = Preferences.defaultRetentionDays
  var retentionMaxJobs = Preferences.defaultRetentionMaxJobs
  var queueExpireSeconds = Preferences.defaultQueueExpireSeconds
  var serializedQueueExpireSeconds = Preferences.defaultSerializedQueueExpireSeconds
  var checkForUpdates = Preferences.defaultCheckForUpdates
  var customModels: [String] = []
  var fixedHome = false
  var folders = [String: String]()
  var mcpGenerateImageEnabled = true
  var shellMCP = ShellMCPConfig()

  var availableTaskModels: [String] {
    var out = Self.models
    for m in customModels {
      let slug = normalizeModelSlug(m)
      if !slug.isEmpty && slug != "auto" && !out.contains(slug) {
        out.append(slug)
      }
    }
    return out
  }

  var googleFlowConfig: GoogleFlowConfig {
    GoogleFlowConfig(
      enabled: googleFlowEnabled,
      command: googleFlowCommand,
      videoResolution: googleFlowVideoResolution,
      maxCredits: googleFlowMaxCredits
    )
  }

  static var homePath: String { FileManager.default.homeDirectoryForCurrentUser.path }

  static func folderLabel(_ path: String, lang: AppLanguage? = nil) -> String {
    if path == "~" || path == homePath {
      return L("用户主目录 · ", "Home Directory · ", lang: lang) + homePath
    }
    return path
  }

  func folderIssue(_ path: String, alias: String, editing: String) -> String? {
    if path.isEmpty { return L("请选择文件夹。", "Please choose a folder.", lang: language) }
    if path == "/" {
      return L(
        "不能选择磁盘根目录 /，可以选择用户主目录。",
        "Cannot select the filesystem root /. Choose your home directory instead.",
        lang: language)
    }
    if alias.isEmpty { return L("请输入文件夹别名。", "Please enter a folder alias.", lang: language) }
    if alias.contains("/") || alias == "~" {
      return L("别名不能包含斜杠，也不能是 ~。", "Alias cannot contain '/' or be '~'.", lang: language)
    }
    if alias != editing && folders[alias] != nil {
      return L("此别名已存在，请换一个名称。", "This alias already exists. Choose another name.", lang: language)
    }
    return nil
  }

  static func parseCustomModels(_ raw: Any?) -> [String] {
    guard let list = raw as? [String] else { return [] }
    var out: [String] = []
    var seen: Set<String> = []
    for item in list {
      let slug = normalizeModelSlug(item)
      if !slug.isEmpty && slug != "auto" && slug.count <= 64 && seen.insert(slug).inserted {
        out.append(slug)
      }
    }
    return out
  }

  static func load(_ file: URL = WorkerPaths.config) throws -> Self {
    let data = try Data(contentsOf: file)
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let c = json["chat"] as? [String: Any], let t = json["task"] as? [String: Any],
      let rawChat = c["model"] as? String, let rawTask = t["model"] as? String
    else { throw Problem("config_error") }
    let chat = normalizeModelSlug(rawChat)
    let task = normalizeModelSlug(rawTask)
    let customModels = parseCustomModels(json["custom_models"])
    let validTaskModels = Set(models + customModels)
    let validChatModels = validTaskModels.union(["auto"])
    guard validChatModels.contains(chat), validTaskModels.contains(task) else {
      throw Problem("config_error")
    }
    let level = c["thinking"] as? String ?? ""
    let rawLimit = json["max_running"] as? Int ?? Self.defaultMaxRunning
    // Clamp legacy settings values above Gemini's hard concurrency limit (e.g. old max_running=50)
    // instead of failing with config_error on upgrade; values <= 0 still fail validation.
    let limit = rawLimit > Self.maxRunningRange.upperBound ? Self.maxRunningRange.upperBound : rawLimit
    let restartMB = json["auto_restart_gemini_mb"] as? Int ?? Self.defaultAutoRestartGeminiMB
    let selfHealAutoRestart =
      json["self_heal_auto_restart"] as? Bool ?? Self.defaultSelfHealAutoRestart
    let googleFlowEnabled =
      json["google_flow_enabled"] as? Bool ?? Self.defaultGoogleFlowEnabled
    let googleFlowCommand =
      (json["google_flow_command"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let rawFlowRes =
      (json["google_flow_video_resolution"] as? String ?? Self.defaultGoogleFlowVideoResolution)
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let googleFlowVideoResolution =
      Self.googleFlowVideoResolutions.contains(rawFlowRes)
      ? rawFlowRes : Self.defaultGoogleFlowVideoResolution
    let googleFlowMaxCredits =
      json["google_flow_max_credits"] as? Int ?? Self.defaultGoogleFlowMaxCredits
    let doubleEscKillSwitch =
      json["double_esc_kill_switch"] as? Bool ?? Self.defaultDoubleEscKillSwitch
    let physicalConfirmGate =
      json["physical_confirm_gate"] as? Bool ?? Self.defaultPhysicalConfirmGate
    let retentionDays = json["retention_days"] as? Int ?? Self.defaultRetentionDays
    let retentionMaxJobs = json["retention_max_jobs"] as? Int ?? Self.defaultRetentionMaxJobs
    let queueExpireSeconds = json["queue_expire_seconds"] as? Int ?? Self.defaultQueueExpireSeconds
    let serializedQueueExpireSeconds =
      json["serialized_queue_expire_seconds"] as? Int ?? Self.defaultSerializedQueueExpireSeconds
    let checkForUpdates = json["check_for_updates"] as? Bool ?? Self.defaultCheckForUpdates
    let language = AppLanguage.parse(json["language"] as? String)
    let mcpTools = json["mcp_tools"] as? [String: Any]
    let mcpGenerateImageEnabled = mcpTools?["generate_image"] as? Bool ?? true
    let shellMCP = ShellMCPConfig.fromJSONDictionary(json["shell_mcp"] as? [String: Any])
    try require(
      Self.maxRunningRange.contains(limit)
        && (restartMB == 0 || Self.autoRestartGeminiRange.contains(restartMB))
        && (retentionDays == 0 || Self.retentionDaysRange.contains(retentionDays))
        && (retentionMaxJobs == 0 || Self.retentionMaxJobsRange.contains(retentionMaxJobs))
        && (queueExpireSeconds == 0 || Self.queueExpireRange.contains(queueExpireSeconds))
        && (serializedQueueExpireSeconds == 0
          || Self.serializedQueueExpireRange.contains(serializedQueueExpireSeconds))
        && Self.googleFlowMaxCreditsRange.contains(googleFlowMaxCredits)
        && ["", "low", "medium", "high"].contains(level),
      "config_error")
    return Self(
      language: language,
      chat: chat,
      level: level,
      task: task,
      folder: t["folder"] as? String ?? "",
      maxRunning: limit,
      autoRestartGeminiMB: restartMB,
      selfHealAutoRestart: selfHealAutoRestart,
      googleFlowEnabled: googleFlowEnabled,
      googleFlowCommand: googleFlowCommand,
      googleFlowVideoResolution: googleFlowVideoResolution,
      googleFlowMaxCredits: googleFlowMaxCredits,
      doubleEscKillSwitch: doubleEscKillSwitch,
      physicalConfirmGate: physicalConfirmGate,
      retentionDays: retentionDays,
      retentionMaxJobs: retentionMaxJobs,
      queueExpireSeconds: queueExpireSeconds,
      serializedQueueExpireSeconds: serializedQueueExpireSeconds,
      checkForUpdates: checkForUpdates,
      customModels: customModels,
      fixedHome: t["fixed_home"] as? Bool ?? false,
      folders: json["folders"] as? [String: String] ?? [:],
      mcpGenerateImageEnabled: mcpGenerateImageEnabled,
      shellMCP: shellMCP
    )
  }

  func save(_ original: Self, file: URL = WorkerPaths.config) throws {
    try require(
      Self.maxRunningRange.contains(maxRunning),
      L(
        "同时运行的会话上限需在 \(Self.maxRunningRange.lowerBound)–\(Self.maxRunningRange.upperBound) 之间。",
        "Concurrent sessions must be between \(Self.maxRunningRange.lowerBound) and \(Self.maxRunningRange.upperBound).",
        lang: language))
    try require(
      autoRestartGeminiMB == 0 || Self.autoRestartGeminiRange.contains(autoRestartGeminiMB),
      L(
        "高内存重启阈值需为 0（关闭）或 \(Self.autoRestartGeminiRange.lowerBound)–\(Self.autoRestartGeminiRange.upperBound) MB。",
        "Auto-restart memory threshold must be 0 (off) or \(Self.autoRestartGeminiRange.lowerBound)–\(Self.autoRestartGeminiRange.upperBound) MB.",
        lang: language))
    try require(
      retentionDays == 0 || Self.retentionDaysRange.contains(retentionDays),
      L(
        "历史保留天数需为 0（不限）或 \(Self.retentionDaysRange.lowerBound)–\(Self.retentionDaysRange.upperBound) 天。",
        "Retention days must be 0 (unlimited) or \(Self.retentionDaysRange.lowerBound)–\(Self.retentionDaysRange.upperBound).",
        lang: language))
    try require(
      retentionMaxJobs == 0 || Self.retentionMaxJobsRange.contains(retentionMaxJobs),
      L(
        "历史保留条数需为 0（不限）或 \(Self.retentionMaxJobsRange.lowerBound)–\(Self.retentionMaxJobsRange.upperBound) 条。",
        "Retention max jobs must be 0 (unlimited) or \(Self.retentionMaxJobsRange.lowerBound)–\(Self.retentionMaxJobsRange.upperBound).",
        lang: language))
    try require(
      queueExpireSeconds == 0 || Self.queueExpireRange.contains(queueExpireSeconds),
      L(
        "排队超时需为 0（不过期）或 \(Self.queueExpireRange.lowerBound)–\(Self.queueExpireRange.upperBound) 秒。",
        "Queue expiry must be 0 (never expire) or \(Self.queueExpireRange.lowerBound)–\(Self.queueExpireRange.upperBound) seconds.",
        lang: language))
    try require(
      serializedQueueExpireSeconds == 0
        || Self.serializedQueueExpireRange.contains(serializedQueueExpireSeconds),
      L(
        "正常串行排队总上限需为 0（不限）或 \(Self.serializedQueueExpireRange.lowerBound)–\(Self.serializedQueueExpireRange.upperBound) 秒。",
        "Serialized queue cap must be 0 (unlimited) or \(Self.serializedQueueExpireRange.lowerBound)–\(Self.serializedQueueExpireRange.upperBound) seconds.",
        lang: language))
    try require(
      Self.googleFlowMaxCreditsRange.contains(googleFlowMaxCredits),
      L(
        "Google Flow 单次扣点上限需在 \(Self.googleFlowMaxCreditsRange.lowerBound)–\(Self.googleFlowMaxCreditsRange.upperBound) 之间。",
        "Google Flow max credits per job must be between \(Self.googleFlowMaxCreditsRange.lowerBound) and \(Self.googleFlowMaxCreditsRange.upperBound).",
        lang: language))
    try shellMCP.validate()
    guard try Self.load(file) == original else {
      throw Problem(
        L("配置已由其他程序更改，请重新打开设置。", "Settings were modified externally. Please reopen Settings.", lang: language)
      )
    }
    let old = try Data(contentsOf: file)
    guard var json = try JSONSerialization.jsonObject(with: old) as? [String: Any],
      var c = json["chat"] as? [String: Any],
      var t = json["task"] as? [String: Any]
    else {
      throw Problem("config_error")
    }
    c["model"] = chat
    c["thinking"] = (level.isEmpty || chat == "auto") ? NSNull() as Any : level
    t["model"] = task
    t["fixed_home"] = fixedHome
    t["folder"] = folder.isEmpty ? NSNull() as Any : folder
    json["language"] = language.rawValue
    json["chat"] = c
    json["task"] = t
    json["folders"] = folders
    json["max_running"] = maxRunning
    json["auto_restart_gemini_mb"] = autoRestartGeminiMB
    json["self_heal_auto_restart"] = selfHealAutoRestart
    json["google_flow_enabled"] = googleFlowEnabled
    json["google_flow_video_resolution"] = googleFlowVideoResolution
    json["google_flow_max_credits"] = googleFlowMaxCredits
    json["double_esc_kill_switch"] = doubleEscKillSwitch
    json["physical_confirm_gate"] = physicalConfirmGate
    if googleFlowCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      json.removeValue(forKey: "google_flow_command")
    } else {
      json["google_flow_command"] = googleFlowCommand.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    json["retention_days"] = retentionDays
    json["retention_max_jobs"] = retentionMaxJobs
    json["queue_expire_seconds"] = queueExpireSeconds
    json["serialized_queue_expire_seconds"] = serializedQueueExpireSeconds
    json["check_for_updates"] = checkForUpdates
    json["custom_models"] = Self.parseCustomModels(customModels)
    var mcpTools = (json["mcp_tools"] as? [String: Any]) ?? [:]
    mcpTools["generate_image"] = mcpGenerateImageEnabled
    json["mcp_tools"] = mcpTools
    json["shell_mcp"] = shellMCP.toJSONDictionary()
    let data = try JSONSerialization.data(
      withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    guard try Data(contentsOf: file) == old else {
      throw Problem(
        L("配置有更新，请重新打开设置。", "Settings changed while saving. Please reopen Settings.", lang: language))
    }
    try (data + Data([10])).write(to: file, options: .atomic)
  }
}

struct ApprovalPreferences: Equatable {
  var allowAll = false
  var backgroundVisits = true
  var markedScripts = false
  var autoApproveMarkedScripts = false

  init(rules: ApprovalRules?, backgroundVisits: Bool) {
    self.backgroundVisits = backgroundVisits
    if let rules {
      self.allowAll = rules.allowsEverything
      self.markedScripts = rules.markedScriptsEnabled
      self.autoApproveMarkedScripts = rules.autoApprovesMarkedScripts
    }
  }

  func apply(to rules: inout ApprovalRules) {
    rules.autoAllowAllCommands = allowAll
    rules.autoRunMarkedScripts = markedScripts
    rules.autoApproveMarkedScripts = markedScripts ? autoApproveMarkedScripts : false
  }

  func ruleFieldsChanged(from other: Self) -> Bool {
    allowAll != other.allowAll
      || markedScripts != other.markedScripts
      || autoApproveMarkedScripts != other.autoApproveMarkedScripts
  }
}

final class MenuState: ObservableObject {
  @Published var snapshot = WorkerStatus()
  @Published var usage: UsageSnapshot?
  @Published var update: UpdateSnapshot?
  @Published var isCheckingUpdate = false
  @Published var login = SMAppService.mainApp.status
  @Published var accessibilityTrusted = AXIsProcessTrusted()
}

struct SettingsView: View {
  @ObservedObject var state: MenuState
  @State var config: Preferences
  let original: Preferences
  @State var approval: ApprovalPreferences
  let originalApproval: ApprovalPreferences
  let originalRules: ApprovalRules?
  let onRulesChanged: () -> Void
  let onOpenAccessibility: () -> Void
  let onUpdateChanged: () -> Void
  let close: () -> Void

  @State private var page = 0
  @State private var error = ""
  @State private var editing = ""
  @State private var alias = ""
  @State private var path = ""
  @State private var sheet = false
  @State private var login: Bool
  @State private var maxRunningText: String
  @State private var customModelsText: String
  @State private var autoPruneEnabled: Bool
  @State private var retentionDaysText: String
  @State private var retentionMaxJobsText: String
  @State private var dbSummaryText = ""
  @State private var pruneNotice = ""
  @State private var isPruningNow = false
  @State private var updateStatusNotice = ""
  @State private var integrationNotice = ""
  @State private var shellMCPEnvKey = ""
  @State private var shellMCPEnvValue = ""
  @State private var shellMCPNotice = ""

  private func t(_ zh: String, _ en: String) -> String {
    L(zh, en, lang: config.language)
  }

  init(
    state: MenuState,
    saved: Preferences,
    savedRules: ApprovalRules?,
    backgroundVisits: Bool,
    onRulesChanged: @escaping () -> Void,
    onOpenAccessibility: @escaping () -> Void,
    onUpdateChanged: @escaping () -> Void = {},
    close: @escaping () -> Void
  ) {
    self.state = state
    self.original = saved
    self.originalRules = savedRules
    let initialApproval = ApprovalPreferences(rules: savedRules, backgroundVisits: backgroundVisits)
    self.originalApproval = initialApproval
    self.onRulesChanged = onRulesChanged
    self.onOpenAccessibility = onOpenAccessibility
    self.onUpdateChanged = onUpdateChanged
    self.close = close
    _config = State(initialValue: saved)
    _approval = State(initialValue: initialApproval)
    _login = State(initialValue: state.login == .enabled || state.login == .requiresApproval)
    _maxRunningText = State(initialValue: String(saved.maxRunning))
    _customModelsText = State(initialValue: saved.customModels.joined(separator: ", "))
    _autoPruneEnabled = State(initialValue: saved.retentionDays > 0 || saved.retentionMaxJobs > 0)
    _retentionDaysText = State(initialValue: String(saved.retentionDays))
    _retentionMaxJobsText = State(initialValue: String(saved.retentionMaxJobs))
    _dbSummaryText = State(initialValue: L("读取中…", "Loading…", lang: saved.language))
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 42, height: 42)
        VStack(alignment: .leading, spacing: 4) {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Gemini Worker").font(.title2.weight(.semibold))
            Text("v\(resolvedAppVersion)")
              .font(.caption.monospaced().weight(.medium))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 7)
              .padding(.vertical, 2)
              .background(Color.secondary.opacity(0.14), in: Capsule())
              .help(appBuildTooltip)
            if let upd = state.update, upd.isUpdateAvailable(for: resolvedAppVersion) {
              Button {
                if let url = URL(string: UpdateChecker.validatedReleaseURL(upd.release_url)) {
                  NSWorkspace.shared.open(url)
                }
              } label: {
                Text(t("✨ 新版本 v\(upd.latest_version)", "✨ v\(upd.latest_version) available"))
                  .font(.caption.weight(.medium))
                  .foregroundStyle(Color.accentColor)
                  .padding(.horizontal, 8)
                  .padding(.vertical, 2)
                  .background(Color.accentColor.opacity(0.14), in: Capsule())
              }
              .buttonStyle(.plain)
              .help(
                t(
                  "点击打开 GitHub Release 页面下载新版本",
                  "Click to open GitHub Releases page"))
            }
          }
          Text(
            state.snapshot.description
              + t(
                "  ·  \(state.snapshot.running) 项运行中，\(state.snapshot.waiting) 项排队",
                "  ·  \(state.snapshot.running) running, \(state.snapshot.waiting) queued"
              )
          )
          .foregroundStyle(.secondary)
        }
        Spacer()
      }.padding(.horizontal, 24).padding(.vertical, 14)
      Picker(t("设置分类", "Section"), selection: $page) {
        Text(t("模型与任务", "Models")).tag(0)
        Text(t("项目文件夹", "Folders")).tag(1)
        Text(t("授权与审批", "Approvals")).tag(2)
        Text(t("后台运行", "Background")).tag(3)
        Text(t("MCP 接入", "MCP Setup")).tag(4)
      }.labelsHidden().pickerStyle(.segmented).padding(.horizontal, 24)
      Group {
        if page == 0 {
          models
        } else if page == 1 {
          projects
        } else if page == 2 {
          approvals
        } else if page == 3 {
          background
        } else {
          integrations
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      Divider()
      HStack {
        Text(error).font(.callout).foregroundStyle(.red).lineLimit(2)
        Spacer()
        Button(t("取消", "Cancel")) { close() }.keyboardShortcut(.cancelAction)
        Button(t("保存", "Save")) { save() }.keyboardShortcut(.defaultAction)
      }.padding(.horizontal, 22).frame(height: 60)
    }.frame(width: 660, height: 600).background(Color(nsColor: .windowBackgroundColor))
      .sheet(isPresented: $sheet) { folderEditor }
  }

  private var appBuildTooltip: String {
    if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty {
      return "v\(resolvedAppVersion) (build \(build))"
    }
    return "v\(resolvedAppVersion)"
  }

  private func displayModelLabel(_ slug: String) -> String {
    if Preferences.models.contains(slug) {
      return "4 " + slug.capitalized
    }
    return slug
  }

  var models: some View {
    let availableModels = config.availableTaskModels
    return Form {
      Section(t("对话 · Chat", "Chat Mode")) {
        Picker(t("默认模型", "Default Model"), selection: $config.chat) {
          Text(t("自动", "Auto")).tag("auto")
          ForEach(availableModels, id: \.self) { Text(displayModelLabel($0)).tag($0) }
        }
        Picker(t("思考等级", "Thinking Level"), selection: $config.level) {
          Text(t("跟随客户端", "Client Default")).tag("")
          Text(t("低", "Low")).tag("low")
          Text(t("中", "Medium")).tag("medium")
          Text(t("高", "High")).tag("high")
        }.pickerStyle(.segmented).disabled(config.chat == "auto")
      }
      Section(t("任务 · Task", "Task Mode")) {
        Picker(t("默认模型", "Default Model"), selection: $config.task) {
          ForEach(availableModels, id: \.self) { Text(displayModelLabel($0)).tag($0) }
        }
        Toggle(t("固定关联用户主目录", "Pin User Home Folder (fixed_home)"), isOn: $config.fixedHome)
        if config.fixedHome {
          LabeledContent(t("Gemini 关联目录", "Attached Directory"), value: Preferences.homePath)
        } else {
          Picker(t("默认文件夹", "Default Folder"), selection: $config.folder) {
            Text(t("不关联", "None")).tag("")
            ForEach(config.folders.keys.sorted(), id: \.self) { Text($0).tag($0) }
            if !config.folder.isEmpty && config.folders[config.folder] == nil {
              Text(config.folder).tag(config.folder)
            }
          }
        }
      }
      Section(t("自定义模型名（可选）", "Custom Models (Optional)")) {
        TextField(
          t("逗号分隔，如：pro, flash, oxygen", "Comma-separated, e.g.: pro, flash, oxygen"),
          text: $customModelsText
        )
        .textFieldStyle(.roundedBorder)
        .onChange(of: customModelsText) { _, raw in
          let parsed = Preferences.parseCustomModels(
            raw.split(separator: ",").map { String($0) })
          config.customModels = parsed
          if config.chat != "auto" && !config.availableTaskModels.contains(config.chat) {
            config.chat = "carbon"
          }
          if !config.availableTaskModels.contains(config.task) {
            config.task = "carbon"
          }
        }
        Text(
          t(
            "如果 Google 未来新增或重命名了 Gemini 桌面端模型，可在此填入客户端菜单中的模型关键词，无需重新编译。",
            "If Google adds or renames models in Gemini.app, list their keywords here to use them without rebuilding."
          )
        )
        .font(.callout).foregroundStyle(.secondary)
      }
      Text(
        config.fixedHome
          ? t(
            "当前项目目录是工作起点，Gemini 可访问主目录下的其他项目。",
            "The project path acts as the working starting point; Gemini can read sibling projects under Home."
          )
          : t(
            "单次派单指定的模型和文件夹优先。更改仅对新任务生效。",
            "Per-request model and folder overrides take precedence. Changes apply to new jobs."
          )
      )
      .foregroundStyle(.secondary)
    }.formStyle(.grouped).onChange(of: config.chat) { _, value in
      if value == "auto" { config.level = "" }
    }
  }

  var projects: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(t("文件夹别名", "Folder Aliases")).font(.headline)
        Spacer()
        Button {
          if let item = config.folders.first(where: {
            $0.value == "~" || $0.value == Preferences.homePath
          }) {
            edit(item.key)
          } else {
            editing = ""
            alias = FileManager.default.homeDirectoryForCurrentUser.lastPathComponent
            path = "~"
            sheet = true
          }
        } label: {
          Label(t("用户主目录", "Home Folder"), systemImage: "house")
        }
        Button {
          edit("")
        } label: {
          Label(t("添加文件夹", "Add Folder"), systemImage: "plus")
        }
      }
      List {
        ForEach(config.folders.keys.sorted(), id: \.self) { key in
          HStack(spacing: 10) {
            Image(systemName: "folder.fill").font(.title2).foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 3) {
              Text(
                key + (!config.fixedHome && key == config.folder ? t(" · 默认", " · Default") : "")
              ).fontWeight(.medium)
              Text(Preferences.folderLabel(config.folders[key] ?? "", lang: config.language))
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(config.folders[key] ?? "")
            }
            Spacer()
            Button(t("编辑", "Edit")) { edit(key) }.buttonStyle(.borderless)
            Button {
              config.folders.removeValue(forKey: key)
              if config.folder == key { config.folder = "" }
            } label: {
              Image(systemName: "minus.circle")
            }.buttonStyle(.borderless)
              .help(t("移除别名，不删除文件", "Remove alias without deleting files"))
              .accessibilityLabel(t("移除 ", "Remove ") + key)
          }.padding(.vertical, 5)
        }
      }.listStyle(.bordered).overlay {
        if config.folders.isEmpty {
          Text(t("添加常用项目后，就可以按别名派单。", "Add frequently used directories to reference them by alias."))
            .foregroundStyle(.secondary)
        }
      }
      Text(
        t(
          "首次使用请先在 Gemini 的「任务 → 文件夹」中关联目录。移除别名不会删除文件或撤销 Gemini 的权限。",
          "First authorize the folder inside Gemini (Task → Folder). Removing an alias never deletes files or revokes Gemini access."
        )
      )
      .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }.padding(24)
  }

  var approvals: some View {
    let rulesMissing = originalRules == nil
    let hasLog = FileManager.default.fileExists(atPath: LocalScriptRunner.logFile.path)
    return Form {
      if rulesMissing {
        Section {
          Text(
            t(
              "当前无法读取 rules.json，自动放行已暂停。请点下方「编辑 rules.json…」修复后重新打开设置。",
              "Unable to read rules.json; auto-approvals are paused. Edit rules.json and reopen Settings."
            )
          )
          .foregroundStyle(.red)
        }
      }
      Section(t("Gemini 内嵌授权策略", "Gemini Inline Approvals")) {
        Toggle(
          t("全部自动允许（直通放行）", "Auto-allow all Gemini cards (pass-through)"),
          isOn: $approval.allowAll
        )
        .disabled(rulesMissing)
        Text(
          t(
            "Worker 不再对 Gemini 卡片做二次内容校验，所有放行判断完全由你掌控：开启后，Gemini 对话内嵌的命令卡片、权限确认卡片、扩展连接卡片与本地 MCP 关联弹窗将直接放行（仅保留结构安全边界：绝不点击 macOS 系统弹窗或交互式提问卡片）；关闭后，Worker 不自动点击也不弹二次审核窗，全部交由你在 Gemini 客户端内直接处理。",
            "Worker performs zero secondary content validation on Gemini cards—approval decisions belong solely to you. When enabled, all inline Gemini command, permission, extension cards, and local MCP connect sheets pass straight through (structural safety still never clicks macOS system sheets or interactive question cards). When disabled, Worker neither auto-approves nor pops up a secondary review window; approve directly inside Gemini.app."
          )
        )
        .font(.callout).foregroundStyle(.secondary)
        Toggle(t("巡检后台会话（临时切换）", "Sweep background conversations"), isOn: $approval.backgroundVisits)
          .disabled(!approval.allowAll)
        Text(
          t(
            "全部自动允许开启时，轮询侧栏中需要注意的会话，直通放行命令或权限卡片后切回原对话。",
            "When auto-allow is enabled, temporarily visits background conversations marked Needs Attention, passes through approval cards, and returns."
          )
        )
        .font(.callout).foregroundStyle(.secondary)
      }
      Section(t("本机标记脚本（高风险，默认关闭）", "Marked Local Scripts (Opt-In, Off by Default)")) {
        Toggle(
          t("启用 # gemini-worker:run 本机脚本接管", "Enable # gemini-worker:run local script runner"),
          isOn: $approval.markedScripts
        )
        .disabled(rulesMissing)
        if approval.markedScripts {
          Toggle(
            t("全放行模式下免确认自动执行标记脚本", "Auto-execute marked scripts under Allow All (unsafe)"),
            isOn: $approval.autoApproveMarkedScripts
          )
          .disabled(rulesMissing || !approval.allowAll)
        }
        Text(
          t(
            "默认关闭以防范外部代码仓的提示词注入风险。仅在你信任所有工作区并需要本机 zsh 执行代码块时再开启。",
            "Disabled by default to mitigate indirect prompt injection from untrusted repos. Only enable if you explicitly want local /bin/zsh execution."
          )
        )
        .font(.callout).foregroundStyle(.secondary)
        HStack(spacing: 12) {
          Button(t("编辑 rules.json…", "Edit rules.json…")) { openRulesFile() }
          Button(t("查看上次本机脚本日志…", "Open Last Script Log…")) { openLastScriptLog() }
            .disabled(!hasLog)
            .help(hasLog ? LocalScriptRunner.logFile.path : t("暂无本机脚本执行日志", "No local script log yet"))
        }
      }
    }.formStyle(.grouped)
  }

  private func edit(_ key: String) {
    editing = key
    alias = key
    path = config.folders[key] ?? ""
    if key.isEmpty {
      choose()
      if path.isEmpty { return }
    }
    sheet = true
  }
  private func choose() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = t("选择项目", "Choose Folder")
    if panel.runModal() == .OK, let url = panel.url {
      let folder = url.resolvingSymlinksInPath()
      path = (folder.path as NSString).abbreviatingWithTildeInPath
      if alias.isEmpty { alias = folder.lastPathComponent }
    }
  }
  private func openRulesFile() {
    if !NSWorkspace.shared.open(ApprovalRules.file) {
      error = t("无法打开 rules.json，请检查 ", "Unable to open rules.json at ") + ApprovalRules.file.path
    }
  }
  private func openLastScriptLog() {
    if FileManager.default.fileExists(atPath: LocalScriptRunner.logFile.path) {
      if !NSWorkspace.shared.open(LocalScriptRunner.logFile) {
        error = t("无法打开本机脚本日志。", "Unable to open local script log.")
      }
    } else {
      error = t("暂无本机脚本执行日志。", "No local script execution log found.")
    }
  }

  var folderEditor: some View {
    let key = alias.trimmingCharacters(in: .whitespacesAndNewlines)
    let issue = config.folderIssue(path, alias: key, editing: editing)
    return VStack(alignment: .leading, spacing: 15) {
      Text(t("项目文件夹", "Project Folder")).font(.headline)
      LabeledContent(t("别名", "Alias")) {
        TextField(t("文件夹别名", "Folder alias"), text: $alias).labelsHidden().textFieldStyle(.roundedBorder)
      }
      HStack {
        Text(Preferences.folderLabel(path, lang: config.language))
          .truncationMode(.middle).lineLimit(1)
          .help(Preferences.folderLabel(path, lang: config.language))
        Spacer()
        Button(t("更改…", "Change…")) { choose() }
      }
      if let issue {
        Text(issue).foregroundStyle(.red)
      } else if path == "~" || path == Preferences.homePath {
        Text(
          t(
            "保存只添加别名。使用此别名派单时，Gemini 将关联整个主目录。",
            "Saving adds the alias only. Dispatching with this alias attaches your entire Home folder."
          )
        )
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Spacer()
        Button(t("取消", "Cancel")) { sheet = false }.keyboardShortcut(.cancelAction)
        Button(t("确定", "OK")) {
          if !editing.isEmpty {
            config.folders.removeValue(forKey: editing)
            if config.folder == editing { config.folder = key }
          }
          config.folders[key] = path
          sheet = false
        }.keyboardShortcut(.defaultAction).disabled(issue != nil)
      }
    }.frame(width: 370).padding(24)
  }

  var background: some View {
    Form {
      Section(t("界面与菜单栏", "Interface & Menu Bar")) {
        Picker(t("显示语言", "Language"), selection: $config.language) {
          Text(t("跟随系统（自动）", "System (Auto)")).tag(AppLanguage.auto)
          Text("English").tag(AppLanguage.en)
          Text("简体中文").tag(AppLanguage.zh)
        }
        Toggle(t("登录 Mac 时自动启动", "Launch at macOS Login"), isOn: $login)
        if state.login == .requiresApproval {
          Button(t("在系统设置中允许登录项…", "Approve Login Item in System Settings…")) {
            SMAppService.openSystemSettingsLoginItems()
          }
        }
        LabeledContent(t("当前状态", "Current Status"), value: state.snapshot.description)
        LabeledContent(t("辅助功能权限", "Accessibility")) {
          HStack(spacing: 8) {
            Text(state.accessibilityTrusted ? t("已授权", "Granted") : t("未授权", "Not Granted"))
              .foregroundStyle(state.accessibilityTrusted ? Color.secondary : Color.red)
            if !state.accessibilityTrusted {
              Button(t("打开系统设置…", "Open System Settings…")) { onOpenAccessibility() }
            }
          }
        }
        Toggle(
          t("自动检查新版本（每 24 小时）", "Automatically check for updates (every 24h)"),
          isOn: $config.checkForUpdates
        )
        LabeledContent(t("软件更新", "Software Updates")) {
          HStack(spacing: 8) {
            if let upd = state.update, upd.isUpdateAvailable(for: resolvedAppVersion) {
              Text(t("发现新版本 v\(upd.latest_version)", "v\(upd.latest_version) available"))
                .foregroundStyle(Color.accentColor)
              Button(t("打开下载页", "Open Release")) {
                if let url = URL(string: UpdateChecker.validatedReleaseURL(upd.release_url)) {
                  NSWorkspace.shared.open(url)
                }
              }
            } else if let upd = state.update {
              Text(t("已是最新 (v\(upd.latest_version))", "Up to date (v\(upd.latest_version))"))
                .foregroundStyle(.secondary)
            } else {
              Text(t("v\(resolvedAppVersion) · 尚未检查", "v\(resolvedAppVersion) · Not checked yet"))
                .foregroundStyle(.secondary)
            }
            Button(state.isCheckingUpdate ? t("检查中…", "Checking…") : t("检查更新", "Check Now")) {
              checkForUpdatesFromSettings()
            }
            .disabled(state.isCheckingUpdate)
          }
        }
        if !updateStatusNotice.isEmpty {
          Text(updateStatusNotice)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
      Section(t("调度", "Scheduling")) {
        LabeledContent(t("同时运行的会话上限", "Max Concurrent Sessions")) {
          HStack(spacing: 6) {
            TextField("", text: $maxRunningText)
              .labelsHidden()
              .multilineTextAlignment(.trailing)
              .monospacedDigit()
              .textFieldStyle(.roundedBorder)
              .frame(width: 60)
              .onChange(of: maxRunningText) { _, raw in
                let digits = raw.filter(\.isNumber)
                if digits != raw {
                  maxRunningText = digits
                  return
                }
                if let parsed = Int(digits), Preferences.maxRunningRange.contains(parsed) {
                  if config.maxRunning != parsed {
                    config.maxRunning = parsed
                  }
                }
              }
              .onSubmit {
                clampMaxRunningText()
              }
              .onKeyPress(.upArrow) {
                stepMaxRunning(by: 1)
                return .handled
              }
              .onKeyPress(.downArrow) {
                stepMaxRunning(by: -1)
                return .handled
              }
            Stepper(
              "",
              value: Binding(
                get: { config.maxRunning },
                set: { newValue in
                  let clamped = min(
                    max(newValue, Preferences.maxRunningRange.lowerBound),
                    Preferences.maxRunningRange.upperBound)
                  config.maxRunning = clamped
                  maxRunningText = String(clamped)
                }
              ),
              in: Preferences.maxRunningRange
            )
            .labelsHidden()
            Text("1–15")
              .foregroundStyle(.secondary)
              .font(.caption)
          }
        }
        LabeledContent(
          t("额度自动采样", "Usage Polling"),
          value: t("运行中每 1 分钟 · 空闲每 30 分钟", "1 min active · 30 min idle")
        )
        Toggle(
          t("空闲时自动重启高内存 Gemini", "Auto-restart bloated Gemini.app when idle"),
          isOn: Binding(
            get: { config.autoRestartGeminiMB > 0 },
            set: { enabled in
              config.autoRestartGeminiMB = enabled ? Preferences.defaultAutoRestartGeminiMB : 0
            }
          )
        )
        if config.autoRestartGeminiMB > 0 {
          Picker(t("内存阈值", "Memory Threshold"), selection: $config.autoRestartGeminiMB) {
            ForEach(
              Array(Set(Preferences.autoRestartPresetsMB + [config.autoRestartGeminiMB])).sorted(),
              id: \.self
            ) { mb in
              Text(mb % 1024 == 0 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
            }
          }
        }
        Picker(
          t("发车受阻排队超时", "Blocked Queue Timeout"),
          selection: $config.queueExpireSeconds
        ) {
          ForEach(
            Array(Set(Preferences.queueExpirePresets + [config.queueExpireSeconds])).filter { $0 > 0 }.sorted(),
            id: \.self
          ) { sec in
            Text(sec % 60 == 0 ? t("\(sec / 60) 分钟", "\(sec / 60) min") : t("\(sec) 秒", "\(sec)s"))
              .tag(sec)
          }
          Text(t("不过期（0）", "Never (0)")).tag(0)
        }
        Picker(
          t("串行排队总上限", "Serialized Queue Cap"),
          selection: $config.serializedQueueExpireSeconds
        ) {
          ForEach(
            Array(Set(Preferences.serializedQueueExpirePresets + [config.serializedQueueExpireSeconds]))
              .filter { $0 > 0 }.sorted(),
            id: \.self
          ) { sec in
            Text(sec % 60 == 0 ? t("\(sec / 60) 分钟", "\(sec / 60) min") : t("\(sec) 秒", "\(sec)s"))
              .tag(sec)
          }
          Text(t("不限（0）", "Unlimited (0)")).tag(0)
        }
        Toggle(
          t("队列自愈时允许自动重启 Gemini（L3）", "Allow automatic Gemini.app restart during queue self-healing (L3)"),
          isOn: $config.selfHealAutoRestart
        )
        Toggle(
          t(
            "优先使用 Google Flow MCP 生成图片与视频（失败回退 Gemini App）",
            "Prefer Google Flow MCP for image & video generation (fallback to Gemini App)"),
          isOn: $config.googleFlowEnabled
        )
        if config.googleFlowEnabled {
          Picker(
            t("Flow 视频默认分辨率", "Flow Video Resolution"),
            selection: $config.googleFlowVideoResolution
          ) {
            Text("720p (3 pts/s)").tag("720p")
            Text("360p (1 pt/s)").tag("360p")
          }
          Picker(
            t("Flow 单次扣点上限", "Flow Max Credits / Job"),
            selection: $config.googleFlowMaxCredits
          ) {
            ForEach(
              Array(Set([30, 50, 100, 200, 500, config.googleFlowMaxCredits])).sorted(),
              id: \.self
            ) { pts in
              Text("\(pts)").tag(pts)
            }
          }
        }
        Toggle(
          t(
            "双击 Esc 全局急停开关（立即暂停派单并中止当前 AX 等待）",
            "Double-Esc global emergency stop (pause dispatch & abort active AX wait)"),
          isOn: $config.doubleEscKillSwitch
        )
        Toggle(
          t(
            "清空非空用户草稿时启用本地物理鼠标确认门禁（不可由 MCP 绕过）",
            "Require local physical mouse confirmation before clearing non-empty user draft"),
          isOn: $config.physicalConfirmGate
        )
        Text(
          t(
            "默认并发 5（可调 1–15，对齐 Gemini 官方 15 任务并发硬上限）；独立项目并行，同项目或父子项目排队。发车受阻默认 10 分钟未进入运行队列即自动抛弃并报 queue_expired；正常串行等待前方在途任务默认总上限 30 分钟（避免无限堆积）。空闲自动重启与队列 L3 自愈重启均仅在无真实用户草稿且 Gemini 不在最前台时触发（冷却 30 分钟，1 小时最多 2 次熔断）。本地物理确认门禁开启后，远程无人值守清障将超时自动拒绝（Fail-Closed）。",
            "Default concurrency is 5 (1–15, matching Gemini's official 15-task concurrency cap). Disjoint project directories run in parallel; overlapping paths serialize. Queued jobs blocked from entering Gemini expire after 10 min by default (error: queue_expired), while legitimately serialized jobs waiting behind active work have a 30-min total cap by default. Idle memory restart and L3 queue self-heal restart only trigger when no user draft exists and Gemini is in the background (30-min cooldown, max 2/hour circuit breaker). When local physical confirmation gate is enabled, unattended remote draft clearing fails closed after 30s."
          )
        )
        .foregroundStyle(.secondary)
      }
      Section(t("历史记录与数据库", "History & Queue Database")) {
        Toggle(
          t("空闲时自动清理历史任务", "Auto-prune terminal history while idle"),
          isOn: Binding(
            get: { autoPruneEnabled },
            set: { enabled in
              autoPruneEnabled = enabled
              if enabled {
                if config.retentionDays == 0 && config.retentionMaxJobs == 0 {
                  config.retentionDays = Preferences.defaultRetentionDays
                  config.retentionMaxJobs = Preferences.defaultRetentionMaxJobs
                }
              } else {
                config.retentionDays = 0
                config.retentionMaxJobs = 0
              }
              retentionDaysText = String(config.retentionDays)
              retentionMaxJobsText = String(config.retentionMaxJobs)
            }
          )
        )
        if autoPruneEnabled {
          LabeledContent(t("保留天数", "Retention Days")) {
            HStack(spacing: 6) {
              TextField("", text: $retentionDaysText)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .textFieldStyle(.roundedBorder)
                .frame(width: 72)
                .onChange(of: retentionDaysText) { _, raw in
                  let digits = raw.filter(\.isNumber)
                  if digits != raw {
                    retentionDaysText = digits
                    return
                  }
                  if let parsed = Int(digits),
                    parsed == 0 || Preferences.retentionDaysRange.contains(parsed)
                  {
                    if config.retentionDays != parsed { config.retentionDays = parsed }
                  }
                }
                .onSubmit { clampRetentionDaysText() }
              Stepper(
                "",
                value: Binding(
                  get: { config.retentionDays },
                  set: { newValue in
                    let clamped =
                      newValue <= 0 ? 0 : min(newValue, Preferences.retentionDaysRange.upperBound)
                    config.retentionDays = clamped
                    retentionDaysText = String(clamped)
                  }
                ),
                in: 0...Preferences.retentionDaysRange.upperBound
              )
              .labelsHidden()
              Text(t("天（0 不限）", "days (0 = unlimited)"))
                .foregroundStyle(.secondary)
                .font(.caption)
            }
          }
          LabeledContent(t("最多保留条数", "Max Terminal Jobs")) {
            HStack(spacing: 6) {
              TextField("", text: $retentionMaxJobsText)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .textFieldStyle(.roundedBorder)
                .frame(width: 72)
                .onChange(of: retentionMaxJobsText) { _, raw in
                  let digits = raw.filter(\.isNumber)
                  if digits != raw {
                    retentionMaxJobsText = digits
                    return
                  }
                  if let parsed = Int(digits),
                    parsed == 0 || Preferences.retentionMaxJobsRange.contains(parsed)
                  {
                    if config.retentionMaxJobs != parsed { config.retentionMaxJobs = parsed }
                  }
                }
                .onSubmit { clampRetentionMaxJobsText() }
              Stepper(
                "",
                value: Binding(
                  get: { config.retentionMaxJobs },
                  set: { newValue in
                    let clamped: Int
                    if newValue <= 0 {
                      clamped = 0
                    } else if config.retentionMaxJobs == 0 {
                      clamped = max(Preferences.retentionMaxJobsRange.lowerBound, newValue)
                    } else {
                      clamped = min(
                        max(newValue, Preferences.retentionMaxJobsRange.lowerBound),
                        Preferences.retentionMaxJobsRange.upperBound)
                    }
                    config.retentionMaxJobs = clamped
                    retentionMaxJobsText = String(clamped)
                  }
                ),
                in: 0...Preferences.retentionMaxJobsRange.upperBound,
                step: 100
              )
              .labelsHidden()
              Text(t("条（0 不限）", "jobs (0 = unlimited)"))
                .foregroundStyle(.secondary)
                .font(.caption)
            }
          }
        }
        LabeledContent(t("当前队列库", "Queue Database")) {
          HStack(spacing: 8) {
            Text(dbSummaryText)
              .foregroundStyle(.secondary)
              .monospacedDigit()
            Button(isPruningNow ? t("清理中…", "Pruning…") : t("立即清理", "Prune Now")) {
              runManualPruneNow()
            }
            .disabled(isPruningNow)
          }
        }
        if !pruneNotice.isEmpty {
          Text(pruneNotice)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Text(
          t(
            "默认保留 30 天内且最多 1000 条已结束任务（done / error / canceled），每 6 小时在队列空闲时自动清理。进行中与 unconfirmed 记录不会被自动删除；SQLite 已启用 WAL 并发模式。",
            "Defaults to keeping terminal jobs (done/error/canceled) for 30 days / max 1000 rows, auto-pruned every 6h while idle. Active and unconfirmed jobs are never auto-deleted. SQLite WAL mode is enabled."
          )
        )
        .foregroundStyle(.secondary)
      }
      Section(t("配置文件与日志", "Config & Logs")) {
        LabeledContent(t("Worker 配置", "Config File")) {
          Text((WorkerPaths.config.path as NSString).abbreviatingWithTildeInPath)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(WorkerPaths.config.path)
        }
        LabeledContent(t("运行日志", "Runtime Log")) {
          Text((WorkerLogger.logFile.path as NSString).abbreviatingWithTildeInPath)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(WorkerLogger.logFile.path)
        }
      }
      Text(
        t(
          "关闭窗口后 Worker 继续运行。菜单栏仅保留状态、暂停派单和待审命令处理。",
          "Closing this window keeps Gemini Worker running in the menu bar."
        )
      ).foregroundStyle(.secondary)
    }.formStyle(.grouped).onAppear { refreshDBSummary() }
  }

  private var mcpExecutablePath: String {
    if Bundle.main.bundleURL.pathExtension == "app",
      let exe = Bundle.main.executableURL?.path
    {
      return exe
    }
    return WorkerPaths.defaultInstalledExecutablePath
  }

  private func copyToPasteboard(_ text: String, label: String) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
    integrationNotice = t("已复制：\(label)", "Copied: \(label)")
  }

  private func pickShellMCPRoot() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    if panel.runModal() == .OK, let url = panel.url {
      let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
      if resolved == "/" {
        shellMCPNotice = t(
          "不能将磁盘根目录 / 加入 allowed_roots。",
          "Filesystem root '/' cannot be added to allowed_roots."
        )
        return
      }
      if !config.shellMCP.allowedRoots.contains(resolved) {
        config.shellMCP.allowedRoots.append(resolved)
      }
      shellMCPNotice = ""
    }
  }

  private func addShellMCPEnvDefault() {
    let key = shellMCPEnvKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let value = shellMCPEnvValue
    do {
      try ShellMCPPolicy.validateEnvKey(key)
      guard !value.contains("\0") else {
        throw Problem(
          t("环境变量值不能包含 NUL 字符。", "Environment value cannot contain NUL bytes.")
        )
      }
      config.shellMCP.envDefaults[key] = value
      shellMCPEnvKey = ""
      shellMCPEnvValue = ""
      shellMCPNotice = ""
    } catch let e as Problem {
      shellMCPNotice = e.message
    } catch {
      shellMCPNotice = error.localizedDescription
    }
  }

  var integrations: some View {
    let exe = mcpExecutablePath
    let codexCmd = "codex mcp add gemini_worker -- \"\(exe)\" mcp"
    let agyCmd = "agy mcp add gemini_worker \"\(exe)\" mcp"
    let claudeCmd = "claude mcp add --transport stdio gemini_worker -- \"\(exe)\" mcp"
    let genericJSON = """
      {
        "mcpServers": {
          "gemini_worker": {
            "command": "\(exe)",
            "args": ["mcp"]
          }
        }
      }
      """
    return Form {
      Section(t("原生单 App MCP 服务（零 Python 依赖）", "Native Single-App MCP Server (Zero Python)")) {
        LabeledContent(t("Server 名称", "Server Name"), value: "gemini_worker")
        LabeledContent(t("启动命令", "Command")) {
          HStack(spacing: 8) {
            Text("\"\(exe)\" mcp")
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
              .help("\"\(exe)\" mcp")
            Button(t("复制", "Copy")) {
              copyToPasteboard("\"\(exe)\" mcp", label: t("MCP 启动命令", "MCP command"))
            }
          }
        }
      }
      Section(t("一键复制客户端接入配置", "One-Click Client Setup")) {
        LabeledContent("Codex CLI") {
          Button(t("复制接入命令", "Copy Command")) {
            copyToPasteboard(codexCmd, label: t("Codex 接入命令", "Codex setup command"))
          }
        }
        LabeledContent("Antigravity (AGY)") {
          Button(t("复制接入命令", "Copy Command")) {
            copyToPasteboard(agyCmd, label: t("AGY 接入命令", "AGY setup command"))
          }
        }
        LabeledContent("Claude Code") {
          Button(t("复制接入命令", "Copy Command")) {
            copyToPasteboard(claudeCmd, label: t("Claude Code 接入命令", "Claude Code setup command"))
          }
        }
        LabeledContent(t("Cursor / Windsurf / Zed / 通用 JSON", "Cursor / Windsurf / Generic JSON")) {
          Button(t("复制 JSON 配置", "Copy JSON")) {
            copyToPasteboard(genericJSON, label: t("通用 MCP JSON 配置", "Generic MCP JSON"))
          }
        }
      }
      Section(t("共享 Skill 与终端快捷命令", "Shared Skill & CLI")) {
        LabeledContent(t("共享 Skill (SKILL.md)", "Shared Skill (SKILL.md)")) {
          Button(t("同步到本机客户端", "Sync to Local Clients")) {
            do {
              let synced = try WorkerClient.syncSharedSkill()
              if synced.isEmpty {
                integrationNotice = t(
                  "未检测到本机 AGY / Codex / Claude / Cursor / Windsurf / OpenCode / DSH 配置目录。",
                  "No local agent skill directories detected."
                )
              } else {
                integrationNotice = t(
                  "已同步 SKILL.md 到 \(synced.count) 个客户端目录。",
                  "Synced SKILL.md to \(synced.count) client directory(ies)."
                )
              }
            } catch let e as Problem {
              integrationNotice = t("同步失败：\(e.message)", "Sync failed: \(e.message)")
            } catch {
              integrationNotice = t(
                "同步失败：\(error.localizedDescription)", "Sync failed: \(error.localizedDescription)")
            }
          }
        }
        LabeledContent(t("CLI 软链 (~/.local/bin/gemini-worker)", "CLI Symlink (~/.local/bin/gemini-worker)")) {
          Button(t("安装 / 更新", "Install / Update")) {
            do {
              let path = try WorkerClient.installCLISymlink()
              integrationNotice = t("已安装软链：\(path)", "Installed symlink: \(path)")
            } catch {
              integrationNotice = t(
                "安装失败：\(error.localizedDescription)",
                "Install failed: \(error.localizedDescription)")
            }
          }
        }
        if !integrationNotice.isEmpty {
          Text(integrationNotice)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
      Section(t("本机 Shell MCP（实验性，默认关闭）", "Local Shell MCP (Experimental, Off by Default)")) {
        Toggle(
          t("启用 GeminiWorker shell-mcp 服务", "Enable GeminiWorker shell-mcp server"),
          isOn: $config.shellMCP.enabled
        )
        if config.shellMCP.enabled {
          VStack(alignment: .leading, spacing: 6) {
            HStack {
              Text(t("允许的工作目录 (allowed_roots)", "Allowed Directories (allowed_roots)"))
                .font(.subheadline.weight(.medium))
              Spacer()
              Button(t("添加目录", "Add Folder")) {
                pickShellMCPRoot()
              }
            }
            if config.shellMCP.allowedRoots.isEmpty {
              Text(
                t(
                  "未配置目录时处于 fail-closed 状态，所有工具调用都会被拒绝。",
                  "Fail-closed while empty: all tool calls are rejected until a directory is added."
                )
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            } else {
              ForEach(config.shellMCP.allowedRoots, id: \.self) { root in
                HStack(spacing: 8) {
                  Text(root)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                  Spacer()
                  Button {
                    config.shellMCP.allowedRoots.removeAll { $0 == root }
                  } label: {
                    Image(systemName: "minus.circle")
                  }
                  .buttonStyle(.borderless)
                  .accessibilityLabel(t("移除目录", "Remove directory"))
                }
              }
            }
          }
          VStack(alignment: .leading, spacing: 6) {
            Text(t("默认环境变量 (env_defaults)", "Default Environment (env_defaults)"))
              .font(.subheadline.weight(.medium))
            ForEach(config.shellMCP.envDefaults.keys.sorted(), id: \.self) { key in
              HStack(spacing: 8) {
                Text("\(key)=\(config.shellMCP.envDefaults[key] ?? "")")
                  .font(.caption.monospaced())
                  .lineLimit(1)
                  .truncationMode(.middle)
                Spacer()
                Button {
                  config.shellMCP.envDefaults.removeValue(forKey: key)
                } label: {
                  Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(t("移除环境变量", "Remove environment variable"))
              }
            }
            HStack(spacing: 6) {
              TextField(t("变量名", "KEY"), text: $shellMCPEnvKey)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 150)
              TextField(t("变量值", "value"), text: $shellMCPEnvValue)
                .textFieldStyle(.roundedBorder)
              Button(t("添加", "Add")) {
                addShellMCPEnvDefault()
              }
            }
          }
          Toggle(
            t(
              "派单提示中附带 shell-mcp 协作说明",
              "Include shell-mcp routing hint in project task prompts"
            ),
            isOn: $config.shellMCP.injectRoutingHint
          )
        }
        LabeledContent(t("启动命令", "Command")) {
          HStack(spacing: 8) {
            Text("\"\(exe)\" shell-mcp")
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
            Button(t("复制 JSON", "Copy JSON")) {
              let shellJSON = """
                {
                  "mcpServers": {
                    "gemini_shell_mcp": {
                      "command": "\(exe)",
                      "args": ["shell-mcp"]
                    }
                  }
                }
                """
              copyToPasteboard(shellJSON, label: t("Shell MCP JSON 配置", "Shell MCP JSON"))
            }
          }
        }
        if !shellMCPNotice.isEmpty {
          Text(shellMCPNotice)
            .font(.caption)
            .foregroundStyle(.orange)
        }
      }
      Text(
        t(
          "窗口提醒：官方 Gemini 主窗口可放在后台或非焦点状态，但必须保持完整展开在桌面（不可最小化、不可 ⌘H 隐藏、不可切为迷你悬浮框、不可收起左侧边栏）。",
          "Window tip: Gemini.app can sit behind other windows, but its full main window and left sidebar must remain unfolded on your desktop (never minimized, hidden with ⌘H, or collapsed to mini mode)."
        )
      )
      .foregroundStyle(.secondary)
    }.formStyle(.grouped)
  }

  private func stepMaxRunning(by delta: Int) {
    let base =
      Int(maxRunningText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? config.maxRunning
    let clamped = min(
      max(base + delta, Preferences.maxRunningRange.lowerBound),
      Preferences.maxRunningRange.upperBound)
    config.maxRunning = clamped
    maxRunningText = String(clamped)
  }

  private func clampMaxRunningText() {
    let trimmed = maxRunningText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parsed = Int(trimmed) else {
      maxRunningText = String(config.maxRunning)
      return
    }
    let clamped = min(
      max(parsed, Preferences.maxRunningRange.lowerBound),
      Preferences.maxRunningRange.upperBound)
    config.maxRunning = clamped
    maxRunningText = String(clamped)
  }

  private func clampRetentionDaysText() {
    let trimmed = retentionDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parsed = Int(trimmed) else {
      retentionDaysText = String(config.retentionDays)
      return
    }
    let clamped = parsed <= 0 ? 0 : min(parsed, Preferences.retentionDaysRange.upperBound)
    config.retentionDays = clamped
    retentionDaysText = String(clamped)
  }

  private func clampRetentionMaxJobsText() {
    let trimmed = retentionMaxJobsText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parsed = Int(trimmed) else {
      retentionMaxJobsText = String(config.retentionMaxJobs)
      return
    }
    let clamped =
      parsed <= 0
      ? 0
      : min(
        max(parsed, Preferences.retentionMaxJobsRange.lowerBound),
        Preferences.retentionMaxJobsRange.upperBound)
    config.retentionMaxJobs = clamped
    retentionMaxJobsText = String(clamped)
  }

  private func parseRetentionInputs() throws -> (days: Int, maxJobs: Int) {
    if !autoPruneEnabled { return (0, 0) }
    let trimmedDays = retentionDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedMax = retentionMaxJobsText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parsedDays = Int(trimmedDays),
      parsedDays == 0 || Preferences.retentionDaysRange.contains(parsedDays)
    else {
      throw Problem(
        t(
          "历史保留天数需为 0（不限）或 \(Preferences.retentionDaysRange.lowerBound)–\(Preferences.retentionDaysRange.upperBound) 之间的整数。",
          "Retention days must be 0 (unlimited) or \(Preferences.retentionDaysRange.lowerBound)–\(Preferences.retentionDaysRange.upperBound)."
        ))
    }
    guard let parsedMax = Int(trimmedMax),
      parsedMax == 0 || Preferences.retentionMaxJobsRange.contains(parsedMax)
    else {
      throw Problem(
        t(
          "历史保留条数需为 0（不限）或 \(Preferences.retentionMaxJobsRange.lowerBound)–\(Preferences.retentionMaxJobsRange.upperBound) 之间的整数。",
          "Retention max jobs must be 0 (unlimited) or \(Preferences.retentionMaxJobsRange.lowerBound)–\(Preferences.retentionMaxJobsRange.upperBound)."
        ))
    }
    guard parsedDays > 0 || parsedMax > 0 else {
      throw Problem(
        t(
          "保留天数与最多保留条数不能同时为 0；如需关闭请关闭上方自动清理开关。",
          "Days and max jobs cannot both be 0. Toggle auto-pruning off instead."
        ))
    }
    return (parsedDays, parsedMax)
  }

  private func checkForUpdatesFromSettings() {
    guard !state.isCheckingUpdate else { return }
    state.isCheckingUpdate = true
    updateStatusNotice = ""
    let lang = config.language
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let (snap, _) = try UpdateChecker.checkNow(
          dataDir: WorkerPaths.data, currentVersion: resolvedAppVersion, force: true)
        DispatchQueue.main.async {
          state.isCheckingUpdate = false
          state.update = snap
          onUpdateChanged()
          if snap.isUpdateAvailable(for: resolvedAppVersion) {
            updateStatusNotice = L(
              "发现新版本 v\(snap.latest_version)（当前 v\(resolvedAppVersion)）。不会自动下载安装，请点击「打开下载页」或运行 \(UpdateChecker.defaultUpgradeCommand)。",
              "v\(snap.latest_version) is available (current v\(resolvedAppVersion)). Updates are never auto-installed; click Open Release or run \(UpdateChecker.defaultUpgradeCommand).",
              lang: lang)
          } else {
            updateStatusNotice = L(
              "当前已是最新版本 v\(resolvedAppVersion)。",
              "You are already on the latest version v\(resolvedAppVersion).",
              lang: lang)
          }
        }
      } catch let e as Problem {
        DispatchQueue.main.async {
          state.isCheckingUpdate = false
          updateStatusNotice = L(
            "检查更新失败：\(e.message)（仅只读查询 GitHub Releases，不影响本地调度）",
            "Update check failed: \(e.message) (read-only GitHub Releases lookup; local scheduling is unaffected).",
            lang: lang)
        }
      } catch {
        DispatchQueue.main.async {
          state.isCheckingUpdate = false
          updateStatusNotice = L(
            "检查更新失败：\(error.localizedDescription)",
            "Update check failed: \(error.localizedDescription)",
            lang: lang)
        }
      }
    }
  }

  private func refreshDBSummary() {
    let lang = config.language
    DispatchQueue.global(qos: .utility).async {
      let client = WorkerClient(
        dataDir: WorkerPaths.data, configURL: WorkerPaths.config, allowLaunch: false)
      let text: String
      if let stats = try? client.history(limit: 1, state: nil, statsOnly: true) {
        let total = (stats["total_jobs"] as? Int) ?? 0
        let bytes =
          (stats["db_size_bytes"] as? Int64) ?? Int64((stats["db_size_bytes"] as? Int) ?? 0)
        let sizeStr = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let mode = ((stats["journal_mode"] as? String) ?? "unknown").uppercased()
        text = L(
          "\(total) 条记录 · \(sizeStr) · \(mode)",
          "\(total) jobs · \(sizeStr) · \(mode)",
          lang: lang)
      } else {
        text = L("暂无队列数据库", "No queue database yet", lang: lang)
      }
      DispatchQueue.main.async {
        dbSummaryText = text
      }
    }
  }

  private func runManualPruneNow() {
    guard autoPruneEnabled else {
      pruneNotice = t(
        "当前已关闭自动清理；请先开启并设置保留天数/条数，或使用 gemini-worker prune 命令。",
        "Auto-pruning is off. Enable it first or run `gemini-worker prune`."
      )
      return
    }
    let parsed: (days: Int, maxJobs: Int)
    do {
      parsed = try parseRetentionInputs()
      error = ""
    } catch let e as Problem {
      error = e.message
      return
    } catch {
      self.error = error.localizedDescription
      return
    }
    isPruningNow = true
    pruneNotice = ""
    let lang = config.language
    DispatchQueue.global(qos: .userInitiated).async {
      let client = WorkerClient(
        dataDir: WorkerPaths.data, configURL: WorkerPaths.config, allowLaunch: false)
      do {
        let res = try client.prune(
          days: parsed.days, keep: parsed.maxJobs, dryRun: false, vacuum: true)
        let delJobs = (res["deleted_jobs"] as? Int) ?? 0
        let delMaint = (res["deleted_maintenance"] as? Int) ?? 0
        let delRec = (res["deleted_recovery"] as? Int) ?? 0
        let rem = (res["remaining_jobs"] as? Int) ?? 0
        let afterBytes =
          (res["db_size_after_bytes"] as? Int64)
          ?? Int64((res["db_size_after_bytes"] as? Int) ?? 0)
        let sizeStr = ByteCountFormatter.string(fromByteCount: afterBytes, countStyle: .file)
        let notice: String
        if delJobs + delMaint + delRec == 0 {
          notice = L(
            "暂无过期记录（当前 \(rem) 条，\(sizeStr)）。",
            "No expired records (\(rem) remaining, \(sizeStr)).",
            lang: lang)
        } else {
          notice = L(
            "已清理 \(delJobs) 条历史任务（维护 \(delMaint) · 恢复 \(delRec)），剩余 \(rem) 条（\(sizeStr)）。",
            "Pruned \(delJobs) jobs (maint \(delMaint) · recovery \(delRec)); \(rem) remaining (\(sizeStr)).",
            lang: lang)
        }
        DispatchQueue.main.async {
          isPruningNow = false
          pruneNotice = notice
          refreshDBSummary()
        }
      } catch let e as Problem {
        DispatchQueue.main.async {
          isPruningNow = false
          error = L("清理失败：\(e.message)", "Prune failed: \(e.message)", lang: lang)
        }
      } catch {
        DispatchQueue.main.async {
          isPruningNow = false
          self.error = L(
            "清理失败：\(error.localizedDescription)",
            "Prune failed: \(error.localizedDescription)",
            lang: lang)
        }
      }
    }
  }

  private func save() {
    do {
      let trimmedLimit = maxRunningText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let parsedLimit = Int(trimmedLimit), Preferences.maxRunningRange.contains(parsedLimit)
      else {
        throw Problem(
          t(
            "同时运行的会话上限需为 \(Preferences.maxRunningRange.lowerBound)–\(Preferences.maxRunningRange.upperBound) 之间的整数。",
            "Concurrent sessions must be an integer between \(Preferences.maxRunningRange.lowerBound) and \(Preferences.maxRunningRange.upperBound)."
          ))
      }
      config.maxRunning = parsedLimit
      maxRunningText = String(parsedLimit)
      let parsedRetention = try parseRetentionInputs()
      config.retentionDays = parsedRetention.days
      config.retentionMaxJobs = parsedRetention.maxJobs
      retentionDaysText = String(parsedRetention.days)
      retentionMaxJobsText = String(parsedRetention.maxJobs)
      if config != original { try config.save(original) }
      var approvalTouched = false
      if let originalRules, approval.ruleFieldsChanged(from: originalApproval) {
        guard try ApprovalRules.load() == originalRules else {
          throw Problem(
            t("授权规则已由其他程序更改，请重新打开设置。", "Approval rules were modified externally. Please reopen Settings.")
          )
        }
        var updated = originalRules
        approval.apply(to: &updated)
        try updated.save()
        approvalTouched = true
      }
      if approval.backgroundVisits != originalApproval.backgroundVisits {
        Monitor.backgroundEnabled = approval.backgroundVisits
        approvalTouched = true
      }
      if approvalTouched {
        onRulesChanged()
      }
      let registered = state.login == .enabled || state.login == .requiresApproval
      if registered != login {
        if login {
          try SMAppService.mainApp.register()
        } else {
          try SMAppService.mainApp.unregister()
        }
        state.login = SMAppService.mainApp.status
        if state.login == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
      }
      close()
    } catch let e as Problem { error = e.message } catch { self.error = error.localizedDescription }
  }
}
