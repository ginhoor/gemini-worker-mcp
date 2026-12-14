import ApplicationServices
import ServiceManagement
import SwiftUI

struct Preferences: Equatable {
  static let defaultMaxRunning = 5
  static let maxRunningRange = 1...50
  static let defaultAutoRestartGeminiMB = 3072
  static let autoRestartGeminiRange = 1024...16384
  static let autoRestartPresetsMB = [2048, 3072, 4096, 6144]
  static let defaultRetentionDays = 30
  static let retentionDaysRange = 1...3650
  static let defaultRetentionMaxJobs = 1000
  static let retentionMaxJobsRange = 10...100000
  var chat = "carbon", level = "low", task = "carbon", folder = "", maxRunning = Preferences.defaultMaxRunning
  var autoRestartGeminiMB = Preferences.defaultAutoRestartGeminiMB
  var retentionDays = Preferences.defaultRetentionDays
  var retentionMaxJobs = Preferences.defaultRetentionMaxJobs
  var fixedHome = false
  var folders = [String: String]()
  static var homePath: String { FileManager.default.homeDirectoryForCurrentUser.path }
  static func folderLabel(_ path: String) -> String {
    path == "~" || path == homePath ? "用户主目录 · " + homePath : path
  }
  func folderIssue(_ path: String, alias: String, editing: String) -> String? {
    if path.isEmpty { return "请选择文件夹。" }
    if path == "/" { return "不能选择磁盘根目录 /，可以选择用户主目录。" }
    if alias.isEmpty { return "请输入文件夹别名。" }
    if alias.contains("/") || alias == "~" { return "别名不能包含斜杠，也不能是 ~。" }
    if alias != editing && folders[alias] != nil { return "此别名已存在，请换一个名称。" }
    return nil
  }
  static let models = ["hydrogen", "neon", "carbon"]
  static func load(_ file: URL = WorkerPaths.config) throws -> Self {
    let data = try Data(contentsOf: file)
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let c = json["chat"] as? [String: Any], let t = json["task"] as? [String: Any],
      let chat = c["model"] as? String, let task = t["model"] as? String,
      (models + ["auto"]).contains(chat), models.contains(task)
    else { throw Problem("config_error") }
    let level = c["thinking"] as? String ?? ""
    let limit = json["max_running"] as? Int ?? Self.defaultMaxRunning
    let restartMB = json["auto_restart_gemini_mb"] as? Int ?? Self.defaultAutoRestartGeminiMB
    let retentionDays = json["retention_days"] as? Int ?? Self.defaultRetentionDays
    let retentionMaxJobs = json["retention_max_jobs"] as? Int ?? Self.defaultRetentionMaxJobs
    try require(
      Self.maxRunningRange.contains(limit)
        && (restartMB == 0 || Self.autoRestartGeminiRange.contains(restartMB))
        && (retentionDays == 0 || Self.retentionDaysRange.contains(retentionDays))
        && (retentionMaxJobs == 0 || Self.retentionMaxJobsRange.contains(retentionMaxJobs))
        && ["", "low", "medium", "high"].contains(level), "config_error")
    return Self(
      chat: chat, level: level, task: task, folder: t["folder"] as? String ?? "", maxRunning: limit,
      autoRestartGeminiMB: restartMB,
      retentionDays: retentionDays,
      retentionMaxJobs: retentionMaxJobs,
      fixedHome: t["fixed_home"] as? Bool ?? false, folders: json["folders"] as? [String: String] ?? [:])
  }
  func save(_ original: Self, file: URL = WorkerPaths.config) throws {
    try require(
      Self.maxRunningRange.contains(maxRunning),
      "同时运行的会话上限需在 \(Self.maxRunningRange.lowerBound)–\(Self.maxRunningRange.upperBound) 之间。")
    try require(
      autoRestartGeminiMB == 0 || Self.autoRestartGeminiRange.contains(autoRestartGeminiMB),
      "高内存重启阈值需为 0（关闭）或 \(Self.autoRestartGeminiRange.lowerBound)–\(Self.autoRestartGeminiRange.upperBound) MB。")
    try require(
      retentionDays == 0 || Self.retentionDaysRange.contains(retentionDays),
      "历史保留天数需为 0（不限）或 \(Self.retentionDaysRange.lowerBound)–\(Self.retentionDaysRange.upperBound) 天。")
    try require(
      retentionMaxJobs == 0 || Self.retentionMaxJobsRange.contains(retentionMaxJobs),
      "历史保留条数需为 0（不限）或 \(Self.retentionMaxJobsRange.lowerBound)–\(Self.retentionMaxJobsRange.upperBound) 条。")
    guard try Self.load(file) == original else { throw Problem("配置已由其他程序更改，请重新打开设置。") }
    let old = try Data(contentsOf: file)
    var json = try JSONSerialization.jsonObject(with: old) as! [String: Any]
    var c = json["chat"] as! [String: Any]
    var t = json["task"] as! [String: Any]
    c["model"] = chat
    c["thinking"] = (level.isEmpty || chat == "auto") ? NSNull() as Any : level
    t["model"] = task
    t["fixed_home"] = fixedHome
    t["folder"] = folder.isEmpty ? NSNull() as Any : folder
    json["chat"] = c
    json["task"] = t
    json["folders"] = folders
    json["max_running"] = maxRunning
    json["auto_restart_gemini_mb"] = autoRestartGeminiMB
    json["retention_days"] = retentionDays
    json["retention_max_jobs"] = retentionMaxJobs
    let data = try JSONSerialization.data(
      withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    guard try Data(contentsOf: file) == old else { throw Problem("配置有更新，请重新打开设置。") }
    try (data + Data([10])).write(to: file, options: .atomic)
  }
}

struct ApprovalPreferences: Equatable {
  var allowAll = false
  var backgroundVisits = true
  var autoAllowDiagnostics = true
  var jevEnabled = false
  var markedScripts = true
  var jevConfigPath = ""

