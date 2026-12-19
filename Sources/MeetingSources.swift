import CryptoKit
import Foundation
import SQLite3

// Meeting sources (S41): apps Note Ferry picks finished meetings up from, each behind its own
// switch in Settings, off by default. Wispr Flow is the only one so far. Everything here is
// read-only toward the other app and has no AppKit, so it runs in the core tests.

/// A meeting the source has, as listed: enough to tell whether it's ready, without its text.
struct MeetingCandidate: Equatable {
    var id: String
    var title: String
    var endedAt: Date
    var modifiedAt: Date?
    var isDeleted: Bool
    /// Why it can't be imported yet, or nil when the source says it's finished.
    var waitingFor: String?
    /// Changes whenever the finished transcript's file changes, to see that it has settled.
    var transcriptStamp: String?
}

/// One speaker as the source names them. `origin` says who named them: "user" for a name the
/// person set in the other app, or how the app guessed it.
struct MeetingSpeaker: Equatable {
    var id: String
    var name: String?
    var origin: String?
    var label: String { name ?? "Speaker \(id)" }
}

struct MeetingSegment: Equatable {
    var speaker: String
    var text: String
}

/// A finished meeting, read in full when it's imported.
struct ImportedMeeting: Equatable {
    var source: String
    var id: String
    var title: String
    var startedAt: Date
    /// Where the date came from, shown in the note's details.
    var dateSource: String
    var endedAt: Date
    var segments: [MeetingSegment]
    var speakers: [MeetingSpeaker]
    /// Names from the calendar invitation, offered as answers when a speaker is unnamed.
    var invitees: [String] = []

    func speaker(_ id: String) -> MeetingSpeaker { speakers.first { $0.id == id } ?? MeetingSpeaker(id: id) }

    /// The source text: one paragraph per turn, labelled with the speaker's name. Speakers
    /// without a name keep their number, so an answer about them applies everywhere.
    var sourceText: String {
        var turns: [(String, [String])] = []
        for segment in segments {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = turns.last, last.0 == segment.speaker { turns[turns.count - 1].1.append(text) }
            else { turns.append((segment.speaker, [text])) }
        }
        return turns.map { "\(speaker($0.0).label): \($0.1.joined(separator: " "))" }.joined(separator: "\n\n")
    }

    /// Speakers in the order they first speak.
    var speakingOrder: [String] {
        var seen = Set<String>()
        return segments.compactMap { seen.insert($0.speaker).inserted ? $0.speaker : nil }
    }

    /// The context saved with the note. It names speakers, not attendees: people who stayed
    /// silent aren't known.
    /// It fits within Summarize's context limit: names that don't fit are counted, never cut.
    var context: String {
        let names = speakingOrder.map { speaker($0).label }
        let title = self.title.count > 200 ? String(self.title.prefix(200)) + "…" : self.title
        let opening = "Meeting: \(title). Recorded in Wispr Flow. Speakers: "
        // Room for the closing "and N more." however many are left out.
        let budget = SummaryContext.maximumCharacters - opening.count - " and 999 more.".count
        var shown: [String] = []
        for name in names.prefix(12) {
            let next = (shown + [name]).joined(separator: ", ")
            guard next.count <= budget else { break }
            shown.append(name)
        }
        if names.count > shown.count { shown.append("and \(names.count - shown.count) more") }
        return opening + shown.joined(separator: ", ") + "."
    }

    /// Changes when the transcript's words or who said them change.
    var transcriptFingerprint: String {
        Self.fingerprint(segments.map { "\($0.speaker)\u{1}\($0.text)" })
    }

    /// Changes when a speaker's name changes.
    var speakerFingerprint: String {
        Self.fingerprint(speakers.sorted { $0.id < $1.id }.map { "\($0.id)\u{1}\($0.name ?? "")\u{1}\($0.origin ?? "")" })
    }

