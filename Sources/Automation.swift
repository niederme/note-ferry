import Foundation
import Security

/// Automation (S33 to S38): the permissions each paired app has, pairing, and the gate every
/// agent request passes through. The MCP tools themselves are in AutomationMCP.swift.

/// What a client may do with one capability.
enum AutomationLevel: String, Codable, CaseIterable {
    /// Refused at once, with no prompt.
    case off
    /// Note Ferry asks every time.
    case ask
    case allowed

    var title: String {
        switch self {
        case .off: "Off"
        case .ask: "Ask Every Time"
        case .allowed: "Allowed"
        }
    }
}

enum AutomationCapability: String, Codable, CaseIterable {
    case readSummaries
    /// Source text, context and interview questions and answers.
    case readSource
    /// A Format only note's body is its source, so it is private like a source.
    case readFormatBodies
    case create
    case edit
    case move
    case export
    case summarizeCodex
    case summarizeOpenAI
    case summarizeClaude

    var title: String {
        switch self {
        case .readSummaries: "Read titles and summaries"
        case .readSource: "Read source text, context and questions"
        case .readFormatBodies: "Read Format only notes"
        case .create: "Create notes"
        case .edit: "Edit notes"
        case .move: "Move notes between folders"
        case .export: "Export to Apple Notes"
        case .summarizeCodex: "Summarize with Codex"
        case .summarizeOpenAI: "Summarize with OpenAI (API key)"
        case .summarizeClaude: "Summarize with Claude (API key)"
        }
    }

    /// Titles, summaries and creating start Allowed. Private text and risky actions start Off.
    /// Each cloud provider asks every time until it's allowed for that client.
    var defaultLevel: AutomationLevel {
        switch self {
        case .readSummaries, .create: .allowed
        case .readSource, .readFormatBodies, .edit, .move, .export: .off
        case .summarizeCodex, .summarizeOpenAI, .summarizeClaude: .ask
        }
    }

    /// Exports always need the person to confirm, even when allowed (S38).
    var alwaysConfirms: Bool { self == .export }

    /// The control for summarizing with a provider. Apple Intelligence runs on this Mac and
    /// sends nothing anywhere, so it needs no provider control.
    static func summarizing(with provider: SummaryProvider) -> AutomationCapability? {
        switch provider {
        case .apple: nil
        case .codex: .summarizeCodex
        case .claude: .summarizeClaude
        case .openAI: .summarizeOpenAI
        }
    }
}

/// A paired app. Its name is what it reported when it paired: shown, never trusted.
struct AutomationClient: Codable, Equatable {
    var id: UUID
    var reportedName: String
    var approvedAt: Date
    var levels: [String: AutomationLevel] = [:]
    /// nil means every folder. Otherwise only notes in these folders (notes in no folder are hidden).
    var folderIDs: [UUID]?

    func level(_ capability: AutomationCapability) -> AutomationLevel {
        levels[capability.rawValue] ?? capability.defaultLevel
    }

    mutating func setLevel(_ level: AutomationLevel, for capability: AutomationCapability) {
        levels[capability.rawValue] = level
    }

    func canSee(folder: UUID?) -> Bool {
        guard let folderIDs else { return true }
        return folder.map(folderIDs.contains) ?? false
    }
}

/// One pairing code at a time. It lasts 10 minutes and works once; five wrong tries lock
/// pairing for 15 minutes.
struct AutomationPairing {
    static let lifetime: TimeInterval = 10 * 60
    static let lockout: TimeInterval = 15 * 60
    static let maxFailures = 5
    private static let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")

    private(set) var code: String?
    private(set) var expiresAt: Date?
    private(set) var failures = 0
    private(set) var lockedUntil: Date?

    enum Outcome: Equatable { case paired, wrong, expired, locked }

    func isLocked(now: Date) -> Bool { lockedUntil.map { now < $0 } ?? false }

