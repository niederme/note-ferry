import Foundation

/// Automation checks (S33 to S38): pairing, permissions, the MCP tools, and the helper talking
/// to a real socket. Called from CoreTests.main.
extension CoreTests {
    final class FakeHost: AutomationHost {
        var automationStore: LibraryStore?
        var automationProvider: SummaryProvider = .codex
        var answer: AutomationAnswer = .allowOnce
        var asked: [AutomationRequest] = []
        var edits: [(UUID, String)] = []
        var summarized: [UUID] = []
        init(store: LibraryStore?) { automationStore = store }
        func automationAsk(_ client: AutomationClient, _ request: AutomationRequest) -> AutomationAnswer { asked.append(request); return answer }
        func automationPrepare(noteID: UUID) throws {}
        func automationEdited(noteID: UUID, previousBody: String, note: LibraryNote) { edits.append((noteID, previousBody)) }
        func automationChanged() {}
        func automationProvider(for noteID: UUID) -> SummaryProvider { automationProvider }
        var summarizedWith: [SummaryProvider] = []
        func automationSummarize(_ noteID: UUID, provider: SummaryProvider) throws -> String { summarized.append(noteID); summarizedWith.append(provider); return "started" }
    }

    static func automationTests() throws {
        try testAutomationPairing()
        try testAutomationClientsAndGate()
        try testAutomationTools()
        try testAutomationHelperOverSocket()
    }

    static func automationSettings() -> AutomationSettings {
        let settings = AutomationSettings(defaults: UserDefaults(suiteName: "note-ferry-automation-\(UUID().uuidString)")!, tokens: MemoryTokenStore())
        settings.isEnabled = true
        return settings
    }

    static func testAutomationPairing() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var pairing = AutomationPairing()
        check(pairing.redeem("ABCD-EFGH", now: now) == .wrong, "A code with no pairing open is wrong")
        pairing = AutomationPairing()
        let code = pairing.start(now: now) ?? ""
        check(code.range(of: "^[A-Z2-9]{4}-[A-Z2-9]{4}$", options: .regularExpression) != nil, "Pairing codes are two groups of four: \(code)")
        check(pairing.redeem(code.lowercased().replacingOccurrences(of: "-", with: " "), now: now.addingTimeInterval(60)) == .paired, "A code is accepted however it's typed")
        check(pairing.redeem(code, now: now.addingTimeInterval(61)) == .wrong, "A code works once")

        let late = pairing.start(now: now)!
        check(pairing.redeem(late, now: now.addingTimeInterval(10 * 60 + 1)) == .expired, "A code expires after 10 minutes")