    static func fingerprint(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\u{2}").utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Fixed questions for the speakers the source couldn't name, the ones who said the most
    /// first, at most three. Each quotes their first words, which are in the source as written.
    var speakerQuestions: [ClarificationQuestion] {
        var words: [String: Int] = [:]
        var first: [String: String] = [:]
        for segment in segments {
            words[segment.speaker, default: 0] += segment.text.split(whereSeparator: \.isWhitespace).count
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if first[segment.speaker] == nil, !text.isEmpty { first[segment.speaker] = text }
        }
        let total = max(1, words.values.reduce(0, +))
        var taken = Set(speakers.compactMap { $0.name?.lowercased() })
        var options: [String] = []
        for invitee in invitees.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where options.count < 3 {
            guard !invitee.isEmpty, invitee.count <= 180, taken.insert(invitee.lowercased()).inserted else { continue }
            options.append(invitee)
        }
        return speakingOrder
            .filter { speaker($0).name == nil && (words[$0] ?? 0) >= 20 && Double(words[$0] ?? 0) / Double(total) >= 0.02 }
            .sorted { (words[$0] ?? 0) > (words[$1] ?? 0) }
            .prefix(3)
            .map { id in
                ClarificationQuestion(question: "Wispr Flow didn’t name Speaker \(id). Who is it?",
                                      excerpt: Self.opening(first[id] ?? ""), options: options)
            }
    }

    /// The start of a speaker's first words, cut at a word so it's still found in the source.
    static func opening(_ text: String) -> String {
        guard text.count > 200 else { return text }
        let cut = text.prefix(200)
        guard let space = cut.lastIndex(where: \.isWhitespace) else { return String(cut) }
        return String(cut[..<space])
    }
}

enum MeetingSourceError: LocalizedError, Equatable {
    case formatChanged(String)
    case unreadable(String)
    case notFound
    /// The meeting or its transcript changed while it was being read: settle again.
    case changed

    var errorDescription: String? {
        switch self {
        case .formatChanged(let detail): "Wispr Flow’s data isn’t in the format Note Ferry knows (\(detail)). Meetings won’t be imported until Note Ferry is updated."
        case .unreadable(let detail): "Note Ferry couldn’t read Wispr Flow’s meetings: \(detail)"
        case .notFound: "That meeting is no longer in Wispr Flow."
        case .changed: "The meeting changed while it was being read."
        }
    }
}

/// What Note Ferry needs from an app it imports meetings from. The queue and the note don't
/// know which app a meeting came from.
protocol MeetingSource: AnyObject {
    var id: String { get }
    var displayName: String { get }
    var isInstalled: Bool { get }
    /// A folder whose changes are worth a check sooner than the timer.
    var watchURL: URL? { get }
    /// Throws when the app's data no longer looks as expected.
    func checkFormat() throws
    /// Meetings that ended at or after `date`, deleted ones included so they leave the queue.
    func meetings(endedSince date: Date) throws -> [MeetingCandidate]
    /// Reads a meeting in full, but only if it's still finished and its transcript is still the
    /// one `stamp` describes, before and after the read. Otherwise throws `.changed`.
    func meeting(_ id: String, stamp: String?) throws -> ImportedMeeting
    /// Identifies the current version of a meeting's transcript file, or nil when there is none.
    func stamp(_ id: String) -> String?
}

// MARK: Wispr Flow

/// Reads Wispr Flow's local data, never writing to it: the `Meetings` table in `flow.sqlite`,
/// opened read-only so recent changes in its write-ahead log are seen, and the refined transcript
/// at `meetings/<id>/refined.ndjson`. Its format isn't documented; `checkFormat` fails clearly
/// when it changes.
final class WisprFlowSource: MeetingSource {
    static let sourceID = "wispr-flow"
    let id = WisprFlowSource.sourceID
    let displayName = "Wispr Flow"
    let directory: URL

    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Wispr Flow", isDirectory: true)
    static let requiredColumns: Set<String> = ["id", "title", "createdAt", "modifiedAt", "endedAt", "isDeleted", "finalized"]

    init(directory: URL = WisprFlowSource.defaultDirectory) { self.directory = directory }

    var database: URL { directory.appendingPathComponent("flow.sqlite") }
    var isInstalled: Bool { FileManager.default.fileExists(atPath: database.path) }
    var watchURL: URL? { directory.appendingPathComponent("meetings", isDirectory: true) }
    func transcriptURL(_ id: String) -> URL { directory.appendingPathComponent("meetings/\(id)/refined.ndjson") }

    func checkFormat() throws {
        let columns = try withDatabase { try self.columns($0) }
        let missing = Self.requiredColumns.subtracting(columns)
        guard missing.isEmpty else { throw MeetingSourceError.formatChanged("missing \(missing.sorted().joined(separator: ", "))") }
    }

    func meetings(endedSince date: Date) throws -> [MeetingCandidate] {
        try withDatabase { db in
            let columns = try self.columns(db)
            guard Self.requiredColumns.isSubset(of: columns) else { throw MeetingSourceError.formatChanged("missing columns") }
            let names = ["id", "title", "endedAt", "modifiedAt", "isDeleted"] + Self.readinessColumns.filter(columns.contains)
            let rows = try self.query(db, "SELECT \(names.joined(separator: ", ")) FROM Meetings WHERE endedAt IS NOT NULL AND endedAt >= ?",
                                      [Int64(date.timeIntervalSince1970 * 1000)])
            return rows.compactMap { row -> MeetingCandidate? in
                guard let id = row["id"] as? String, !id.contains("/"), !id.contains(".."), let ended = Self.int(row["endedAt"]) else { return nil }
                var waiting = Self.waitingFor(row)
                let stamp = self.stamp(id)
                if waiting == nil, stamp == nil { waiting = "Wispr Flow’s refined transcript" }
                return MeetingCandidate(id: id, title: row["title"] as? String ?? "", endedAt: Date(timeIntervalSince1970: Double(ended) / 1000),
                                        modifiedAt: Self.date(row["modifiedAt"]), isDeleted: Self.int(row["isDeleted"]) == 1,
                                        waitingFor: waiting, transcriptStamp: stamp)
            }
        }
    }