  init(rules: ApprovalRules?, backgroundVisits: Bool) {
    self.backgroundVisits = backgroundVisits
    if let rules {
      self.allowAll = rules.allowsEverything
      self.autoAllowDiagnostics = rules.autoAllowBuiltInDiagnostics
      self.jevEnabled = rules.jevEnabled
      self.markedScripts = rules.markedScriptsEnabled
      self.jevConfigPath = rules.jevConfigurationPath ?? ""
    }
  }

  func apply(to rules: inout ApprovalRules) {
    rules.autoAllowAllCommands = allowAll
    rules.autoAllowBuiltInDiagnostics = autoAllowDiagnostics
    rules.jevEnabled = jevEnabled
    rules.autoRunMarkedScripts = markedScripts
    let trimmed = jevConfigPath.trimmingCharacters(in: .whitespacesAndNewlines)
    rules.jevConfigurationPath = trimmed.isEmpty ? nil : trimmed
  }

  func ruleFieldsChanged(from other: Self) -> Bool {
    allowAll != other.allowAll
      || autoAllowDiagnostics != other.autoAllowDiagnostics
      || jevEnabled != other.jevEnabled
      || markedScripts != other.markedScripts
      || jevConfigPath != other.jevConfigPath
  }
}

final class MenuState: ObservableObject {
  @Published var snapshot = WorkerStatus()
  @Published var usage: UsageSnapshot?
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
  let close: () -> Void

  @State private var page = 0
  @State private var error = ""
  @State private var editing = ""
  @State private var alias = ""
  @State private var path = ""
  @State private var sheet = false
  @State private var login: Bool
  @State private var maxRunningText: String
  @State private var autoPruneEnabled: Bool
  @State private var retentionDaysText: String
  @State private var retentionMaxJobsText: String
  @State private var dbSummaryText = "读取中…"
  @State private var pruneNotice = ""
  @State private var isPruningNow = false
  @State private var integrationNotice = ""

