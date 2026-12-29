import Foundation

struct ApprovalRules: Codable, Equatable {
    var version = 1
    var autoAllowAllCommands: Bool?
    var autoRunMarkedScripts: Bool?
    var autoApproveMarkedScripts: Bool?

    // Legacy Codable-compatibility fields retained so existing rules.json files decode and round-trip cleanly.
    // None of these perform secondary validation on Gemini inline approval cards.
    var autoAllowBuiltInDiagnostics: Bool?
    var allowedDiagnostics: [String]?
    var allowedCommands: [String]?
    var trustedADBHosts: [String]?
    var adbSDKRoots: [String]?
    var reviewCommands: [String]?
    var approvalHistory: [String]?
    var jevEnabled: Bool?
    var jevConfigurationPath: String?
    var jevThreshold: Double?
    var jevInstructions: String?

    static var file: URL {
        WorkerPaths.data.appendingPathComponent("rules.json")
    }
    private static let migrationKey = "hasCreatedApprovalRules"

    /// Disabled by default for open-source safety (explicit opt-in required to intercept `# gemini-worker:run` blocks).
    var markedScriptsEnabled: Bool {
        autoRunMarkedScripts ?? false
    }

    /// Even when `autoAllowAllCommands` is enabled, marked local scripts still require manual confirmation
    /// unless the user explicitly opts into `autoApproveMarkedScripts`.
    var autoApprovesMarkedScripts: Bool {
        markedScriptsEnabled && (autoApproveMarkedScripts ?? false)
    }

    /// Binary user-owned policy for Gemini inline cards:
    /// - `true`: pass-through auto-allow all matched Gemini inline cards & in-app MCP connect sheets (zero secondary content checks).
    /// - `false`: zero automatic clicks and zero secondary Worker review popups; approvals happen directly in Gemini.app.
    var allowsEverything: Bool {
        autoAllowAllCommands ?? false
    }

    /// Returns true when Gemini inline command/permission/extension cards should pass straight through without secondary validation.
    func autoApprovesGeminiCard() -> Bool {
        allowsEverything
    }

    /// Only locally owned (`owner_key_id == "local"`) sessions may ever trigger `# gemini-worker:run` local script execution.
    static func isLocalOwner(_ ownerKeyID: String?) -> Bool {
        let normalized = ownerKeyID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "local"
        return normalized.isEmpty || normalized == "local"
    }

    /// Unified check kept for readability:
    /// - Gemini cards (`isLocalScript == false`) strictly follow `autoAllowAllCommands` with zero secondary content checks.
    /// - Opt-in local marked scripts (`isLocalScript == true`) require `isLocalOwner(ownerKeyID)` AND
    ///   `autoAllowAllCommands && markedScriptsEnabled && autoApproveMarkedScripts`.
    func autoApprovesUnderYolo(
        _ command: String = "",
        isLocalScript: Bool = false,
        ownerKeyID: String = "local"
    ) -> Bool {
        if isLocalScript {
            guard Self.isLocalOwner(ownerKeyID) else { return false }
            return allowsEverything && autoApprovesMarkedScripts
        }
        return autoApprovesGeminiCard()
    }

    static func load(from file: URL = file) throws -> Self {
        let rules = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        guard rules.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
        return rules
    }

    static func loadOrMigrate() throws -> Self {
        let preferences = UserDefaults.standard
        if FileManager.default.fileExists(atPath: file.path) {
            let existing = try load()
            preferences.set(true, forKey: migrationKey)
            return existing
        }
        if preferences.bool(forKey: migrationKey) { throw CocoaError(.fileNoSuchFile) }

        let rules = Self()
        try rules.save()
        preferences.set(true, forKey: migrationKey)
        return rules
    }

    func save(to file: URL = file) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