    /// The columns that say whether a meeting is finished, as many as this version of Wispr Flow has.
    static let readinessColumns = ["finalized", "transcriptReady", "latestRecordingStopSeq", "refinePipelineRanThroughStopSeq", "refineStatus", "modifiedAt"]

    /// Why a meeting row isn't finished yet, or nil when it is.
    static func waitingFor(_ row: [String: Any]) -> String? {
        if int(row["finalized"]) != 1 { return "Wispr Flow to finish the meeting" }
        if row.keys.contains("transcriptReady"), int(row["transcriptReady"]) != 1 { return "Wispr Flow’s transcript" }
        if let latest = int(row["latestRecordingStopSeq"]) {
            // Seen on a paused and resumed meeting: marked finalized while the refined transcript
            // still covered only the part before the pause. An unknown refined-through counts as behind.
            guard let through = int(row["refinePipelineRanThroughStopSeq"]), through >= latest else { return "Wispr Flow to refine the resumed recording" }
        }
        if let status = row["refineStatus"] as? String, status != "complete" { return "Wispr Flow’s refined transcript" }
        return nil
    }

    /// Identifies one version of a transcript file: replaced or rewritten, it changes.
    func stamp(_ id: String) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: transcriptURL(id).path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let file = (attributes[.systemFileNumber] as? NSNumber)?.int64Value ?? 0
        return "\(file)-\(size)-\(modified)"
    }

    func meeting(_ id: String, stamp expected: String?) throws -> ImportedMeeting {
        let wanted = ["id", "title", "createdAt", "endedAt", "isDeleted", "recordedMs", "calendarOccurrenceStartAtUtc",
                      "speakerAssignments", "speakerMap", "participantNames"] + Self.readinessColumns
        func readRow() throws -> [String: Any] {
            try withDatabase { db in
                let columns = try self.columns(db)
                guard let row = try self.query(db, "SELECT \(wanted.filter(columns.contains).joined(separator: ", ")) FROM Meetings WHERE id = ?", [id]).first,
                      Self.int(row["isDeleted"]) != 1 else { throw MeetingSourceError.notFound }
                return row
            }
        }
        // Finished, with the transcript that settled, both before and after reading it.
        let row = try readRow()
        guard Self.waitingFor(row) == nil, let expected, stamp(id) == expected else { throw MeetingSourceError.changed }
        let data = try Data(contentsOf: transcriptURL(id))
        let after = try readRow()
        guard Self.waitingFor(after) == nil, stamp(id) == expected,
              Self.int(after["latestRecordingStopSeq"]) == Self.int(row["latestRecordingStopSeq"]),
              "\(after["modifiedAt"] ?? "")" == "\(row["modifiedAt"] ?? "")" else { throw MeetingSourceError.changed }
        guard let ended = Self.int(row["endedAt"]) else { throw MeetingSourceError.notFound }
        let endedAt = Date(timeIntervalSince1970: Double(ended) / 1000)
        let segments = try Self.segments(data)
        guard !segments.isEmpty else { throw MeetingSourceError.unreadable("the refined transcript has no text yet.") }
        let (startedAt, dateSource) = Self.start(created: Self.date(row["createdAt"]), endedAt: endedAt,
                                                 recordedMs: Self.int(row["recordedMs"]), calendarStartMs: Self.int(row["calendarOccurrenceStartAtUtc"]))
        let ids = Set(segments.map(\.speaker))
        let speakers = Self.speakers(assignments: row["speakerAssignments"] as? String, map: row["speakerMap"] as? String, ids: ids)
        let invitees = (row["participantNames"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String] } ?? []
        let title = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ImportedMeeting(source: Self.sourceID, id: id, title: title.isEmpty ? "Wispr Flow meeting" : title, startedAt: startedAt,
                               dateSource: dateSource, endedAt: endedAt, segments: segments, speakers: speakers, invitees: invitees)
    }

    // MARK: Parsing