  init(
    state: MenuState,
    saved: Preferences,
    savedRules: ApprovalRules?,
    backgroundVisits: Bool,
    onRulesChanged: @escaping () -> Void,
    onOpenAccessibility: @escaping () -> Void,
    close: @escaping () -> Void
  ) {
    self.state = state
    self.original = saved
    self.originalRules = savedRules
    let initialApproval = ApprovalPreferences(rules: savedRules, backgroundVisits: backgroundVisits)
    self.originalApproval = initialApproval
    self.onRulesChanged = onRulesChanged
    self.onOpenAccessibility = onOpenAccessibility
    self.close = close
    _config = State(initialValue: saved)
    _approval = State(initialValue: initialApproval)
    _login = State(initialValue: state.login == .enabled || state.login == .requiresApproval)
    _maxRunningText = State(initialValue: String(saved.maxRunning))
    _autoPruneEnabled = State(initialValue: saved.retentionDays > 0 || saved.retentionMaxJobs > 0)
    _retentionDaysText = State(initialValue: String(saved.retentionDays))
    _retentionMaxJobsText = State(initialValue: String(saved.retentionMaxJobs))
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 42, height: 42)
        VStack(alignment: .leading, spacing: 4) {
          Text("Gemini Worker").font(.title2.weight(.semibold))
          Text(
            state.snapshot.description
              + "  ·  \(state.snapshot.running) 项运行中，\(state.snapshot.waiting) 项排队"
          )
          .foregroundStyle(.secondary)
        }
        Spacer()
      }.padding(.horizontal, 24).padding(.vertical, 14)
      Picker("设置分类", selection: $page) {
        Text("模型与任务").tag(0)
        Text("项目文件夹").tag(1)
        Text("授权与审批").tag(2)
        Text("后台运行").tag(3)
        Text("MCP 接入").tag(4)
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
        Button("取消") { close() }.keyboardShortcut(.cancelAction)
        Button("保存") { save() }.keyboardShortcut(.defaultAction)
      }.padding(.horizontal, 22).frame(height: 60)
    }.frame(width: 640, height: 580).background(Color(nsColor: .windowBackgroundColor))
      .sheet(isPresented: $sheet) { folderEditor }
  }

  var models: some View {
    Form {
      Section("对话 · Chat") {
        Picker("默认模型", selection: $config.chat) {
          Text("自动").tag("auto")
          ForEach(Preferences.models, id: \.self) { Text("4 " + $0.capitalized).tag($0) }
        }
        Picker("思考等级", selection: $config.level) {
          Text("跟随客户端").tag("")
          Text("低").tag("low")
          Text("中").tag("medium")
          Text("高").tag("high")
        }.pickerStyle(.segmented).disabled(config.chat == "auto")
      }
      Section("任务 · Task") {
        Picker("默认模型", selection: $config.task) {
          ForEach(Preferences.models, id: \.self) { Text("4 " + $0.capitalized).tag($0) }
        }
        Toggle("固定关联用户主目录", isOn: $config.fixedHome)
        if config.fixedHome {
          LabeledContent("Gemini 关联目录", value: Preferences.homePath)
        } else {
          Picker("默认文件夹", selection: $config.folder) {
            Text("不关联").tag("")
            ForEach(config.folders.keys.sorted(), id: \.self) { Text($0).tag($0) }
            if !config.folder.isEmpty && config.folders[config.folder] == nil {
              Text(config.folder).tag(config.folder)
            }
          }
        }
      }
      Text(config.fixedHome ? "当前项目目录是工作起点，Gemini 可访问主目录下的其他项目。" : "单次派单指定的模型和文件夹优先。更改仅对新任务生效。")
        .foregroundStyle(.secondary)
    }.formStyle(.grouped).onChange(of: config.chat) { _, value in
      if value == "auto" { config.level = "" }
    }
  }

  var projects: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("文件夹别名").font(.headline)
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
          Label("用户主目录", systemImage: "house")
        }
        Button {
          edit("")
        } label: {
          Label("添加文件夹", systemImage: "plus")
        }
      }
      List {
        ForEach(config.folders.keys.sorted(), id: \.self) { key in
          HStack(spacing: 10) {
            Image(systemName: "folder.fill").font(.title2).foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 3) {
              Text(key + (!config.fixedHome && key == config.folder ? " · 默认" : "")).fontWeight(.medium)
              Text(Preferences.folderLabel(config.folders[key] ?? "")).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(config.folders[key] ?? "")
            }
            Spacer()
            Button("编辑") { edit(key) }.buttonStyle(.borderless)
            Button {
              config.folders.removeValue(forKey: key)
              if config.folder == key { config.folder = "" }
            } label: {
              Image(systemName: "minus.circle")
            }.buttonStyle(.borderless).help("移除别名，不删除文件").accessibilityLabel("移除 " + key)
          }.padding(.vertical, 5)
        }
      }.listStyle(.bordered).overlay {
        if config.folders.isEmpty { Text("添加常用项目后，就可以按别名派单。").foregroundStyle(.secondary) }
      }
      Text("首次使用请先在 Gemini 的「任务 → 文件夹」中关联目录。移除别名不会删除文件或撤销 Gemini 的权限。")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }.padding(24)
  }

  var approvals: some View {
    let rulesMissing = originalRules == nil
    let hasLog = FileManager.default.fileExists(atPath: LocalScriptRunner.logFile.path)
    let displayJevPath = approval.jevConfigPath.isEmpty
      ? (JevReview.configurationURL(at: nil).path as NSString).abbreviatingWithTildeInPath + "（默认）"
      : (approval.jevConfigPath as NSString).abbreviatingWithTildeInPath
    return Form {
      if rulesMissing {
        Section {
          Text("当前无法读取 rules.json，自动放行已暂停。请点下方「编辑 rules.json…」修复后重新打开设置。")
            .foregroundStyle(.red)
        }
      }
      Section("自动放行") {
        Toggle("全部自动允许（不弹窗）", isOn: $approval.allowAll)
          .disabled(rulesMissing)
        Text("打开后识别到的审批和 # gemini-worker:run（兼容 # gemini-ax:run）本机脚本一律自动允许；仅命中 reviewCommands 的命令仍弹窗人工确认。")
          .font(.callout).foregroundStyle(.secondary)
        Toggle("巡检后台会话（临时切换）", isOn: $approval.backgroundVisits)
        Text("全部自动允许开启时，轮询侧栏中需要注意的会话，处理命令卡片后切回原对话。")
          .font(.callout).foregroundStyle(.secondary)
        Toggle("自动允许内置诊断命令", isOn: $approval.autoAllowDiagnostics)
          .disabled(rulesMissing)
        Toggle("自动接管 # gemini-worker:run 脚本", isOn: $approval.markedScripts)
          .disabled(rulesMissing)
      }
      Section("Jev 审核") {
        Toggle("未命中规则时由 Jev 审核", isOn: $approval.jevEnabled)
          .disabled(rulesMissing)
        LabeledContent("Jev 配置文件") {
          HStack(spacing: 8) {
            Text(displayJevPath)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
              .help(displayJevPath)
            Button("选择…") { chooseJevConfig() }
              .disabled(rulesMissing)
            if !approval.jevConfigPath.isEmpty {
              Button("恢复默认") { approval.jevConfigPath = "" }
                .disabled(rulesMissing)
            }
          }
        }
      }
      Section("规则文件与日志") {
        if let rules = originalRules {
          LabeledContent("规则摘要") {
            Text("已记住 \(rules.allowedCommands.count) 条命令 · \(rules.trustedADBHosts.count) 台 ADB 主机 · \(rules.reviewCommands.count) 条强制审核")
              .foregroundStyle(.secondary)
          }
        }
        HStack(spacing: 12) {
          Button("编辑 rules.json…") { openRulesFile() }
          Button("查看上次本机脚本日志…") { openLastScriptLog() }
            .disabled(!hasLog)
            .help(hasLog ? LocalScriptRunner.logFile.path : "暂无本机脚本执行日志")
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
    panel.prompt = "选择项目"
    if panel.runModal() == .OK, let url = panel.url {
      let folder = url.resolvingSymlinksInPath()
      path = (folder.path as NSString).abbreviatingWithTildeInPath
      if alias.isEmpty { alias = folder.lastPathComponent }
    }
  }
  private func chooseJevConfig() {
    let picker = NSOpenPanel()
    picker.message = "请选择含 TYPESAFE_API_KEY 的 .env 文件"
    picker.showsHiddenFiles = true
    guard picker.runModal() == .OK, let chosen = picker.url else { return }
    guard JevReview.apiKey(in: chosen) != nil else {
      error = "所选文件没有可读取的 TYPESAFE_API_KEY。"
      return
    }
    error = ""
    approval.jevConfigPath = chosen.path
  }
  private func openRulesFile() {
    if !NSWorkspace.shared.open(ApprovalRules.file) {
      error = "无法打开 rules.json，请检查 " + ApprovalRules.file.path
    }
  }
  private func openLastScriptLog() {
    if FileManager.default.fileExists(atPath: LocalScriptRunner.logFile.path) {
      if !NSWorkspace.shared.open(LocalScriptRunner.logFile) {
        error = "无法打开本机脚本日志。"
      }
    } else {
      error = "暂无本机脚本执行日志。"
    }
  }

  var folderEditor: some View {
    let key = alias.trimmingCharacters(in: .whitespacesAndNewlines)
    let issue = config.folderIssue(path, alias: key, editing: editing)
    return VStack(alignment: .leading, spacing: 15) {
      Text("项目文件夹").font(.headline)
      LabeledContent("别名") {
        TextField("文件夹别名", text: $alias).labelsHidden().textFieldStyle(.roundedBorder)
      }
      HStack {
        Text(Preferences.folderLabel(path)).truncationMode(.middle).lineLimit(1).help(
          Preferences.folderLabel(path))
        Spacer()
        Button("更改…") { choose() }
      }
      if let issue {
        Text(issue).foregroundStyle(.red)
      } else if path == "~" || path == Preferences.homePath {
        Text("保存只添加别名。使用此别名派单时，Gemini 将关联整个主目录。")
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Spacer()
        Button("取消") { sheet = false }.keyboardShortcut(.cancelAction)
        Button("确定") {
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
      Section("菜单栏") {
        Toggle("登录 Mac 时自动启动", isOn: $login)
        if state.login == .requiresApproval {
          Button("在系统设置中允许登录项…") { SMAppService.openSystemSettingsLoginItems() }
        }
        LabeledContent("当前状态", value: state.snapshot.description)
        LabeledContent("辅助功能权限") {
          HStack(spacing: 8) {
            Text(state.accessibilityTrusted ? "已授权" : "未授权")
              .foregroundStyle(state.accessibilityTrusted ? Color.secondary : Color.red)
            if !state.accessibilityTrusted {
              Button("打开系统设置…") { onOpenAccessibility() }
            }
          }
        }
      }
      Section("调度") {
        LabeledContent("同时运行的会话上限") {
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
            Text("1–50")
              .foregroundStyle(.secondary)
              .font(.caption)
          }
        }
        LabeledContent("额度自动采样", value: "运行中每 1 分钟 · 空闲每 30 分钟")
        Toggle(
          "空闲时自动重启高内存 Gemini",
          isOn: Binding(
            get: { config.autoRestartGeminiMB > 0 },
            set: { enabled in
              config.autoRestartGeminiMB = enabled ? Preferences.defaultAutoRestartGeminiMB : 0
            }
          )
        )
        if config.autoRestartGeminiMB > 0 {
          Picker("内存阈值", selection: $config.autoRestartGeminiMB) {
            ForEach(
              Array(Set(Preferences.autoRestartPresetsMB + [config.autoRestartGeminiMB])).sorted(),
              id: \.self
            ) { mb in
              Text(mb % 1024 == 0 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
            }
          }
        }
        Text("默认并发 5（可调 1–50）；独立项目并行，同项目或父子项目排队。空闲自动重启仅在队列为空、无草稿且 Gemini 不在最前台时触发（冷却 30 分钟），重启后自动重连且不影响云端对话。")
          .foregroundStyle(.secondary)
      }
      Section("历史记录与数据库") {
        Toggle(
          "空闲时自动清理历史任务",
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
          LabeledContent("保留天数") {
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
              Text("天（0 不限）")
                .foregroundStyle(.secondary)
                .font(.caption)
            }
          }
          LabeledContent("最多保留条数") {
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
              Text("条（0 不限）")
                .foregroundStyle(.secondary)
                .font(.caption)
            }
          }
        }
        LabeledContent("当前队列库") {
          HStack(spacing: 8) {
            Text(dbSummaryText)
              .foregroundStyle(.secondary)
              .monospacedDigit()
            Button(isPruningNow ? "清理中…" : "立即清理") { runManualPruneNow() }
              .disabled(isPruningNow)
          }
        }
        if !pruneNotice.isEmpty {
          Text(pruneNotice)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Text("默认保留 30 天内且最多 1000 条已结束任务（done / error / canceled），每 6 小时在队列空闲时自动清理。进行中与 unconfirmed 记录不会被自动删除；SQLite 已启用 WAL 并发模式。")
          .foregroundStyle(.secondary)
      }
      Section("配置文件") {
        LabeledContent("Worker 配置") {
          Text((WorkerPaths.config.path as NSString).abbreviatingWithTildeInPath)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(WorkerPaths.config.path)
        }
      }
      Text("关闭窗口后 Worker 继续运行。菜单栏仅保留状态、暂停派单和待审命令处理。").foregroundStyle(.secondary)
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
    integrationNotice = "已复制：\(label)"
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
      Section("原生单 App MCP 服务（零 Python 依赖）") {
        LabeledContent("Server 名称", value: "gemini_worker")
        LabeledContent("启动命令") {
          HStack(spacing: 8) {
            Text("\"\(exe)\" mcp")
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
              .help("\"\(exe)\" mcp")
            Button("复制") { copyToPasteboard("\"\(exe)\" mcp", label: "MCP 启动命令") }
          }
        }
      }
      Section("一键复制客户端接入配置") {
        LabeledContent("Codex CLI") {
          Button("复制接入命令") { copyToPasteboard(codexCmd, label: "Codex 接入命令") }
        }
        LabeledContent("Antigravity (AGY)") {
          Button("复制接入命令") { copyToPasteboard(agyCmd, label: "AGY 接入命令") }
        }
        LabeledContent("Claude Code") {
          Button("复制接入命令") { copyToPasteboard(claudeCmd, label: "Claude Code 接入命令") }
        }
        LabeledContent("Cursor / Windsurf / 通用 JSON") {
          Button("复制 JSON 配置") { copyToPasteboard(genericJSON, label: "通用 MCP JSON 配置") }
        }
      }
      Section("共享 Skill 与终端快捷命令") {
        LabeledContent("共享 Skill (SKILL.md)") {
          Button("同步到本机客户端") {
            do {
              let synced = try WorkerClient.syncSharedSkill()
              if synced.isEmpty {
                integrationNotice = "未检测到本机 AGY / Codex / Claude / DSH 配置目录。"
              } else {
                integrationNotice = "已同步 SKILL.md 到 \(synced.count) 个客户端目录。"
              }
            } catch let e as Problem {
              integrationNotice = "同步失败：\(e.message)"
            } catch {
              integrationNotice = "同步失败：\(error.localizedDescription)"
            }
          }
        }
        LabeledContent("CLI 软链 (~/.local/bin/gemini-worker)") {
          Button("安装 / 更新") {
            do {
              let path = try WorkerClient.installCLISymlink()
              integrationNotice = "已安装软链：\(path)"
            } catch {
              integrationNotice = "安装失败：\(error.localizedDescription)"
            }
          }
        }
        if !integrationNotice.isEmpty {
          Text(integrationNotice)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
      Text("窗口提醒：官方 Gemini 主窗口可放在后台或非焦点状态，但必须保持完整展开在桌面（不可最小化、不可 ⌘H 隐藏、不可切为迷你悬浮框、不可收起左侧边栏）。")
        .foregroundStyle(.secondary)
    }.formStyle(.grouped)
  }

  private func stepMaxRunning(by delta: Int) {
    let base = Int(maxRunningText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? config.maxRunning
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
        "历史保留天数需为 0（不限）或 \(Preferences.retentionDaysRange.lowerBound)–\(Preferences.retentionDaysRange.upperBound) 之间的整数。")
    }
    guard let parsedMax = Int(trimmedMax),
      parsedMax == 0 || Preferences.retentionMaxJobsRange.contains(parsedMax)
    else {
      throw Problem(
        "历史保留条数需为 0（不限）或 \(Preferences.retentionMaxJobsRange.lowerBound)–\(Preferences.retentionMaxJobsRange.upperBound) 之间的整数。")
    }
    guard parsedDays > 0 || parsedMax > 0 else {
      throw Problem("保留天数与最多保留条数不能同时为 0；如需关闭请关闭上方自动清理开关。")
    }
    return (parsedDays, parsedMax)
  }

  private func refreshDBSummary() {
    DispatchQueue.global(qos: .utility).async {
      let client = WorkerClient(dataDir: WorkerPaths.data, configURL: WorkerPaths.config, allowLaunch: false)
      let text: String
      if let stats = try? client.history(limit: 1, state: nil, statsOnly: true) {
        let total = (stats["total_jobs"] as? Int) ?? 0
        let bytes = (stats["db_size_bytes"] as? Int64) ?? Int64((stats["db_size_bytes"] as? Int) ?? 0)
        let sizeStr = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let mode = ((stats["journal_mode"] as? String) ?? "unknown").uppercased()
        text = "\(total) 条记录 · \(sizeStr) · \(mode)"
      } else {
        text = "暂无队列数据库"
      }
      DispatchQueue.main.async {
        dbSummaryText = text
      }
    }
  }

  private func runManualPruneNow() {
    guard autoPruneEnabled else {
      pruneNotice = "当前已关闭自动清理；请先开启并设置保留天数/条数，或使用 gemini-worker prune 命令。"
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
    DispatchQueue.global(qos: .userInitiated).async {
      let client = WorkerClient(dataDir: WorkerPaths.data, configURL: WorkerPaths.config, allowLaunch: false)
      do {
        let res = try client.prune(
          days: parsed.days, keep: parsed.maxJobs, dryRun: false, vacuum: true)
        let delJobs = (res["deleted_jobs"] as? Int) ?? 0
        let delMaint = (res["deleted_maintenance"] as? Int) ?? 0
        let delRec = (res["deleted_recovery"] as? Int) ?? 0
        let rem = (res["remaining_jobs"] as? Int) ?? 0
        let afterBytes =
          (res["db_size_after_bytes"] as? Int64) ?? Int64((res["db_size_after_bytes"] as? Int) ?? 0)
        let sizeStr = ByteCountFormatter.string(fromByteCount: afterBytes, countStyle: .file)
        let notice: String
        if delJobs + delMaint + delRec == 0 {
          notice = "暂无过期记录（当前 \(rem) 条，\(sizeStr)）。"
        } else {
          notice =
            "已清理 \(delJobs) 条历史任务（维护 \(delMaint) · 恢复 \(delRec)），剩余 \(rem) 条（\(sizeStr)）。"
        }
        DispatchQueue.main.async {
          isPruningNow = false
          pruneNotice = notice
          refreshDBSummary()
        }
      } catch let e as Problem {
        DispatchQueue.main.async {
          isPruningNow = false
          error = "清理失败：\(e.message)"
        }
      } catch {
        DispatchQueue.main.async {
          isPruningNow = false
          self.error = "清理失败：\(error.localizedDescription)"
        }
      }
    }
  }

  private func save() {
    do {
      let trimmedLimit = maxRunningText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let parsedLimit = Int(trimmedLimit), Preferences.maxRunningRange.contains(parsedLimit) else {
        throw Problem(
          "同时运行的会话上限需为 \(Preferences.maxRunningRange.lowerBound)–\(Preferences.maxRunningRange.upperBound) 之间的整数。")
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
          throw Problem("授权规则已由其他程序更改，请重新打开设置。")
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
