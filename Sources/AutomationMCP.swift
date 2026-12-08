import Foundation

/// What the MCP tools need from the running app. Every call happens on the main thread, one
/// request at a time.
protocol AutomationHost: AnyObject {
    var automationStore: LibraryStore? { get }
    /// The provider summarizing this note would use: an unfinished interview's own provider, or
    /// the one chosen in the window.
    func automationProvider(for noteID: UUID) -> SummaryProvider
    /// Shows the approval sheet (S34).
    func automationAsk(_ client: AutomationClient, _ request: AutomationRequest) -> AutomationAnswer
    /// Saves the person's pending edits to this note first, so a revision check sees them.
    func automationPrepare(noteID: UUID) throws
    /// An agent replaced this note's body; the person can undo it in the note (S37).
    func automationEdited(noteID: UUID, previousBody: String, note: LibraryNote)
    /// Notes or folders changed: the library list reloads.
    func automationChanged()
    /// Starts summarizing a saved note in the window with exactly `provider`, the one that was
    /// approved, refusing if the note would go to another. Returns what to tell the agent.
    func automationSummarize(_ noteID: UUID, provider: SummaryProvider) throws -> String
}

/// The MCP server for one paired client: JSON-RPC 2.0 messages in, responses out. It speaks
/// the tools part of MCP only. There is deliberately no delete tool, and no tool that answers
/// interview questions: those wait for the person in Note Ferry.
final class AutomationMCP {
    static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    let clientID: UUID
    let settings: AutomationSettings
    weak var host: AutomationHost?
    private var gate: AutomationGate {
        AutomationGate(settings: settings) { [weak self] client, request in
            self?.host?.automationAsk(client, request) ?? .deny
        }
    }

    init(clientID: UUID, settings: AutomationSettings, host: AutomationHost) {
        self.clientID = clientID
        self.settings = settings
        self.host = host
    }

    // MARK: JSON-RPC