    /// The refined transcript: one JSON object per line, `{"speaker": {"id": 1, ...}, "text": ...}`.
    /// Lines that aren't segments (metadata, markers) are skipped; an unreadable line is an error,
    /// so a transcript still being written isn't imported half done.
    static func segments(_ data: Data) throws -> [MeetingSegment] {
        var segments: [MeetingSegment] = []
        for line in data.split(separator: UInt8(ascii: "\n")) where !line.allSatisfy({ $0 == 32 || $0 == 13 }) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                throw MeetingSourceError.unreadable("a line of the refined transcript isn’t complete.")
            }
            guard let text = object["text"] as? String else { continue }
            let speaker: String
            switch (object["speaker"] as? [String: Any])?["id"] ?? object["speaker"] {
            case let number as NSNumber: speaker = number.stringValue
            case let string as String: speaker = string
            default: speaker = "?"
            }
            segments.append(MeetingSegment(speaker: speaker, text: text))
        }
        return segments
    }

    /// Names by who set them, most trusted first: the person's own correction, then Wispr Flow's
    /// guesses. `speakerAssignments` maps a speaker to `{user, consensus, mic, dom, llm}`, each
    /// null or `{name}`; older data has `speakerMap.assignments` pointing into `speakerMap.people`.
    static let trust = ["user", "consensus", "mic", "dom", "llm"]
    static func speakers(assignments: String?, map: String?, ids: Set<String>) -> [MeetingSpeaker] {
        func json(_ text: String?) -> [String: Any] {
            text.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        }
        let direct = json(assignments)
        let mapped = json(map)
        let people = mapped["people"] as? [String: Any] ?? [:]
        let fallback = mapped["assignments"] as? [String: Any] ?? [:]
        func name(_ value: Any?) -> String? {
            let raw: String?
            switch value {
            case let object as [String: Any]: raw = object["name"] as? String
            case let key as String: raw = (people[key] as? [String: Any])?["name"] as? String ?? (people.isEmpty ? key : nil)
            default: raw = nil
            }
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        return ids.sorted { (Int($0) ?? .max, $0) < (Int($1) ?? .max, $1) }.map { id in
            let sources = direct[id] as? [String: Any] ?? fallback[id] as? [String: Any] ?? [:]
            for origin in trust { if let found = name(sources[origin]) { return MeetingSpeaker(id: id, name: found, origin: origin) } }
            return MeetingSpeaker(id: id)
        }
    }

    /// The meeting's start. `createdAt` was the recording start for every meeting checked,
    /// scheduled ones included. A note made ahead of time would have an earlier `createdAt`, so
    /// it's trusted only on the day the recording began (end minus recorded time); otherwise the
    /// calendar start, else that estimate.
    static func start(created: Date?, endedAt: Date, recordedMs: Int64?, calendarStartMs: Int64?) -> (Date, String) {
        let calendar = Calendar(identifier: .gregorian)
        let recordingStart = recordedMs.map { endedAt.addingTimeInterval(-Double($0) / 1000) }
        if let created, created <= endedAt {
            guard let recordingStart else { return (created, "Wispr Flow") }
            if calendar.isDate(created, inSameDayAs: recordingStart) { return (created, "Wispr Flow") }
        }
        if let calendarStartMs {
            let scheduled = Date(timeIntervalSince1970: Double(calendarStartMs) / 1000)
            if recordingStart.map({ calendar.isDate(scheduled, inSameDayAs: $0) }) ?? true { return (scheduled, "the Wispr Flow calendar event") }
        }
        return (recordingStart ?? created ?? endedAt, "Wispr Flow")
    }

    static func int(_ value: Any?) -> Int64? {
        switch value {
        case let number as Int64: number
        case let number as NSNumber: number.int64Value
        case let text as String: Int64(text)
        default: nil
        }
    }

    /// `createdAt` and `modifiedAt` are text such as `2026-12-14 09:01:40.123 -05:00`.
    static func date(_ value: Any?) -> Date? {
        if let number = int(value), !(value is String) { return Date(timeIntervalSince1970: Double(number) / (number > 10_000_000_000 ? 1000 : 1)) }
        guard let text = value as? String else { return nil }
        for format in ["yyyy-MM-dd HH:mm:ss.SSS xxx", "yyyy-MM-dd HH:mm:ss xxx", "yyyy-MM-dd'T'HH:mm:ss.SSSXXX", "yyyy-MM-dd'T'HH:mm:ssXXX"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    // MARK: SQLite

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        guard isInstalled else { throw MeetingSourceError.unreadable("Wispr Flow isn’t installed on this Mac.") }
        var db: OpaquePointer?
        // Read-only, without `immutable`, so committed changes still in the write-ahead log are seen.
        let uri = database.absoluteString + "?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "it couldn’t be opened"
            sqlite3_close(db)
            throw MeetingSourceError.unreadable(message)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3000)
        return try body(db)
    }

    private func columns(_ db: OpaquePointer) throws -> Set<String> {
        let rows = try query(db, "PRAGMA table_info(Meetings)", [])
        guard !rows.isEmpty else { throw MeetingSourceError.formatChanged("no Meetings table") }
        return Set(rows.compactMap { $0["name"] as? String })
    }

    private func query(_ db: OpaquePointer, _ sql: String, _ bindings: [Any]) throws -> [[String: Any]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw MeetingSourceError.unreadable(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            switch value {
            case let number as Int64: sqlite3_bind_int64(statement, Int32(index + 1), number)
            case let text as String: sqlite3_bind_text(statement, Int32(index + 1), text, -1, transient)
            default: sqlite3_bind_null(statement, Int32(index + 1))
            }
        }
        var rows: [[String: Any]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw MeetingSourceError.unreadable(String(cString: sqlite3_errmsg(db))) }
            var row: [String: Any] = [:]
            for column in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, column))
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(statement, column)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(statement, column)
                case SQLITE_TEXT: row[name] = String(cString: sqlite3_column_text(statement, column))
                default: break
                }
            }
            rows.append(row)
        }
        return rows
    }
}

