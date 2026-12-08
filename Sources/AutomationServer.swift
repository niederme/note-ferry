import Foundation

/// The app's end of the local connection. Each connection starts with one handshake line,
/// either a pairing code or a client id and token, then carries MCP messages. Requests from
/// every connection are handled one at a time, on the main thread in the app.
final class AutomationServer {
    let settings: AutomationSettings
    let path: String
    private weak var host: AutomationHost?
    /// Runs a request's work. The app runs it on the main thread; tests on their own queue.
    private let perform: (@escaping () -> Void) -> Void
    private let requests = DispatchQueue(label: "me.nieder.note-ferry.automation-requests")
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var connections: Set<Int32> = []

    init(settings: AutomationSettings, host: AutomationHost, path: String = AutomationWire.socketPath(for: Bundle.main.bundleURL),
         perform: @escaping (@escaping () -> Void) -> Void = { work in DispatchQueue.main.sync(execute: work) }) {
        self.settings = settings
        self.host = host
        self.path = path
        self.perform = perform
    }

    var isRunning: Bool { lock.withLock { listener >= 0 } }

    func start() throws {
        guard !isRunning else { return }
        let fd = try AutomationWire.listen(at: path)
        lock.withLock { listener = fd }
        Thread.detachNewThread { [weak self] in self?.acceptLoop(fd) }
    }

    /// Closes the socket and every connection at once.
    func stop() {
        let (fd, open): (Int32, Set<Int32>) = lock.withLock {
            defer { listener = -1; connections = [] }
            return (listener, connections)
        }
        guard fd >= 0 else { return }
        for connection in open { shutdown(connection, SHUT_RDWR) }
        shutdown(fd, SHUT_RDWR)
        close(fd)
        unlink(path)
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let connection = accept(fd, nil, nil)
            guard connection >= 0 else {
                if errno == EINTR { continue }
                return
            }
            guard AutomationWire.peerIsThisUser(connection), lock.withLock({ () -> Bool in
                guard listener == fd else { return false }
                connections.insert(connection); return true
            }) else { close(connection); continue }
            Thread.detachNewThread { [weak self] in self?.serve(connection) }
        }
    }

    private func serve(_ fd: Int32) {
        let channel = AutomationLineChannel(fd: fd)
        defer {
            lock.withLock { _ = connections.remove(fd) }
            channel.close()
        }
        guard let first = channel.readLine() else { return }
        var mcp: AutomationMCP?
        var reply: [String: Any] = [:]
        run { [self] in
            guard let host else { reply = ["error": "Note Ferry is closing."]; return }
            let hello = (try? JSONSerialization.jsonObject(with: first) as? [String: Any]) ?? [:]
            if let code = hello["pair"] as? String {
                switch settings.pair(code: code, reportedName: hello["name"] as? String ?? "") {
                case .paired(let clientID, let token):
                    mcp = AutomationMCP(clientID: clientID, settings: settings, host: host)
                    reply = ["ok": true, "client": clientID.uuidString, "token": token]
                case .refused(let message): reply = ["error": message]
                }
            } else if let text = hello["client"] as? String, let clientID = UUID(uuidString: text),
                      let token = hello["token"] as? String, settings.authenticate(clientID: clientID, token: token) != nil {
                mcp = AutomationMCP(clientID: clientID, settings: settings, host: host)
                reply = ["ok": true, "client": clientID.uuidString]
            } else {
                reply = ["error": settings.isEnabled ? AutomationMessage.removed : AutomationMessage.disabled, "unknownClient": settings.isEnabled]
            }
        }
        guard channel.write(AutomationMCP.encode(reply)), let mcp else { return }
        while let line = channel.readLine() {
            var response: Data?
            run { response = mcp.handle(line) }
            if let response, !channel.write(response) { return }
        }
    }

    /// One request at a time across every connection, so approval sheets never stack.
    private func run(_ work: @escaping () -> Void) {
        requests.sync { perform(work) }
    }
}