    /// The response to one message, or nil for a notification.
    func handle(_ data: Data) -> Data? {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Self.encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
        }
        guard let id = message["id"], !(id is NSNull) else { return nil }
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]
        var response: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            response["result"] = [
                "protocolVersion": Self.supportedVersions.contains(asked) ? asked : Self.supportedVersions[0],
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "note-ferry", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.0"],
                "instructions": "Note Ferry keeps meeting notes on this Mac. Each tool is limited by what the person allowed for this app in Note Ferry; some requests wait for them to approve in Note Ferry. Interview questions are answered by the person in Note Ferry, never by an agent.",
            ] as [String: Any]
        case "ping":
            response["result"] = [String: Any]()
        case "tools/list":
            response["result"] = ["tools": Self.tools]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let result = try call(name, arguments)
                response["result"] = ["content": [["type": "text", "text": Self.text(result)]], "isError": false] as [String: Any]
            } catch let error as UnknownTool {
                response["error"] = ["code": -32602, "message": "Unknown tool: \(error.name)"]
            } catch {
                response["result"] = ["content": [["type": "text", "text": error.localizedDescription]], "isError": true] as [String: Any]
            }
        default:
            response["error"] = ["code": -32601, "message": "Method not found: \(method)"]
        }
        return Self.encode(response)
    }

    private struct UnknownTool: Error { let name: String }

    static func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    private static func text(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "\(object)" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Tools

    private static func schema(_ properties: [String: [String: Any]], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }
    private static let idProperty: [String: Any] = ["type": "string", "description": "The note's id, from list_notes or search_notes."]

    static let tools: [[String: Any]] = [
        ["name": "list_folders", "description": "Lists the Note Ferry folders this app may see.",
         "inputSchema": schema([:]), "annotations": ["readOnlyHint": true]],
        ["name": "list_notes", "description": "Lists notes, newest first: id, title, date, folder, status and revision. Titles of notes this app can't read are left out.",
         "inputSchema": schema(["folder_id": ["type": "string", "description": "Only notes in this folder."],
                                "limit": ["type": "integer", "minimum": 1, "maximum": 200]]),
         "annotations": ["readOnlyHint": true]],
        ["name": "search_notes", "description": "Finds notes whose text this app may read contains the query.",
         "inputSchema": schema(["query": ["type": "string"], "limit": ["type": "integer", "minimum": 1, "maximum": 200]], required: ["query"]),
         "annotations": ["readOnlyHint": true]],
        ["name": "get_note", "description": "Reads a note's Markdown body. With include_source, also its source text, context and interview, if the person allows that for this app.",
         "inputSchema": schema(["id": idProperty, "include_source": ["type": "boolean"]], required: ["id"]),
         "annotations": ["readOnlyHint": true]],
        ["name": "create_note", "description": "Saves source text as a new note on this Mac, ready to summarize. Nothing is sent anywhere.",
         "inputSchema": schema(["source": ["type": "string", "description": "The transcript or text to keep."],
                                "context": ["type": "string", "description": "Optional context, such as who spoke."],
                                "date": ["type": "string", "description": "The meeting date, as an ISO 8601 date or date and time."],
                                "folder_id": ["type": "string"],
                                "format_only": ["type": "boolean", "description": "A Format only note: the text is formatted, not summarized."]],
                               required: ["source"])],
        ["name": "update_note", "description": "Replaces or appends to a note's Markdown body. Name the revision you read; if the note changed since, nothing changes and the current revision comes back. The person can undo it in Note Ferry.",
         "inputSchema": schema(["id": idProperty, "revision": ["type": "string"], "markdown": ["type": "string"],
                                "mode": ["type": "string", "enum": ["replace", "append"]]], required: ["id", "revision", "markdown"])],
        ["name": "move_note", "description": "Moves a note to another folder. Omit folder_id to take it out of its folder.",
         "inputSchema": schema(["id": idProperty, "folder_id": ["type": "string"]], required: ["id"])],
        ["name": "summarize_note", "description": "Starts summarizing a saved note in Note Ferry with the provider chosen there. If it needs interview questions, they wait for the person in Note Ferry.",
         "inputSchema": schema(["id": idProperty], required: ["id"])],
    ]

    func call(_ name: String, _ arguments: [String: Any]) throws -> Any {
        guard let host, let store = host.automationStore else {
            throw AutomationError.refused("Note history is off in Note Ferry, so there are no saved notes to work with.")
        }
        switch name {
        case "list_folders": return try visibleFolders(store).map { ["id": $0.id.uuidString, "name": $0.name] }
        case "list_notes": return try list(store, folder: arguments["folder_id"].map { try folderID($0) }, query: nil, limit: arguments["limit"] as? Int)
        case "search_notes":
            guard let query = arguments["query"] as? String, !query.trimmingCharacters(in: .whitespaces).isEmpty else { throw AutomationError.invalid("Give a query to search for.") }
            return try list(store, folder: nil, query: query, limit: arguments["limit"] as? Int)
        case "get_note": return try get(store, arguments)
        case "create_note": return try create(store, host, arguments)
        case "update_note": return try update(store, host, arguments)
        case "move_note": return try move(store, host, arguments)
        case "summarize_note": return try summarize(store, host, arguments)
        default: throw UnknownTool(name: name)
        }
    }

    // MARK: Reading

    private var client: AutomationClient {
        get throws {
            guard settings.isEnabled else { throw AutomationError.refused(AutomationMessage.disabled) }
            guard let client = settings.client(clientID) else { throw AutomationError.refused(AutomationMessage.removed) }
            return client
        }
    }

    private func visibleFolders(_ store: LibraryStore) throws -> [LibraryFolder] {
        let client = try client
        return try store.folders().filter { client.canSee(folder: $0.id) }
    }

    private func folderID(_ value: Any) throws -> UUID {
        guard let text = value as? String, let id = UUID(uuidString: text) else { throw AutomationError.invalid("That isn’t a folder id from list_folders.") }
        return id
    }

    /// A note this client may see. Notes elsewhere look the same as notes that don't exist.
    private func visibleNote(_ store: LibraryStore, _ arguments: [String: Any]) throws -> LibraryNote {
        let notFound = AutomationError.invalid("There’s no note with that id that this app can see.")
        guard let text = arguments["id"] as? String, let id = UUID(uuidString: text) else { throw notFound }
        guard let note = try? store.note(id), note.deletedAt == nil, try client.canSee(folder: note.folderID) else { throw notFound }
        return note
    }

    private func bodyCapability(_ note: LibraryNote) -> AutomationCapability {
        note.kind == .format ? .readFormatBodies : .readSummaries
    }

    private func summary(_ note: LibraryNote, folders: [UUID: String], showTitle: Bool) -> [String: Any] {
        var item: [String: Any] = [
            "id": note.id.uuidString,
            "date": ISO8601DateFormatter().string(from: note.date),
            "kind": note.kind == .format ? "format_only" : "summary",
            "status": Self.status(note),
            "revision": note.revisionID?.uuidString ?? NSNull(),
        ]
        if showTitle { item["title"] = note.listTitle }
        if let folder = note.folderID { item["folder"] = ["id": folder.uuidString, "name": folders[folder] ?? ""] }
        return item
    }

    static func status(_ note: LibraryNote) -> String {
        switch note.status {
        case .draft: "draft"
        case .interviewing: "questions_waiting_for_person"
        case .readyToSummarize: "ready_to_summarize"
        case .summarized: note.kind == .format ? "formatted" : "summarized"
        case .failed: "failed"
        }
    }

    private func list(_ store: LibraryStore, folder: UUID?, query: String?, limit: Int?) throws -> [[String: Any]] {
        let client = try client
        if let folder, !client.canSee(folder: folder) { throw AutomationError.invalid("This app can’t see that folder.") }
        let folders = Dictionary(uniqueKeysWithValues: try store.folders().map { ($0.id, $0.name) })
        let section: LibraryStore.Section = folder.map { .folder($0) } ?? .all
        let readsSource = gate.allowsQuietly(clientID, .readSource)
        var results: [[String: Any]] = []
        for note in try store.notes(in: section) where client.canSee(folder: note.folderID) {
            let readsBody = gate.allowsQuietly(clientID, bodyCapability(note))
            if let query {
                // Only text this app may read can match, so a search never hints at the rest.
                var readable: [String] = []
                if readsBody { readable.append(note.bodyMarkdown) }
                if readsSource, note.kind == .summary {
                    readable.append(note.contextText)
                    if let source = try store.source(for: note.id)?.text { readable.append(source) }
                }
                guard readable.contains(where: { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }) else { continue }
            }
            results.append(summary(note, folders: folders, showTitle: readsBody))
            if results.count >= min(max(limit ?? 50, 1), 200) { break }
        }
        return results
    }

    private func get(_ store: LibraryStore, _ arguments: [String: Any]) throws -> [String: Any] {
        let note = try visibleNote(store, arguments)
        let folders = Dictionary(uniqueKeysWithValues: try store.folders().map { ($0.id, $0.name) })
        let folderNames = [note.folderID.flatMap { folders[$0] } ?? "No folder"]
        let title = note.listTitle
        try gate.check(clientID, AutomationRequest(capability: bodyCapability(note), action: "read “\(title)”", folders: folderNames))
        var item = summary(note, folders: folders, showTitle: true)
        item["markdown"] = note.bodyMarkdown
        if arguments["include_source"] as? Bool == true, note.kind == .summary {
            try gate.check(clientID, AutomationRequest(capability: .readSource, action: "read the source text, context and questions of “\(title)”", folders: folderNames))
            item["source"] = try store.source(for: note.id)?.text ?? NSNull()
            item["context"] = note.contextText
            item["interview"] = note.interviewJSON.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } ?? NSNull()
        }
        return item
    }

    // MARK: Writing

    private func create(_ store: LibraryStore, _ host: AutomationHost, _ arguments: [String: Any]) throws -> [String: Any] {
        let client = try client
        guard let source = arguments["source"] as? String, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AutomationError.invalid("Give the source text for the note.")
        }
        let context = arguments["context"] as? String ?? ""
        let folder = try arguments["folder_id"].map { try folderID($0) }
        if folder == nil, client.folderIDs != nil { throw AutomationError.invalid("This app may only add notes to certain folders. Give a folder_id from list_folders.") }
        if let folder, !client.canSee(folder: folder) { throw AutomationError.invalid("This app can’t see that folder.") }
        let folderName = try folder.map { id in try store.folders().first { $0.id == id }?.name ?? "" } ?? "No folder"
        var date: Date?
        if let text = arguments["date"] as? String {
            guard let parsed = Self.date(text) else { throw AutomationError.invalid("Give the date in ISO 8601, such as 2026-12-08 or 2026-12-08T15:00:00-05:00.") }
            date = parsed
        }
        let formatOnly = arguments["format_only"] as? Bool == true
        try gate.check(clientID, AutomationRequest(capability: .create, action: formatOnly ? "add a Format only note" : "add a note to summarize", folders: [folderName]))
        let created = try store.createNote(kind: formatOnly ? .format : .summary, folderID: folder)
        var note: LibraryNote
        do {
            note = try store.saveSource(created.id, text: source, context: formatOnly ? "" : context)
            if let date { note = try store.setMeetingDate(note.id, date: date, source: "automation") }
        } catch {
            try? store.deleteNoteNow(created.id)
            throw error
        }
        host.automationChanged()
        return ["id": note.id.uuidString, "revision": note.revisionID?.uuidString ?? NSNull(), "status": Self.status(note)]
    }

    static func date(_ text: String) -> Date? {
        let full = ISO8601DateFormatter()
        if let date = full.date(from: text) { return date }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        day.timeZone = .current
        return day.date(from: text)
    }

    private func update(_ store: LibraryStore, _ host: AutomationHost, _ arguments: [String: Any]) throws -> [String: Any] {
        var note = try visibleNote(store, arguments)
        guard let text = arguments["revision"] as? String, let revision = UUID(uuidString: text) else {
            throw AutomationError.invalid("Give the revision you read, from get_note or list_notes.")
        }
        guard let markdown = arguments["markdown"] as? String else { throw AutomationError.invalid("Give the Markdown to write.") }
        // Only a missing mode means replace: a typo must never take the path that overwrites.
        let append: Bool
        switch arguments["mode"] {
        case nil, is NSNull: append = false
        case let mode as String where mode == "replace": append = false
        case let mode as String where mode == "append": append = true
        default: throw AutomationError.invalid("mode must be \"replace\" or \"append\". Nothing was changed.")
        }
        let folders = Dictionary(uniqueKeysWithValues: try store.folders().map { ($0.id, $0.name) })
        try gate.check(clientID, AutomationRequest(capability: .edit, action: "\(append ? "add to" : "replace") the text of “\(note.listTitle)”",
                                                   folders: [note.folderID.flatMap { folders[$0] } ?? "No folder"]))
        // The person's pending edits save first, so the revision check sees them.
        try host.automationPrepare(noteID: note.id)
        note = try store.note(note.id)
        guard note.revisionID == revision else { throw AutomationError.stale(current: note.revisionID) }
        guard note.hasResult else { throw AutomationError.invalid("This note hasn’t been summarized or formatted yet, so it has no text to edit.") }
        let previous = note.bodyMarkdown
        let body = append ? (previous.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) + "\n\n" + markdown) : markdown
        let saved: LibraryNote
        do { saved = try store.saveBody(note.id, markdown: body, expectedRevision: revision) }
        catch LibraryError.staleRevision(let current) { throw AutomationError.stale(current: current) }
        host.automationEdited(noteID: saved.id, previousBody: previous, note: saved)
        host.automationChanged()
        return ["id": saved.id.uuidString, "revision": saved.revisionID?.uuidString ?? NSNull()]
    }

    private func move(_ store: LibraryStore, _ host: AutomationHost, _ arguments: [String: Any]) throws -> [String: Any] {
        let client = try client
        let note = try visibleNote(store, arguments)
        let target = try arguments["folder_id"].flatMap { $0 is NSNull ? nil : try folderID($0) }
        // Moving needs access to both folders.
        let exists = try target == nil || store.folders().contains { $0.id == target }
        guard client.canSee(folder: target), exists else {
            throw AutomationError.invalid("This app can’t see that folder.")
        }
        let folders = Dictionary(uniqueKeysWithValues: try store.folders().map { ($0.id, $0.name) })
        let from = note.folderID.flatMap { folders[$0] } ?? "No folder", to = target.flatMap { folders[$0] } ?? "No folder"
        try gate.check(clientID, AutomationRequest(capability: .move, action: "move “\(note.listTitle)” from \(from) to \(to)", folders: [from, to]))
        try host.automationPrepare(noteID: note.id)
        let moved = try store.moveNote(note.id, to: target)
        host.automationChanged()
        return ["id": moved.id.uuidString, "revision": moved.revisionID?.uuidString ?? NSNull(), "folder": to]
    }

    private func summarize(_ store: LibraryStore, _ host: AutomationHost, _ arguments: [String: Any]) throws -> [String: Any] {
        let note = try visibleNote(store, arguments)
        guard note.kind == .summary else { throw AutomationError.invalid("This is a Format only note, so there’s nothing to summarize.") }
        guard note.hasSource else { throw AutomationError.invalid("This note has no source text kept on this Mac to summarize.") }
        let provider = host.automationProvider(for: note.id)
        let folders = Dictionary(uniqueKeysWithValues: try store.folders().map { ($0.id, $0.name) })
        if let capability = AutomationCapability.summarizing(with: provider) {
            try gate.check(clientID, AutomationRequest(capability: capability, action: "summarize “\(note.listTitle)” with \(provider.displayName)",
                                                       folders: [note.folderID.flatMap { folders[$0] } ?? "No folder"]))
        }
        let message = try host.automationSummarize(note.id, provider: provider)
        return ["id": note.id.uuidString, "provider": provider.displayName, "message": message]
    }
}