// MARK: Settings

/// Which meeting sources are on. A source imports only meetings that end after it was turned
/// on: there's no backfill.
final class MeetingSourceSettings {
    static let shared = MeetingSourceSettings()
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func enabledSince(_ source: String) -> Date? { defaults.object(forKey: "meetingSource.\(source).enabledSince") as? Date }
    func setEnabled(_ source: String, _ on: Bool, now: Date = Date()) {
        defaults.set(on ? (enabledSince(source) ?? now) : nil, forKey: "meetingSource.\(source).enabledSince")
        if !on { defaults.removeObject(forKey: "meetingSource.\(source).pausedSince") }
    }

    /// Note history went off with the source on. Saved, so it holds across a relaunch.
    func pause(_ source: String, at date: Date = Date()) {
        guard isEnabled(source), pausedSince(source) == nil else { return }
        defaults.set(date, forKey: "meetingSource.\(source).pausedSince")
    }
    func pausedSince(_ source: String) -> Date? { defaults.object(forKey: "meetingSource.\(source).pausedSince") as? Date }
    /// Note history is back: only meetings that end from now on are imported, never ones that
    /// ended while it was off.
    func resume(_ source: String, at date: Date = Date()) {
        guard pausedSince(source) != nil else { return }
        moveCutoff(source, to: date)
        defaults.removeObject(forKey: "meetingSource.\(source).pausedSince")
    }
    func isEnabled(_ source: String) -> Bool { enabledSince(source) != nil }
    /// Imports were paused (note history turned off): meetings that end before `date` are never
    /// imported, so turning history back on doesn't bring in what happened while it was off.
    func moveCutoff(_ source: String, to date: Date) {
        guard let since = enabledSince(source), since < date else { return }
        defaults.set(date, forKey: "meetingSource.\(source).enabledSince")
    }

    /// Notifications name the meeting unless this is off.
    var showTitlesInNotifications: Bool {
        get { defaults.object(forKey: "meetingSource.showTitles") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "meetingSource.showTitles") }
    }
}

// MARK: Queue

/// What Note Ferry remembers about each meeting it has seen, by source and meeting id. No
/// transcript text is kept here: it's read from the source again when needed.
struct MeetingQueueEntry: Codable, Equatable {
    enum State: String, Codable { case waiting, imported, failed }
    var state: State
    var endedAt: Date
    var transcriptStamp: String?
    /// When the transcript was first seen in its current form, to wait for it to settle.
    var stampSeenAt: Date?
    var transcriptFingerprint: String?
    var speakerFingerprint: String?
    var noteID: UUID?
    var detail: String?
    /// Saves that failed in a row, and when to try again.
    var failures: Int?
    var retryAt: Date?
    // Revisions after import (S42). `revisionKey` is the transcript file and meeting row as last
    // imported or reviewed; a different key that holds for `settleTime` is read and compared.
    var revisionKey: String?
    var revisionSeenKey: String?
    var revisionSeenAt: Date?
    /// The fingerprint of a revised source waiting for Update Source: what the note would get.
    var pendingSourceFingerprint: String?
    /// The source and context as imported, to tell whether the person has edited them since.
    var sourceFingerprint: String?
    var contextFingerprint: String?
    var hasPendingRevision: Bool { pendingSourceFingerprint != nil }
}

/// The queue, saved as a small JSON file so it survives quitting.
final class MeetingQueue {
    let url: URL
    private(set) var entries: [String: MeetingQueueEntry]