    /// A new code, replacing any earlier one. Nil while pairing is locked.
    mutating func start(now: Date = Date()) -> String? {
        guard !isLocked(now: now) else { return nil }
        if lockedUntil != nil { lockedUntil = nil; failures = 0 }
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let letters = bytes.map { Self.alphabet[Int($0) % Self.alphabet.count] }
        let code = String(letters[0..<4]) + "-" + String(letters[4..<8])
        self.code = code
        expiresAt = now.addingTimeInterval(Self.lifetime)
        return code
    }

    mutating func cancel() { code = nil; expiresAt = nil }

    mutating func redeem(_ attempt: String, now: Date = Date()) -> Outcome {
        if isLocked(now: now) { return .locked }
        guard let code, let expiresAt else { return fail(now) }
        guard now < expiresAt else { cancel(); return .expired }
        guard Self.normalized(attempt) == Self.normalized(code) else { return fail(now) }
        cancel()
        failures = 0
        return .paired
    }

    private mutating func fail(_ now: Date) -> Outcome {
        failures += 1
        if failures >= Self.maxFailures {
            lockedUntil = now.addingTimeInterval(Self.lockout)
            cancel()
            return .locked
        }
        return .wrong
    }

    static func normalized(_ code: String) -> String {
        code.uppercased().filter { $0.isLetter || $0.isNumber }
    }
}

/// Where client tokens live. The app keeps them in the Keychain; tests keep them in memory.
protocol AutomationTokenStore: AnyObject {
    func token(for clientID: UUID) -> String?
    func setToken(_ token: String, for clientID: UUID) throws
    func removeToken(for clientID: UUID)
}

final class MemoryTokenStore: AutomationTokenStore {
    private var tokens: [UUID: String] = [:]
    func token(for clientID: UUID) -> String? { tokens[clientID] }
    func setToken(_ token: String, for clientID: UUID) throws { tokens[clientID] = token }
    func removeToken(for clientID: UUID) { tokens[clientID] = nil }
}

final class KeychainTokenStore: AutomationTokenStore {
    private let service: String
    init(bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "me.nieder.summary-notes") {
        service = "\(bundleIdentifier).automation-token"
    }
    private func query(_ clientID: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: clientID.uuidString]
    }
    func token(for clientID: UUID) -> String? {
        var query = query(clientID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    func setToken(_ token: String, for clientID: UUID) throws {
        removeToken(for: clientID)
        var item = query(clientID)
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw AppError.message("The app’s automation token couldn’t be saved to the Keychain. Try pairing again.")
        }
    }
    func removeToken(for clientID: UUID) { SecItemDelete(query(clientID) as CFDictionary) }
}

/// The automation switch, the paired clients and the pairing code. Settings for this Mac only:
/// none of it syncs.
final class AutomationSettings {
    static let shared = AutomationSettings()
    private let defaults: UserDefaults
    let tokens: AutomationTokenStore
    var pairing = AutomationPairing()
    /// Clients, the switch or pairing changed.
    var onChange: (() -> Void)?

    init(defaults: UserDefaults = .standard, tokens: AutomationTokenStore = KeychainTokenStore()) {
        self.defaults = defaults
        self.tokens = tokens
    }

    /// Allow other apps to use Note Ferry. Off by default (S33).
    var isEnabled: Bool {
        get { defaults.bool(forKey: "automationEnabled") }
        set { defaults.set(newValue, forKey: "automationEnabled"); if !newValue { pairing.cancel() }; onChange?() }
    }

    var clients: [AutomationClient] {
        get {
            guard let data = defaults.data(forKey: "automationClients") else { return [] }
            return (try? JSONDecoder().decode([AutomationClient].self, from: data)) ?? []
        }
        set {
            defaults.set(try? JSONEncoder().encode(newValue), forKey: "automationClients")
            onChange?()
        }
    }

    func client(_ id: UUID) -> AutomationClient? { clients.first { $0.id == id } }

    func update(_ client: AutomationClient) {
        var all = clients
        guard let index = all.firstIndex(where: { $0.id == client.id }) else { return }
        all[index] = client
        clients = all
    }

    /// Takes effect at once: the client's next request is refused.
    func remove(_ id: UUID) {
        clients.removeAll { $0.id == id }
        tokens.removeToken(for: id)
    }