        var locked = AutomationPairing()
        let right = locked.start(now: now)!
        for attempt in 1...4 { check(locked.redeem("WRONG-\(attempt)", now: now) == .wrong, "Wrong try \(attempt) is just wrong") }
        check(locked.redeem("WRONG-5", now: now) == .locked, "The fifth wrong try locks pairing")
        check(locked.redeem(right, now: now.addingTimeInterval(60)) == .locked, "The right code doesn't work while locked")
        check(locked.start(now: now.addingTimeInterval(14 * 60)) == nil, "No new code while locked")
        check(locked.start(now: now.addingTimeInterval(15 * 60 + 1)) != nil, "Pairing unlocks after 15 minutes")
    }

    static func testAutomationClientsAndGate() throws {
        let settings = automationSettings()
        let code = settings.pairing.start()!
        guard case .paired(let clientID, let token) = settings.pair(code: code, reportedName: "  Claude Code  ") else {
            check(false, "Pairing with the shown code works"); return
        }
        let client = settings.client(clientID)
        check(client?.reportedName == "Claude Code", "The reported name is kept, trimmed")
        check(settings.authenticate(clientID: clientID, token: token) != nil, "The client's own token authenticates")
        check(settings.authenticate(clientID: clientID, token: String(token.dropLast()) + "x") == nil, "Another token doesn't")
        check(settings.authenticate(clientID: UUID(), token: token) == nil, "The token belongs to one client only")
        if case .paired = settings.pair(code: code, reportedName: "Again") { check(false, "A used code can't pair another client") }

        // Defaults (S35): titles, summaries and creating allowed; private text and risky actions off; cloud providers ask.
        let expected: [AutomationCapability: AutomationLevel] = [
            .readSummaries: .allowed, .create: .allowed, .readSource: .off, .readFormatBodies: .off, .edit: .off, .move: .off,
            .export: .off, .summarizeCodex: .ask, .summarizeOpenAI: .ask, .summarizeClaude: .ask,
        ]
        for (capability, level) in expected { check(client?.level(capability) == level, "\(capability) starts \(level)") }
        check(client?.folderIDs == nil, "A new client sees every folder")

        var asked = 0
        var answer = AutomationAnswer.allowOnce
        let gate = AutomationGate(settings: settings) { _, _ in asked += 1; return answer }
        func request(_ capability: AutomationCapability) -> AutomationRequest { AutomationRequest(capability: capability, action: "test", folders: ["Work"]) }
        check((try? gate.check(clientID, request(.edit))) == nil && asked == 0, "Off refuses at once, with no prompt")
        try gate.check(clientID, request(.create))
        check(asked == 0, "Allowed goes ahead without asking")
        try gate.check(clientID, request(.summarizeCodex))
        check(asked == 1 && settings.client(clientID)?.level(.summarizeCodex) == .ask, "Allow Once covers one request and changes nothing")
        answer = .deny
        check((try? gate.check(clientID, request(.summarizeCodex))) == nil, "Don't Allow refuses")
        answer = .alwaysAllow
        try gate.check(clientID, request(.summarizeCodex))
        check(settings.client(clientID)?.level(.summarizeCodex) == .allowed, "Always Allow saves the level for this client")
        check(settings.client(clientID)?.level(.summarizeClaude) == .ask && settings.client(clientID)?.level(.summarizeOpenAI) == .ask,
              "Allowing Codex never allows billed OpenAI or Claude API calls")

        // Exports always confirm, even when allowed (S38).
        var exporting = settings.client(clientID)!
        exporting.setLevel(.allowed, for: .export)
        settings.update(exporting)
        asked = 0; answer = .alwaysAllow
        try gate.check(clientID, request(.export))
        check(asked == 1, "An allowed export still asks")
        try gate.check(clientID, request(.export))
        check(asked == 2, "Every export asks")

        settings.remove(clientID)
        check(settings.authenticate(clientID: clientID, token: token) == nil, "A removed client's token stops working at once")
        check((try? gate.check(clientID, request(.create))) == nil, "A removed client's requests are refused")
        settings.isEnabled = false
        let code2 = settings.pairing.start()
        if case .paired = settings.pair(code: code2 ?? "", reportedName: "x") { check(false, "Nothing pairs with automation off") }
    }

    static func call(_ mcp: AutomationMCP, _ name: String, _ arguments: [String: Any]) -> (isError: Bool, text: String, json: Any?) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
        let data = mcp.handle(AutomationMCP.encode(request))!
        let response = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        guard let result = response["result"] as? [String: Any] else { return (true, "\(response["error"] ?? "")", nil) }
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (result["isError"] as? Bool ?? false, text, try? JSONSerialization.jsonObject(with: Data(text.utf8)))
    }

    static func testAutomationTools() throws {
        let (store, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = automationSettings()
        guard case .paired(let clientID, _) = settings.pair(code: settings.pairing.start()!, reportedName: "Codex") else { check(false, "pairs"); return }
        let host = FakeHost(store: store)
        let mcp = AutomationMCP(clientID: clientID, settings: settings, host: host)

        let initialize = try JSONSerialization.jsonObject(with: mcp.handle(AutomationMCP.encode(["jsonrpc": "2.0", "id": 7, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]]))!) as! [String: Any]
        check(((initialize["result"] as? [String: Any])?["protocolVersion"] as? String) == "2025-06-18", "Initialize agrees on the protocol version")
        check(mcp.handle(AutomationMCP.encode(["jsonrpc": "2.0", "method": "notifications/initialized"])) == nil, "Notifications get no reply")
        let names = AutomationMCP.tools.compactMap { $0["name"] as? String }
        check(Set(names) == ["list_folders", "list_notes", "search_notes", "get_note", "create_note", "update_note", "move_note", "summarize_note"], "Tool list: \(names)")
        check(!names.contains { $0.contains("delete") }, "There is no delete tool")

        // S36: an agent adds a note; it lands in Ready to Summarize with its date.
        let work = try store.createFolder(named: "Work"), home = try store.createFolder(named: "Home")
        let created = call(mcp, "create_note", ["source": "Ada: ship Friday. Secret budget is 40k.", "context": "Ada is the PM", "date": "2026-12-08", "folder_id": work.id.uuidString])
        check(!created.isError, "create_note works: \(created.text)")
        let createdID = UUID(uuidString: (created.json as? [String: Any])?["id"] as? String ?? "")!
        var note = try store.note(createdID)
        check(note.status == .readyToSummarize && note.folderID == work.id && note.contextText == "Ada is the PM", "The note is ready to summarize, in its folder, with its context")
        check(Calendar.current.dateComponents([.year, .month, .day], from: note.meetingDate ?? .distantPast) == DateComponents(year: 2026, month: 12, day: 8), "The date is kept")
        check(try store.notes(in: .readyToSummarize).contains { $0.id == createdID }, "It shows in Ready to Summarize")
        check(call(mcp, "create_note", ["source": "x", "date": "next tuesday"]).isError, "A bad date is refused")

        // A summarized note and a Format only note.
        try store.applySummary(createdID, SummaryResult(summaryJSON: "{}", markdown: "# Launch\n\nShip Friday.", providerID: "codex", model: nil, usageJSON: nil), keepSourceText: true)
        let format = try store.createNote(kind: .format, folderID: home.id)
        try store.saveSource(format.id, text: "# Diary\n\nPrivate thoughts", context: "")
        try store.applyFormat(format.id, keepSourceText: true)

        // Reading: titles and summaries yes; Format only bodies and source no, and searches never match them.
        let listed = call(mcp, "list_notes", [:]).json as? [[String: Any]] ?? []
        check(listed.first { $0["id"] as? String == createdID.uuidString }?["title"] as? String == "Launch", "Summary titles are listed")
        check(listed.first { $0["id"] as? String == format.id.uuidString }?["title"] == nil, "A Format only note's title stays out")
        check((call(mcp, "search_notes", ["query": "Friday"]).json as? [[String: Any]])?.count == 1, "Search matches summaries")
        check((call(mcp, "search_notes", ["query": "budget"]).json as? [[String: Any]])?.isEmpty == true, "Search never matches source text the app can't read")
        check((call(mcp, "search_notes", ["query": "Private"]).json as? [[String: Any]])?.isEmpty == true, "Search never matches Format only text the app can't read")
        check(call(mcp, "get_note", ["id": format.id.uuidString]).isError, "A Format only body is refused")
        let read = call(mcp, "get_note", ["id": createdID.uuidString])
        check((read.json as? [String: Any])?["markdown"] as? String == "# Launch\n\nShip Friday." && (read.json as? [String: Any])?["source"] == nil, "get_note reads the summary only")
        check(call(mcp, "get_note", ["id": createdID.uuidString, "include_source": true]).isError && host.asked.isEmpty, "Source is off: refused with no prompt")
        var client = settings.client(clientID)!
        client.setLevel(.ask, for: .readSource)
        settings.update(client)
        check((call(mcp, "search_notes", ["query": "budget"]).json as? [[String: Any]])?.isEmpty == true && host.asked.isEmpty, "Searches never prompt, so Ask keeps source out of them")
        let withSource = call(mcp, "get_note", ["id": createdID.uuidString, "include_source": true])
        check((withSource.json as? [String: Any])?["source"] as? String == "Ada: ship Friday. Secret budget is 40k." && host.asked.last?.capability == .readSource,
              "Ask Every Time asks, then reads the source")

        // S37: edits are off by default, then name the revision they read.
        let revision = try store.note(createdID).revisionID!.uuidString
        check(call(mcp, "update_note", ["id": createdID.uuidString, "revision": revision, "markdown": "# Hacked"]).isError, "Editing starts off")
        client = settings.client(clientID)!
        client.setLevel(.allowed, for: .edit)
        settings.update(client)
        let appended = call(mcp, "update_note", ["id": createdID.uuidString, "revision": revision, "markdown": "- Owner: Ada", "mode": "append"])
        check(!appended.isError, "An edit with the current revision works: \(appended.text)")
        note = try store.note(createdID)
        check(note.bodyMarkdown == "# Launch\n\nShip Friday.\n\n- Owner: Ada", "Append adds to the end: \(note.bodyMarkdown)")
        check(host.edits.last?.0 == createdID && host.edits.last?.1 == "# Launch\n\nShip Friday.", "The app gets the earlier text, so the edit can be undone")
        let stale = call(mcp, "update_note", ["id": createdID.uuidString, "revision": revision, "markdown": "# Old view"])
        check(stale.isError && stale.text.contains(note.revisionID!.uuidString), "A stale revision is refused with the current one: \(stale.text)")
        check(try store.note(createdID).bodyMarkdown == note.bodyMarkdown, "A stale edit changes nothing")
        for mode in ["Append", "apend", 1] as [Any] {
            let wrong = call(mcp, "update_note", ["id": createdID.uuidString, "revision": note.revisionID!.uuidString, "markdown": "# Gone", "mode": mode])
            check(wrong.isError && wrong.text.contains("mode"), "An unknown mode \(mode) is refused")
        }
        check(try store.note(createdID).bodyMarkdown == note.bodyMarkdown && store.note(createdID).revisionID == note.revisionID, "A bad mode leaves the body and revision alone")

        // Folder limits: notes elsewhere look like they don't exist; moving needs both folders.
        client = settings.client(clientID)!
        client.folderIDs = [work.id]
        client.setLevel(.allowed, for: .move)
        settings.update(client)
        check((call(mcp, "list_folders", [:]).json as? [[String: Any]])?.map { $0["name"] as? String } == ["Work"], "Only chosen folders are listed")
        check((call(mcp, "list_notes", [:]).json as? [[String: Any]])?.count == 1, "Only notes in chosen folders are listed")
        check(call(mcp, "get_note", ["id": format.id.uuidString]).text.contains("no note"), "A note in another folder reads as missing")
        check(call(mcp, "move_note", ["id": createdID.uuidString, "folder_id": home.id.uuidString]).isError, "Moving needs the target folder too")
        check(try store.note(createdID).folderID == work.id, "A refused move changes nothing")
        check(call(mcp, "create_note", ["source": "x"]).isError, "A folder-limited app must name a folder")

        // Summarizing: each cloud provider has its own control; local summaries need none.
        host.asked = []; host.answer = .deny
        check(call(mcp, "summarize_note", ["id": createdID.uuidString]).isError && host.summarized.isEmpty, "Codex asks first, and Don't Allow stops it")
        host.automationProvider = .apple
        check(!call(mcp, "summarize_note", ["id": createdID.uuidString]).isError && host.summarized == [createdID], "Apple Intelligence runs on this Mac with no prompt")
        check(host.asked.count == 1, "Only the cloud request asked")
        check(host.summarizedWith == [.apple], "The app is told to use exactly the provider that was checked")

        settings.remove(clientID)
        check(call(mcp, "list_notes", [:]).text.contains("removed"), "Removing the client takes effect on its next request")
        host.automationStore = nil
        check(call(mcp, "list_notes", [:]).isError, "With history off there are no notes")
    }

    /// The real helper, launched as an agent would, against a server on a private socket.
    static func testAutomationHelperOverSocket() throws {
        let helper = URL(fileURLWithPath: ".build/note-ferry-mcp-test").path
        guard FileManager.default.isExecutableFile(atPath: helper) else { check(false, "The test helper wasn't built"); return }
        let (store, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socketDirectory = URL(fileURLWithPath: "/tmp").appendingPathComponent("nf-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: socketDirectory) }
        let path = socketDirectory.appendingPathComponent("a.sock").path
        let settings = automationSettings()
        let host = FakeHost(store: store)
        let server = AutomationServer(settings: settings, host: host, path: path, perform: { $0() })
        try server.start()
        defer { server.stop() }
        let attributes = try FileManager.default.attributesOfItem(atPath: socketDirectory.path)
        check((attributes[.posixPermissions] as? Int) == 0o700, "The socket's folder is private to this user")
        check(((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int) == 0o600, "The socket is private to this user")

        // The helper only talks to the code it expects: here, this test process.
        var serverCode = CommandLine.arguments[0]
        func run(code: String, _ messages: [[String: Any]]) throws -> [[String: Any]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helper)
            process.environment = ["NOTE_FERRY_AUTOMATION_SOCKET": path, "NOTE_FERRY_PAIRING_CODE": code, "NOTE_FERRY_MCP_EPHEMERAL": "1",
                                   "NOTE_FERRY_SERVER_CODE": serverCode]
            let input = Pipe(), output = Pipe()
            process.standardInput = input; process.standardOutput = output
            try process.run()
            for message in messages { input.fileHandleForWriting.write(AutomationMCP.encode(message) + Data("\n".utf8)) }
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        let hello: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18", "clientInfo": ["name": "Test Agent", "version": "1"]]]

        // Something else listening on the socket gets nothing: no code, no token.
        let impostorCode = settings.pairing.start()!
        serverCode = helper
        let impostor = try run(code: impostorCode, [hello])
        check(((impostor.first?["error"] as? [String: Any])?["message"] as? String)?.contains("Something other than Note Ferry") == true, "The helper talked to a server it can't verify: \(impostor)")
        check(settings.clients.isEmpty && settings.pairing.code == impostorCode && settings.pairing.failures == 0, "The helper sent its pairing code before verifying the server")
        serverCode = CommandLine.arguments[0]

        let refused = try run(code: "AAAA-AAAA", [hello])
        check(((refused.first?["error"] as? [String: Any])?["message"] as? String)?.contains("pairing code") == true, "A wrong code comes back as an error: \(refused)")

        let code = settings.pairing.start()!
        check(code != impostorCode, "Pairing gave a new code")
        let replies = try run(code: code, [
            hello,
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "create_note", "arguments": ["source": "From an agent"]]],
        ])
        check(replies.map { $0["id"] as? Int } == [1, 2, 3], "Each request gets one reply, in order: \(replies)")
        check(((replies.first?["result"] as? [String: Any])?["serverInfo"] as? [String: Any])?["name"] as? String == "note-ferry", "The helper reaches the app's server")
        check(settings.clients.map(\.reportedName) == ["Test Agent"], "The client pairs under the name it reported")
        check(try store.notes(in: .readyToSummarize).count == 1, "The note was created through the helper")
    }
}