    init(url: URL) {
        self.url = url
        entries = (try? JSONDecoder().decode([String: MeetingQueueEntry].self, from: Data(contentsOf: url))) ?? [:]
    }

    static func key(_ source: String, _ id: String) -> String { "\(source)/\(id)" }
    subscript(source: String, id: String) -> MeetingQueueEntry? {
        get { entries[Self.key(source, id)] }
        set { entries[Self.key(source, id)] = newValue }
    }

    /// Drops a source's meetings still waiting, when it's turned off. Imported ones stay known,
    /// so turning it on again never imports them twice.
    func dropWaiting(source: String, except kept: Set<String> = []) {
        entries = entries.filter { !($0.key.hasPrefix(source + "/") && $0.value.state == .waiting && !kept.contains($0.key)) }
    }

    func save() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
}

// MARK: Importing

/// Checks each source that's on and imports its newly finished meetings, one note per meeting.
/// A meeting is imported once the source calls it finished and its transcript file has stayed
/// the same for `settleTime`. It never falls back to a live transcript.
final class MeetingImporter {
    struct Imported: Equatable { var noteID: UUID; var title: String }

    let sources: [MeetingSource]
    let settings: MeetingSourceSettings
    let queue: MeetingQueue
    let settleTime: TimeInterval
    /// Makes the note, or finds the one already made for this meeting, so a meeting is never two
    /// notes. Nil when the meeting's note was made before and deleted for good.
    let createNote: (ImportedMeeting) throws -> (id: UUID, isNew: Bool)?
    private(set) var lastError: [String: String] = [:]
    /// Imported meetings that Wispr Flow revised on the last pass (S42), one entry per note.
    private(set) var revised: [Imported] = []
    /// A note's current source and context, for meetings imported before revisions were watched.
    var noteContent: ((UUID) -> (source: String?, context: String)?)?
    /// When the soonest meeting seen on the last pass is due another look: done settling, or
    /// ready to retry a save. Nil when none is.
    private(set) var nextCheck: Date?
    static let revisionWindow: TimeInterval = 14 * 86400
    /// The longest source a note holds, as `LibraryStore.maxTextBytes`.
    static let maxSourceBytes = 400_000

    init(sources: [MeetingSource], settings: MeetingSourceSettings, queue: MeetingQueue, settleTime: TimeInterval = 20,
         createNote: @escaping (ImportedMeeting) throws -> (id: UUID, isNew: Bool)?) {
        self.sources = sources; self.settings = settings; self.queue = queue; self.settleTime = settleTime; self.createNote = createNote
    }

    /// Runs a note's save, or returns false without running it once imports have been turned off.
    typealias SaveGate = (() throws -> Void) throws -> Bool

    /// One pass over every source that's on. Returns the notes it made. Each save goes through
    /// `gate`, so turning imports off stops them between meetings and never mid-save.
    @discardableResult
    func reconcile(now: Date = Date(), gate: SaveGate? = nil) -> [Imported] {
        var made: [Imported] = []
        nextCheck = nil
        revised = []
        for source in sources {
            guard let since = settings.enabledSince(source.id) else { continue }
            guard source.isInstalled else { lastError[source.id] = nil; continue }
            var problem: String?
            do {
                try source.checkFormat()
                // Imported meetings are watched for revisions for two weeks, even from before a
                // cutoff that moved; only meetings ending after the cutoff are imported.
                let candidates = try source.meetings(endedSince: min(since, now.addingTimeInterval(-Self.revisionWindow))).filter {
                    $0.endedAt >= since || queue[source.id, $0.id]?.state == .imported
                }
                // A waiting meeting no longer listed (its row gone, or no longer ended) starts over
                // if it comes back, and isn't waited on meanwhile.
                queue.dropWaiting(source: source.id, except: Set(candidates.map { MeetingQueue.key(source.id, $0.id) }))
                for candidate in candidates {
                    // One meeting's problem never holds up the others.
                    do { if let note = try step(source, candidate, now: now, gate: gate) { made.append(note) } }
                    catch let error as MeetingSourceError where error != .notFound {
                        if case .formatChanged = error { throw error }
                        problem = error.localizedDescription
                    } catch {
                        problem = "Note Ferry couldn’t read a Wispr Flow transcript. It will try again."
                    }
                    if let entry = queue[source.id, candidate.id] {
                        var due: Date?
                        if entry.state == .waiting, let seen = entry.stampSeenAt { due = max(seen.addingTimeInterval(settleTime), entry.retryAt ?? .distantPast) }
                        if entry.state == .imported, let seen = entry.revisionSeenAt { due = seen.addingTimeInterval(settleTime) }
                        if let due { nextCheck = min(nextCheck ?? due, due) }
                    }
                }
            } catch {
                problem = error.localizedDescription
            }
            let failed = queue.entries.filter { $0.key.hasPrefix(source.id + "/") && $0.value.state == .failed }.count
            if problem == nil, failed > 0 {
                problem = failed == 1 ? "One meeting couldn’t be imported because it’s too long." : "\(failed) meetings couldn’t be imported because they’re too long."
            }
            lastError[source.id] = problem
        }
        try? queue.save()
        return made
    }