    enum PairResult: Equatable {
        case paired(clientID: UUID, token: String)
        case refused(String)
    }

    /// Redeems a pairing code for a new client with its own token.
    func pair(code: String, reportedName: String, now: Date = Date()) -> PairResult {
        guard isEnabled else { return .refused(AutomationMessage.disabled) }
        switch pairing.redeem(code, now: now) {
        case .paired: break
        case .wrong: onChange?(); return .refused("That pairing code isn’t right. Check the code shown in Note Ferry’s Automation settings.")
        case .expired: onChange?(); return .refused("That pairing code expired. Choose Pair an App in Note Ferry’s Automation settings for a new one.")
        case .locked: onChange?(); return .refused("Pairing is locked for 15 minutes after five wrong codes.")
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = Data(bytes).base64EncodedString()
        let name = String(reportedName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        let client = AutomationClient(id: UUID(), reportedName: name.isEmpty ? "Unnamed app" : name, approvedAt: now)
        do { try tokens.setToken(token, for: client.id) } catch { return .refused(error.localizedDescription) }
        clients = clients + [client]
        return .paired(clientID: client.id, token: token)
    }

    /// The client a token belongs to, or nil. Compared in constant time.
    func authenticate(clientID: UUID, token: String) -> AutomationClient? {
        guard isEnabled, let client = client(clientID), let saved = tokens.token(for: clientID) else { return nil }
        let a = Array(saved.utf8), b = Array(token.utf8)
        guard a.count == b.count else { return nil }
        var difference: UInt8 = 0
        for i in a.indices { difference |= a[i] ^ b[i] }
        return difference == 0 ? client : nil
    }
}

enum AutomationMessage {
    static let disabled = "Automation is off. Turn on Allow other apps to use Note Ferry in Note Ferry’s Automation settings."
    static let removed = "This app was removed from Note Ferry’s Automation settings. Pair it again to use it."
}

/// One request, as the approval sheet describes it.
struct AutomationRequest: Equatable {
    var capability: AutomationCapability
    /// What the agent asks to do, such as “edit “Weekly sync”.”
    var action: String
    /// The folders it touches, by name.
    var folders: [String]
}

enum AutomationAnswer { case allowOnce, alwaysAllow, deny }

/// Decides each request from the client's level, asking the person when needed.
struct AutomationGate {
    let settings: AutomationSettings
    let ask: (AutomationClient, AutomationRequest) -> AutomationAnswer

    /// Throws when the request is refused. Always Allow saves the level for this client.
    func check(_ clientID: UUID, _ request: AutomationRequest) throws {
        guard settings.isEnabled else { throw AutomationError.refused(AutomationMessage.disabled) }
        guard var client = settings.client(clientID) else { throw AutomationError.refused(AutomationMessage.removed) }
        let level = client.level(request.capability)
        switch level {
        case .off:
            throw AutomationError.refused("\(request.capability.title) is off for this app in Note Ferry’s Automation settings.")
        case .allowed where !request.capability.alwaysConfirms:
            return
        case .allowed, .ask:
            switch ask(client, request) {
            case .allowOnce: return
            case .alwaysAllow:
                if level == .ask && !request.capability.alwaysConfirms {
                    client.setLevel(.allowed, for: request.capability)
                    settings.update(client)
                }
            case .deny: throw AutomationError.refused("The person using Note Ferry didn’t allow this.")
            }
        }
    }

    /// Whether the client may read this without asking. Lists and searches never prompt: text
    /// set to Ask Every Time stays out of them.
    func allowsQuietly(_ clientID: UUID, _ capability: AutomationCapability) -> Bool {
        settings.isEnabled && settings.client(clientID)?.level(capability) == .allowed
    }
}

enum AutomationError: LocalizedError, Equatable {
    case refused(String)
    case invalid(String)
    case stale(current: UUID?)

    var errorDescription: String? {
        switch self {
        case .refused(let message), .invalid(let message): message
        case .stale(let current): "This note changed since you read it, so nothing was changed. Its current revision is \(current?.uuidString ?? "none"). Read it again, then retry with that revision."
        }
    }
}
