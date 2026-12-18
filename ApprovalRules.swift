import Foundation

struct ApprovalRules: Codable, Equatable {
    var version = 1
    var autoAllowBuiltInDiagnostics = true
    var autoAllowAllCommands: Bool?
    var allowedDiagnostics = readOnlyCommands
    var allowedCommands: [String] = []
    var trustedADBHosts: [String] = []
    var adbSDKRoots = defaultADBSDKRoots.sorted()
    var reviewCommands: [String] = []
    var approvalHistory: [String]?
    var jevEnabled = false
    var jevConfigurationPath: String?
    var jevThreshold: Double?
    var jevInstructions: String?
    var autoRunMarkedScripts: Bool?

    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Gemini AX/rules.json")
    private static let migrationKey = "hasCreatedApprovalRules"

    var builtIns: Set<String> {
        autoAllowBuiltInDiagnostics ? defaultReadOnlyCommands.intersection(allowedDiagnostics) : []
    }

    var sdkRoots: Set<String> { Set(adbSDKRoots.filter(Self.isSDKRoot)) }

    var effectiveJevThreshold: Double {
        guard let jevThreshold, jevThreshold.isFinite else { return JevReview.defaultThreshold }
        return min(max(jevThreshold, 0.5), 1.0)
    }

    var markedScriptsEnabled: Bool {
        autoRunMarkedScripts ?? true
    }

    var allowAllCommandsEnabled: Bool {
        autoAllowAllCommands ?? false
    }

    func requiresReview(_ command: String) -> Bool {
        guard !reviewCommands.isEmpty else { return false }
        if requiresReviewOfPart(command) ||
            diagnosticCommandParts(command).contains(where: reviewCommands.contains) { return true }
        return approvalCommandParts(command, sdkRoots: sdkRoots).contains(where: requiresReviewOfPart)
    }

    private func requiresReviewOfPart(_ command: String) -> Bool {
        if reviewCommands.contains(command) { return true }
        if let listing = adbDeviceListCommand(command, sdkRoots: sdkRoots) {
            return reviewCommands.contains(listing)
        }
        return adbConnection(command, sdkRoots: sdkRoots)?.commands.contains(where: reviewCommands.contains) == true
    }

    func allows(_ command: String) -> Bool {
        guard !requiresReview(command) else { return false }
        if allowAllCommandsEnabled { return true }
        let builtIns = self.builtIns
        let remembered = Set(allowedCommands)
        let hosts = Set(trustedADBHosts)
        let roots = sdkRoots
        func allowsPart(_ part: String) -> Bool {
            return allowsReadOnlyCommand(part, allowed: builtIns) ||
                isRememberedCommand(part, remembered: remembered, builtIns: builtIns) ||
                isTrustedADBConnection(part, hosts: hosts, sdkRoots: roots)
        }
        if allowsPart(command) { return true }
        let parts = approvalCommandParts(command, sdkRoots: roots)
        return parts.count > 1 && parts.allSatisfy(allowsPart)
    }

    func shouldReviewWithJev(_ command: String) -> Bool {
        jevEnabled && !requiresReview(command) && !allows(command)
    }

    mutating func recordManualApproval(_ command: String, remember: Bool) {
        if approvalHistory == nil { approvalHistory = [] }
        approvalHistory?.append(command)
        guard remember, !requiresReview(command) else { return }
        if let host = adbConnectionHost(command, sdkRoots: sdkRoots) {
            trustedADBHosts = Set(trustedADBHosts).union([host]).sorted()
        } else if let parts = rememberableParts(in: command) {
            allowedCommands = Set(allowedCommands).union(parts).sorted()
        }
    }

    func rememberableParts(in command: String) -> [String]? {
        guard !requiresReview(command) else { return nil }
        let hosts = Set(trustedADBHosts)
        let roots = sdkRoots
        var commands: [String] = []
        for part in approvalCommandParts(command, sdkRoots: roots) {
            if isTrustedADBConnection(part, hosts: hosts, sdkRoots: roots) { continue }
            guard let supported = rememberableCommandParts(part) else { return nil }
            commands.append(contentsOf: supported)
        }
        return commands.isEmpty ? nil : commands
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

        var rules = Self()
        if let previous = preferences.object(forKey: "autoAllowBuiltInDiagnostics") as? Bool {
            rules.autoAllowBuiltInDiagnostics = previous
        }
        rules.allowedCommands = (preferences.stringArray(forKey: "approvedCommands") ?? [])
            .filter(canRememberCommand).sorted()
        rules.trustedADBHosts = (preferences.stringArray(forKey: "trustedADBHosts") ?? []).sorted()
        rules.jevEnabled = preferences.bool(forKey: "jevDiagnosticReview")
        rules.jevConfigurationPath = preferences.string(forKey: "jevConfigurationPath")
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

    private static func isSDKRoot(_ path: String) -> Bool {
        path.range(of: #"\A[A-Za-z0-9_. -]+(?:/[A-Za-z0-9_. -]+)*\z"#, options: .regularExpression) != nil &&
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }
}