    private func step(_ source: MeetingSource, _ candidate: MeetingCandidate, now: Date, gate: SaveGate?) throws -> Imported? {
        var entry = queue[source.id, candidate.id] ?? MeetingQueueEntry(state: .waiting, endedAt: candidate.endedAt)
        if entry.state == .imported { try watchRevision(source, candidate, &entry, now: now); return nil }
        guard entry.state == .waiting else { return nil }
        if candidate.isDeleted { queue[source.id, candidate.id] = nil; return nil }
        entry.endedAt = candidate.endedAt
        guard candidate.waitingFor == nil else {
            entry.detail = "Waiting for \(candidate.waitingFor!)."; entry.stampSeenAt = nil; entry.transcriptStamp = nil
            queue[source.id, candidate.id] = entry
            return nil
        }
        // The transcript has to look the same across checks at least `settleTime` apart.
        if entry.transcriptStamp != candidate.transcriptStamp || entry.stampSeenAt == nil {
            entry.transcriptStamp = candidate.transcriptStamp; entry.stampSeenAt = now
            entry.detail = "Waiting for the transcript to settle."
            queue[source.id, candidate.id] = entry
            return nil
        }
        guard now.timeIntervalSince(entry.stampSeenAt!) >= settleTime, entry.retryAt.map({ now >= $0 }) ?? true else {
            queue[source.id, candidate.id] = entry; return nil
        }
        let meeting: ImportedMeeting
        do { meeting = try source.meeting(candidate.id, stamp: entry.transcriptStamp) }
        catch MeetingSourceError.notFound { queue[source.id, candidate.id] = nil; return nil }
        catch {
            // Changed, possibly mid-write, or briefly unreadable: settle again from the start.
            entry.detail = "Waiting for the transcript to settle."; entry.stampSeenAt = nil; entry.transcriptStamp = nil
            queue[source.id, candidate.id] = entry
            throw error
        }
        guard meeting.sourceText.utf8.count <= Self.maxSourceBytes else {
            // It will never fit in a note: say so instead of trying forever.
            entry.state = .failed; entry.detail = "Too long to import."
            queue[source.id, candidate.id] = entry
            return nil
        }
        do {
            var note: (id: UUID, isNew: Bool)?
            let save = { note = try self.createNote(meeting) }
            if let gate { guard try gate(save) else { return nil } } else { try save() }
            entry.state = .imported; entry.noteID = note?.id; entry.detail = nil; entry.failures = nil; entry.retryAt = nil
            entry.transcriptFingerprint = meeting.transcriptFingerprint; entry.speakerFingerprint = meeting.speakerFingerprint
            entry.revisionKey = Self.revisionKey(candidate)
            entry.sourceFingerprint = ImportedMeeting.fingerprint([meeting.sourceText])
            entry.contextFingerprint = ImportedMeeting.fingerprint([meeting.context])
            queue[source.id, candidate.id] = entry
            guard let note, note.isNew else { return nil }
            return Imported(noteID: note.id, title: meeting.title)
        } catch {
            // Maybe a full or busy disk: wait and try again, longer each time, up to an hour.
            let failures = (entry.failures ?? 0) + 1
            entry.failures = failures
            entry.retryAt = now.addingTimeInterval(min(3600, 30 * pow(2, Double(failures - 1))))
            entry.detail = "Couldn’t save the note. Trying again later."
            queue[source.id, candidate.id] = entry
            throw MeetingSourceError.unreadable("a note couldn’t be saved. Note Ferry will try again.")
        }
    }

    // MARK: Revisions (S42)

    /// The transcript file together with the meeting's row: a speaker renamed in Wispr Flow
    /// changes the row, not the file.
    static func revisionKey(_ candidate: MeetingCandidate) -> String {
        "\(candidate.transcriptStamp ?? "")|\(candidate.modifiedAt?.timeIntervalSince1970 ?? 0)"
    }

