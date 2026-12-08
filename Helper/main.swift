import Foundation
import Security

// note-ferry-mcp: the MCP server an agent launches (Note Ferry.app/Contents/Helpers/note-ferry-mcp).
// It speaks MCP over standard input and output and forwards every message to the running app,
// launching it if needed. It never opens the library itself, so the app stays the only writer.
//
// Setup: in the agent's MCP config, run this file with NOTE_FERRY_PAIRING_CODE set to the code
// Note Ferry shows in Automation settings. The first connection redeems the code for this
// client's own token, which is kept in the Keychain from then on.

setvbuf(stdout, nil, _IOFBF, 0)
let environment = ProcessInfo.processInfo.environment
let pairingCode = environment["NOTE_FERRY_PAIRING_CODE"].map { $0.uppercased().filter { $0.isLetter || $0.isNumber } } ?? ""

/// This client's id and token, in the Keychain under its pairing code. NOTE_FERRY_MCP_EPHEMERAL
/// keeps them in memory instead, for tests.
enum Credentials {
    static let service = "me.nieder.note-ferry.mcp-helper"
    static var memory: String?
    static var ephemeral: Bool { environment["NOTE_FERRY_MCP_EPHEMERAL"] == "1" }
    static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: pairingCode]
    }
    static func load() -> (client: String, token: String)? {
        var value = memory
        if !ephemeral {
            var query = query
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data { value = String(data: data, encoding: .utf8) }
        }
        guard let parts = value?.split(separator: " ", maxSplits: 1), parts.count == 2 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }
    static func save(client: String, token: String) {
        let value = "\(client) \(token)"
        if ephemeral { memory = value; return }
        remove()
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        SecItemAdd(item as CFDictionary, nil)
    }
    static func remove() {
        memory = nil
        if !ephemeral { SecItemDelete(query as CFDictionary) }
    }
}

func json(_ data: Data) -> [String: Any]? { try? JSONSerialization.jsonObject(with: data) as? [String: Any] }
func encode(_ object: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8) }

/// The app bundle this helper is inside, if any.
func appBundle() -> URL? {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return app.pathExtension == "app" ? app : nil
}

/// The app this helper may hand credentials to: the app it's inside. With a test socket,
/// NOTE_FERRY_SERVER_CODE names the code that must be listening instead.
let serverCode: URL? = {
    if environment["NOTE_FERRY_AUTOMATION_SOCKET"] != nil { return environment["NOTE_FERRY_SERVER_CODE"].map { URL(fileURLWithPath: $0) } }
    return appBundle()
}()
let socketPath = appBundle().map { AutomationWire.socketPath(for: $0) } ?? environment["NOTE_FERRY_AUTOMATION_SOCKET"] ?? ""

enum Failure: Error { case message(String) }

/// Connects to the app, launching it first if it isn't listening. Nothing is sent until the
/// listener proves it is that app.
func connect() throws -> AutomationLineChannel? {
    guard let serverCode, !socketPath.isEmpty else {
        throw Failure.message("Run note-ferry-mcp from inside Note Ferry.app (Contents/Helpers), as Note Ferry’s Automation settings show.")
    }
    func attempt() throws -> AutomationLineChannel? {
        guard let fd = AutomationWire.connect(to: socketPath) else { return nil }
        guard AutomationWire.peerIsThisUser(fd), AutomationWire.peerIsCode(at: serverCode, fd: fd) else {
            close(fd)
            throw Failure.message("Something other than Note Ferry answered on its automation connection, so nothing was sent. Quit and reopen Note Ferry, then try again.")
        }
        return AutomationLineChannel(fd: fd)
    }
    if let channel = try attempt() { return channel }
    guard environment["NOTE_FERRY_AUTOMATION_SOCKET"] == nil, let app = appBundle() else { return nil }
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-g", app.path]
    try? open.run()
    open.waitUntilExit()
    for _ in 0..<60 {
        usleep(250_000)
        if let channel = try attempt() { return channel }
    }
    return nil
}


/// A connection that has passed its handshake.
func openSession(reportedName: String) throws -> AutomationLineChannel {
    guard let channel = try connect() else {
        throw Failure.message("Couldn’t reach Note Ferry. Open it and turn on Allow other apps to use Note Ferry in its Automation settings.")
    }
    func handshake(_ hello: [String: Any]) -> [String: Any] {
        guard channel.write(encode(hello)), let line = channel.readLine(), let reply = json(line) else { return ["error": "Note Ferry closed the connection."] }
        return reply
    }
    if let saved = Credentials.load() {
        let reply = handshake(["client": saved.client, "token": saved.token])
        if reply["ok"] as? Bool == true { return channel }
        channel.close()
        // Removed in Note Ferry: this client must pair again with a new code.
        guard reply["unknownClient"] as? Bool == true else { throw Failure.message(reply["error"] as? String ?? "Note Ferry refused the connection.") }
        Credentials.remove()
        throw Failure.message((reply["error"] as? String ?? "") + " Put a new pairing code from Note Ferry in this app’s MCP config as NOTE_FERRY_PAIRING_CODE.")
    }
    guard !pairingCode.isEmpty else {
        channel.close()
        throw Failure.message("This app isn’t paired with Note Ferry yet. In Note Ferry’s Automation settings choose Pair an App, then put the code in this app’s MCP config as NOTE_FERRY_PAIRING_CODE.")
    }
    let reply = handshake(["pair": pairingCode, "name": reportedName])
    guard reply["ok"] as? Bool == true, let client = reply["client"] as? String, let token = reply["token"] as? String else {
        channel.close()
        throw Failure.message(reply["error"] as? String ?? "Note Ferry refused the pairing code.")
    }
    Credentials.save(client: client, token: token)
    return channel
}

let input = AutomationLineChannel(fd: STDIN_FILENO, ownsDescriptor: false)
let output = AutomationLineChannel(fd: STDOUT_FILENO, ownsDescriptor: false)
var session: AutomationLineChannel?
var reportedName = ""

while let line = input.readLine() {
    let message = json(line)
    if let info = (message?["params"] as? [String: Any])?["clientInfo"] as? [String: Any], let name = info["name"] as? String { reportedName = name }
    let expectsReply = message?["id"] != nil && message?["method"] != nil
    do {
        if session == nil { session = try openSession(reportedName: reportedName) }
        guard let channel = session else { continue }
        if !channel.write(line) { session = nil; throw Failure.message("Note Ferry closed the connection. Try again.") }
        guard expectsReply else { continue }
        guard let reply = channel.readLine() else { channel.close(); session = nil; throw Failure.message("Note Ferry closed the connection. Try again.") }
        output.write(reply)
    } catch Failure.message(let text) {
        guard expectsReply, let id = message?["id"] else { continue }
        output.write(encode(["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": text]]))
    }
}
session?.close()