    /// Watches an imported meeting for a revised transcript or new speaker names. A change has to
    /// hold for `settleTime`, then the meeting is read and compared with what the note got, so an
    /// edit elsewhere in the row (a title, Wispr Flow's own notes) doesn't count. Matched by meeting
    /// id only, and only for two weeks after the meeting; a revision already offered stays offered.
    private func watchRevision(_ source: MeetingSource, _ candidate: MeetingCandidate, _ entry: inout MeetingQueueEntry, now: Date) throws {
        defer { queue[source.id, candidate.id] = entry }
        guard entry.noteID != nil, !candidate.isDeleted, candidate.waitingFor == nil,
              candidate.endedAt >= now.addingTimeInterval(-Self.revisionWindow) else { entry.revisionSeenAt = nil; return }
        let key = Self.revisionKey(candidate)
        // Imported before revisions were watched: no key yet, so the first settled look compares.
        guard key != entry.revisionKey else { entry.revisionSeenKey = nil; entry.revisionSeenAt = nil; return }
        guard entry.revisionSeenKey == key, let seen = entry.revisionSeenAt else {
            entry.revisionSeenKey = key; entry.revisionSeenAt = now; return
        }
        guard now.timeIntervalSince(seen) >= settleTime else { return }
        let meeting: ImportedMeeting
        do { meeting = try source.meeting(candidate.id, stamp: candidate.transcriptStamp) }
        catch MeetingSourceError.notFound { entry.revisionSeenAt = nil; return }
        catch { entry.revisionSeenKey = nil; entry.revisionSeenAt = nil; throw error }
        entry.revisionKey = key; entry.revisionSeenKey = nil; entry.revisionSeenAt = nil
        let incoming = ImportedMeeting.fingerprint([meeting.sourceText])
        let same: Bool
        if let imported = entry.sourceFingerprint { same = incoming == imported }
        else {
            // Imported before source fingerprints were kept (S41). The note's own source, when it
            // already matches, settles it; otherwise compare what was kept then. The context's
            // original isn't known, so it's only adopted when the note's matches, else kept.
            let note = entry.noteID.flatMap { noteContent?($0) }
            same = note?.source.map { ImportedMeeting.fingerprint([$0]) == incoming } == true
                || (meeting.transcriptFingerprint == entry.transcriptFingerprint && meeting.speakerFingerprint == entry.speakerFingerprint)
            if same { entry.sourceFingerprint = incoming }
            if let context = note?.context, context == meeting.context { entry.contextFingerprint = ImportedMeeting.fingerprint([context]) }
        }
        if same { entry.pendingSourceFingerprint = nil; return }
        if entry.pendingSourceFingerprint != incoming, let noteID = entry.noteID { revised.append(Imported(noteID: noteID, title: meeting.title)) }
        entry.pendingSourceFingerprint = incoming
    }

    /// The imported meeting behind a note, if Wispr Flow has revised it since.
    func pendingRevision(noteID: UUID) -> (source: String, id: String)? {
        for (key, entry) in queue.entries where entry.noteID == noteID && entry.hasPendingRevision {
            guard let slash = key.firstIndex(of: "/") else { continue }
            return (String(key[..<slash]), String(key[key.index(after: slash)...]))
        }
        return nil
    }

    /// The revision a note's Update Source would apply, to confirm against later.
    func pendingToken(noteID: UUID) -> String? {
        queue.entries.values.first { $0.noteID == noteID && $0.hasPendingRevision }?.pendingSourceFingerprint
    }

    /// Update Source: reads the meeting again and hands it to `apply`, which replaces the note's
    /// source, only if it's still the revision that was offered (`token`). A newer or reverted
    /// one clears the offer and throws `.changed`: it's offered again once it settles.
    func applyRevision(source sourceID: String, id: String, token: String, apply: (ImportedMeeting, _ entry: MeetingQueueEntry) throws -> Void) throws {
        guard let source = sources.first(where: { $0.id == sourceID }), var entry = queue[sourceID, id],
              entry.pendingSourceFingerprint == token else { throw MeetingSourceError.changed }
        guard let stamp = source.stamp(id) else { throw MeetingSourceError.notFound }
        let meeting = try source.meeting(id, stamp: stamp)
        guard ImportedMeeting.fingerprint([meeting.sourceText]) == token else {
            entry.pendingSourceFingerprint = nil; entry.revisionKey = nil
            queue[sourceID, id] = entry
            try? queue.save()
            throw MeetingSourceError.changed
        }
        try apply(meeting, entry)
        entry.transcriptStamp = stamp
        entry.transcriptFingerprint = meeting.transcriptFingerprint; entry.speakerFingerprint = meeting.speakerFingerprint
        entry.sourceFingerprint = token
        entry.contextFingerprint = ImportedMeeting.fingerprint([meeting.context])
        entry.pendingSourceFingerprint = nil
        queue[sourceID, id] = entry
        try? queue.save()
    }

}
