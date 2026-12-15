import CoreData
import Foundation

/// A saved note, read out of the store as a value. The UI and tests never hold managed objects.
struct LibraryNote: Equatable {
    enum Kind: String { case summary, format }
    enum Status: String { case draft, interviewing, readyToSummarize, summarized, failed }

    var id: UUID
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    var meetingDate: Date?
    var meetingDateSource: String?
    var meetingTimeZone: String?
    var kind: Kind
    var status: Status
    var contextText: String
    var revisionID: UUID?
    var parentRevisionID: UUID?
    var recentRevisionIDs: [UUID]
    var sourceRevisionID: UUID?
    var summarySourceRevisionID: UUID?
    var interviewJSON: String?
    var summaryJSON: String?
    var generatedMarkdown: String?
    var bodyMarkdown: String
    var providerID: String?
    var model: String?
    var usageJSON: String?
    var importSource: String?
    var importID: String?
    var hasSource: Bool
    var folderID: UUID?

    /// The date shown beside the note and used for its title prefix.
    var date: Date { meetingDate ?? createdAt }

    /// The full title, read from the first heading of the body, as stored (date prefix included).
    var title: String { NoteMarkdownTitle.title(of: bodyMarkdown, fallbackDate: date) }

    /// The title for list rows: the date prefix is left off because the date is shown beside it.
    var listTitle: String { NoteMarkdownTitle.withoutDatePrefix(title) }

    /// The note has a Summary state: a summary or formatted text was made, even if its body was
    /// since cleared by hand.
    var hasResult: Bool { !bodyMarkdown.isEmpty || generatedMarkdown != nil }

    /// The body differs from the latest generated baseline, so Summarize again warns first.
    var isEditedSinceGenerated: Bool { generatedMarkdown.map { $0 != bodyMarkdown } ?? false }

    /// The source or context changed after the summary was made from it.
    var summaryMayBeOutOfDate: Bool {
        guard let summarySourceRevisionID else { return false }
        return summarySourceRevisionID != sourceRevisionID
    }

    /// An untouched draft: no text, and no summary or formatted text was ever made. Only such a
    /// note is removed when it's left (a summary emptied by hand is still a note).
    var isEmpty: Bool {
        !hasResult && !hasSource && bodyMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && contextText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && summaryJSON == nil
    }
}

/// A source as this Mac holds it. A purged source keeps its ids and purge date, with no text.
struct LibrarySource: Equatable {
    var sourceID: UUID
    var noteID: UUID
    var text: String?
    /// The context that went with this source when it was saved.
    var contextText: String?
    var sourceRevisionID: UUID?
    var createdAt: Date
    var discardedAt: Date?
    var purgedAt: Date?
}

struct LibraryFolder: Equatable {
    var id: UUID
    var name: String
    var sortIndex: Int
}

/// What a successful summarizer run hands to the store. It names the note revision it was
/// started from, so a result for a note that changed while it ran is held, never applied.
struct SummaryResult {
    var summaryJSON: String
    var markdown: String
    var providerID: String
    var model: String?
    var usageJSON: String?
    var startedFromRevision: UUID?
    /// The source revision the summary was made from, when that's older than the note's source:
    /// a held summary applied after the source changed. The note then shows it may be out of date.
    var madeFromSourceRevision: UUID? = nil
}

/// Everything Undo Summarize needs to put a note back the way it was.
struct SummaryUndo: Equatable {
    var previous: LibraryNote
    var discardedSourceID: UUID?
    /// The note's source revision right after the summary. A later source edit makes the undo stale.
    var sourceRevisionAfter: UUID?
}

enum LibraryError: LocalizedError, Equatable {
    case noteNotFound
    case folderNotFound
    case sourceNotFound
    case staleRevision(current: UUID?)
    case sourceNoLongerKept
    case nothingToFormat
    case tooLarge
    /// A meeting imported before whose note was deleted for good.
    case importedBefore
    /// Update Source would replace a source the person edited: confirm first.
    case sourceEditedSinceImport
    case sourceChangedSinceSummary

    var errorDescription: String? {
        switch self {
        case .noteNotFound: return "This note is no longer in your library."
        case .folderNotFound: return "This folder is no longer in your library."
        case .sourceNotFound: return "This source is no longer kept."
        case .staleRevision: return "This note changed since that started. Nothing was replaced."
        case .sourceNoLongerKept: return "Source no longer kept. Paste a new source to summarize again."
        case .nothingToFormat: return "There’s no source to format."
        case .tooLarge: return "This text is larger than 400 KB. Nothing was saved."
        case .importedBefore: return "This meeting was imported before and its note was deleted."
        case .sourceEditedSinceImport: return "You’ve edited this note’s source since it was imported."
        case .sourceChangedSinceSummary: return "The source changed after that summary, so it can’t be undone. Nothing was changed."
        }
    }
}

enum NoteMarkdownTitle {
    /// The first heading of the body; a note with no heading shows its first line, or its date when empty.
    static func title(of markdown: String, fallbackDate: Date, timeZone: TimeZone = .current) -> String {
        var firstLine: String?
        for raw in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if let range = line.range(of: "^#{1,6} +", options: .regularExpression) {
                let heading = line[range.upperBound...].replacingOccurrences(of: " +#+$", with: "", options: .regularExpression)
                let text = unescape(heading.trimmingCharacters(in: .whitespaces))
                if !text.isEmpty { return text }
            }
            if firstLine == nil { firstLine = unescape(line) }
        }
        if let firstLine { return firstLine }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium; formatter.timeStyle = .none; formatter.timeZone = timeZone
        return formatter.string(from: fallbackDate)
    }

    static func withoutDatePrefix(_ title: String) -> String {
        NoteTitle.hasDatePrefix(title) ? String(title.dropFirst(9)) : title
    }

    private static func unescape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\\\([\\\\`*_\\[\\]<>~|&#+\\-=.)!])", with: "$1", options: .regularExpression)
    }
}

/// The local note library. Two SQLite stores: Library (notes, folders, export records; mirrored to
/// iCloud from 3.1) and Device (sources and Apple Notes links, never synced). Every call runs on
/// the store's own background queue, so saves never block the main thread, and every write is a
/// single Core Data save: either all of it lands or none of it does, and a failed save is rolled
/// back so a half-written note never replaces a good one.
final class LibraryStore {
    static let retention: TimeInterval = 30 * 24 * 60 * 60
    static let recentRevisionLimit = 20
    static let maxTextBytes = 400_000

    let directory: URL?
    private let container: NSPersistentContainer
    private let context: NSManagedObjectContext

    /// The default location, in Application Support.
    static func defaultDirectory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return base.appendingPathComponent("Note Ferry", isDirectory: true).appendingPathComponent("Library", isDirectory: true)
    }

    /// Opens or creates the library in `directory`. Pass nil for an in-memory library (tests, history off).
    /// An older library is upgraded by Core Data's lightweight migration, from the copy of its
    /// model that Core Data keeps in each store (tested with a version 1 library).
    init(directory: URL?) throws {
        self.directory = directory
        container = NSPersistentContainer(name: "NoteFerryLibrary", managedObjectModel: LibraryModel.shared)
        var descriptions: [NSPersistentStoreDescription] = []
        for (configuration, file) in [(LibraryModel.libraryConfiguration, "Library.sqlite"), (LibraryModel.deviceConfiguration, "Device.sqlite")] {
            let description: NSPersistentStoreDescription
            if let directory {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                description = NSPersistentStoreDescription(url: directory.appendingPathComponent(file))
            } else {
                description = NSPersistentStoreDescription(url: URL(fileURLWithPath: "/dev/null").appendingPathComponent(file))
                description.type = NSInMemoryStoreType
            }
            description.configuration = configuration
            description.shouldAddStoreAsynchronously = false
            description.shouldMigrateStoreAutomatically = true
            description.shouldInferMappingModelAutomatically = true
            // History tracking now, so 3.1's CloudKit mirroring can start without a store change.
            description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            descriptions.append(description)
        }
        container.persistentStoreDescriptions = descriptions
        var loadError: Error?
        container.loadPersistentStores { _, error in if let error { loadError = error } }
        if let loadError { throw loadError }
        context = container.newBackgroundContext()
        context.mergePolicy = NSMergePolicy.error
        context.undoManager = nil
    }

    // MARK: Reading

    func note(_ id: UUID) throws -> LibraryNote {
        try perform { try self.snapshot(self.fetchNote(id)) }
    }

    enum Section: Hashable { case all, readyToSummarize, folder(UUID), recentlyDeleted }

    /// Notes in a sidebar section, newest first. Search matches the title and body; with
    /// `includeSource` it also matches kept source text on this Mac.
    func notes(in section: Section, matching query: String = "", includeSource: Bool = false) throws -> [LibraryNote] {
        try perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "Note")
            var predicates: [NSPredicate] = []
            switch section {
            case .all: predicates.append(NSPredicate(format: "deletedAt == nil"))
            case .readyToSummarize: predicates.append(NSPredicate(format: "deletedAt == nil AND hasSource == YES AND summaryJSON == nil AND kind == %@", LibraryNote.Kind.summary.rawValue))
            case .folder(let id): predicates.append(NSPredicate(format: "deletedAt == nil AND folder.id == %@", id as CVarArg))
            case .recentlyDeleted: predicates.append(NSPredicate(format: "deletedAt != nil"))
            }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                var matches = [NSPredicate(format: "bodyMarkdown CONTAINS[cd] %@", trimmed)]
                if includeSource {
                    let ids = try self.activeSources(matching: trimmed).map(\.noteID)
                    if !ids.isEmpty { matches.append(NSPredicate(format: "id IN %@", ids)) }
                }
                predicates.append(NSCompoundPredicate(orPredicateWithSubpredicates: matches))
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            request.sortDescriptors = [NSSortDescriptor(key: "sortDate", ascending: false), NSSortDescriptor(key: "createdAt", ascending: false)]
            return try self.context.fetch(request).map(self.snapshot)
        }
    }

    /// The active source for a note on this Mac: not discarded and not purged.
    func source(for noteID: UUID) throws -> LibrarySource? {
        try perform { try self.activeSourceObject(for: noteID).map(self.sourceSnapshot) }
    }

    /// Sources waiting out their 30 days in Recently Deleted, newest first.
    func discardedSources() throws -> [LibrarySource] {
        try perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SourceRecord")
            request.predicate = NSPredicate(format: "discardedAt != nil AND purgedAt == nil")
            request.sortDescriptors = [NSSortDescriptor(key: "discardedAt", ascending: false)]
            return try self.context.fetch(request).map(self.sourceSnapshot)
        }
    }

    /// Every source record for a note, tombstones included. For tests and the purge tombstones 3.1 syncs.
    func sourceRecords(for noteID: UUID) throws -> [LibrarySource] {
        try perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SourceRecord")
            request.predicate = NSPredicate(format: "noteID == %@", noteID as CVarArg)
            request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
            return try self.context.fetch(request).map(self.sourceSnapshot)
        }
    }

    func folders() throws -> [LibraryFolder] {
        try perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "Folder")
            request.sortDescriptors = [NSSortDescriptor(key: "sortIndex", ascending: true), NSSortDescriptor(key: "name", ascending: true)]
            return try self.context.fetch(request).map(self.folderSnapshot)
        }
    }

    // MARK: Notes

    /// Adds an empty note, at the top of `folderID` when given (⌘N).
    @discardableResult
    func createNote(kind: LibraryNote.Kind = .summary, folderID: UUID? = nil, now: Date = Date()) throws -> LibraryNote {
        try write {
            let note = NSEntityDescription.insertNewObject(forEntityName: "Note", into: self.context)
            note.setValue(UUID(), forKey: "id")
            note.setValue(now, forKey: "createdAt")
            note.setValue(now, forKey: "sortDate")
            note.setValue(kind.rawValue, forKey: "kind")
            note.setValue(LibraryNote.Status.draft.rawValue, forKey: "status")
            note.setValue("", forKey: "bodyMarkdown")
            if let folderID { note.setValue(try self.fetchFolder(folderID), forKey: "folder") }
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Saves the source and context. The source revision changes only when either really changed,
    /// so moving a note or editing its summary never marks the source changed.
    @discardableResult
    func saveSource(_ noteID: UUID, text: String, context contextText: String, now: Date = Date()) throws -> LibraryNote {
        guard text.utf8.count <= Self.maxTextBytes, contextText.utf8.count <= Self.maxTextBytes else { throw LibraryError.tooLarge }
        return try write {
            let note = try self.fetchNote(noteID)
            return try self.writeSource(note, noteID: noteID, text: text, context: contextText, now: now)
        }
    }

    /// The body of a source save, inside a write.
    private func writeSource(_ note: NSManagedObject, noteID: UUID, text: String, context contextText: String, now: Date) throws -> NSManagedObject {
        do {
            let active = try self.activeSourceObject(for: noteID)
            let oldText = active?.value(forKey: "sourceText") as? String ?? ""
            let oldContext = note.value(forKey: "contextText") as? String ?? ""
            guard oldText != text || oldContext != contextText else { return note }
            let sourceRevision = UUID()
            if text.isEmpty {
                if let active { self.context.delete(active) }
            } else {
                let record = active ?? self.insertSource(noteID: noteID, now: now)
                record.setValue(text, forKey: "sourceText")
                record.setValue(contextText, forKey: "contextText")
                record.setValue(sourceRevision, forKey: "sourceRevisionID")
            }
            note.setValue(contextText, forKey: "contextText")
            note.setValue(sourceRevision, forKey: "sourceRevisionID")
            note.setValue(!text.isEmpty, forKey: "hasSource")
            if note.value(forKey: "summaryJSON") == nil, LibraryNote.Status(rawValue: note.value(forKey: "status") as? String ?? "") != .interviewing {
                let status: LibraryNote.Status = text.isEmpty ? .draft : .readyToSummarize
                note.setValue(status.rawValue, forKey: "status")
            }
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Update Source (S42), checked and saved in one transaction: the note must be the live note
    /// for this meeting, and its source and context are compared with what was imported right
    /// before they're replaced. An edited source throws `sourceEditedSinceImport` unless
    /// `replacingEdits`; an edited context is kept. The summary isn't touched.
    @discardableResult
    func updateSource(_ noteID: UUID, from meeting: ImportedMeeting, importedSource: String?, importedContext: String?,
                      replacingEdits: Bool, expectedRevision: UUID? = nil, now: Date = Date()) throws -> LibraryNote {
        guard meeting.sourceText.utf8.count <= Self.maxTextBytes, meeting.context.utf8.count <= Self.maxTextBytes else { throw LibraryError.tooLarge }
        return try write {
            let note = try self.fetchNote(noteID)
            guard note.value(forKey: "deletedAt") == nil, note.value(forKey: "importSource") as? String == meeting.source,
                  note.value(forKey: "importID") as? String == meeting.id else { throw LibraryError.noteNotFound }
            // The note as it was when the person chose Update Source (and approved replacing it).
            try self.check(note, expectedRevision)
            let current = try self.activeSourceObject(for: noteID)?.value(forKey: "sourceText") as? String
            if !replacingEdits, let current, ImportedMeeting.fingerprint([current]) != importedSource { throw LibraryError.sourceEditedSinceImport }
            let context = note.value(forKey: "contextText") as? String ?? ""
            let keepContext = ImportedMeeting.fingerprint([context]) != importedContext
            return try self.writeSource(note, noteID: noteID, text: meeting.sourceText, context: keepContext ? context : meeting.context, now: now)
        }
    }

    /// A meeting from another app (S41), made in one save. A note already made for the same
    /// source and meeting id, even one in Recently Deleted, is returned instead, so a meeting
    /// never becomes two notes. `questions` are asked before anything goes to a model.
    func importMeeting(source: String, id importID: String, text: String, context contextText: String, date: Date, dateSource: String,
                       questions: [ClarificationQuestion], provider: SummaryProvider, folderID: UUID? = nil,
                       timeZone: TimeZone = .current, now: Date = Date()) throws -> (note: LibraryNote, isNew: Bool) {
        guard !text.isEmpty, text.utf8.count <= Self.maxTextBytes, contextText.utf8.count <= Self.maxTextBytes else { throw LibraryError.tooLarge }
        return try perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "Note")
            request.predicate = NSPredicate(format: "importSource == %@ AND importID == %@", source, importID)
            request.fetchLimit = 1
            if let existing = try self.context.fetch(request).first { return (try self.snapshot(existing), false) }
            // Imported before and deleted for good: it stays deleted.
            let key = "\(source)/\(importID)"
            let receipts = NSFetchRequest<NSManagedObject>(entityName: "ImportReceipt")
            receipts.predicate = NSPredicate(format: "importKey == %@", key)
            receipts.fetchLimit = 1
            if try self.context.fetch(receipts).first != nil { throw LibraryError.importedBefore }
            let note = NSEntityDescription.insertNewObject(forEntityName: "Note", into: self.context)
            let noteID = UUID(), sourceRevision = UUID()
            let receipt = NSEntityDescription.insertNewObject(forEntityName: "ImportReceipt", into: self.context)
            receipt.setValue(key, forKey: "importKey")
            receipt.setValue(noteID, forKey: "noteID")
            receipt.setValue(now, forKey: "createdAt")
            note.setValue(noteID, forKey: "id")
            note.setValue(now, forKey: "createdAt")
            note.setValue(date, forKey: "sortDate")
            note.setValue(date, forKey: "meetingDate")
            note.setValue(dateSource, forKey: "meetingDateSource")
            note.setValue(timeZone.identifier, forKey: "meetingTimeZone")
            note.setValue(LibraryNote.Kind.summary.rawValue, forKey: "kind")
            note.setValue("", forKey: "bodyMarkdown")
            note.setValue(source, forKey: "importSource")
            note.setValue(importID, forKey: "importID")
            note.setValue(contextText, forKey: "contextText")
            note.setValue(sourceRevision, forKey: "sourceRevisionID")
            note.setValue(true, forKey: "hasSource")
            if let folderID { note.setValue(try self.fetchFolder(folderID), forKey: "folder") }
            let record = self.insertSource(noteID: noteID, now: now)
            record.setValue(text, forKey: "sourceText")
            record.setValue(contextText, forKey: "contextText")
            record.setValue(sourceRevision, forKey: "sourceRevisionID")
            var status = LibraryNote.Status.readyToSummarize
            if !questions.isEmpty {
                var progress = InterviewProgress(provider: provider.rawValue, sourceRevisionID: sourceRevision)
                progress.pending = questions.map { Clarification(id: UUID().uuidString, question: $0, answer: "") }
                progress.round = 1
                progress.drafts = Array(repeating: "", count: questions.count)
                progress.selectedOptions = Array(repeating: nil, count: questions.count)
                note.setValue(progress.json(), forKey: "interviewJSON")
                status = .interviewing
            }
            note.setValue(status.rawValue, forKey: "status")
            self.bumpRevision(note, now: now)
            do { try self.save() } catch { self.context.rollback(); throw error }
            return (try self.snapshot(note), true)
        }
    }

    /// Saves only the note's own context, from the Context view. The source stays as it is,
    /// kept or not, and a summary made before the change shows as possibly out of date.
    @discardableResult
    func saveContext(_ noteID: UUID, _ contextText: String, now: Date = Date()) throws -> LibraryNote {
        guard contextText.utf8.count <= Self.maxTextBytes else { throw LibraryError.tooLarge }
        return try write {
            let note = try self.fetchNote(noteID)
            guard (note.value(forKey: "contextText") as? String ?? "") != contextText else { return note }
            let sourceRevision = UUID()
            if let active = try self.activeSourceObject(for: noteID) {
                active.setValue(contextText, forKey: "contextText")
                active.setValue(sourceRevision, forKey: "sourceRevisionID")
            }
            note.setValue(contextText, forKey: "contextText")
            note.setValue(sourceRevision, forKey: "sourceRevisionID")
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Saves the editable note body. With `expectedRevision`, a body written against an older
    /// revision is refused rather than overwriting an edit it hasn't seen.
    @discardableResult
    func saveBody(_ noteID: UUID, markdown: String, expectedRevision: UUID? = nil, now: Date = Date()) throws -> LibraryNote {
        guard markdown.utf8.count <= Self.maxTextBytes else { throw LibraryError.tooLarge }
        return try write {
            let note = try self.fetchNote(noteID)
            try self.check(note, expectedRevision)
            guard (note.value(forKey: "bodyMarkdown") as? String ?? "") != markdown else { return note }
            note.setValue(markdown, forKey: "bodyMarkdown")
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Saves interview progress as it happens: rounds, draft answers, chosen options and the current question.
    /// With `markingSourceChanged`, answers changed after a summary used them: in the same write,
    /// the summary is marked as possibly out of date, as a source edit would. Answers that were
    /// about the current source stay so, so summarizing with them doesn't ask about the source.
    @discardableResult
    func saveInterview(_ noteID: UUID, json: String?, markingSourceChanged: Bool = false, now: Date = Date()) throws -> LibraryNote {
        try write {
            let note = try self.fetchNote(noteID)
            guard note.value(forKey: "interviewJSON") as? String != json else { return note }
            var json = json
            if markingSourceChanged, note.value(forKey: "summaryJSON") != nil {
                let oldRevision = note.value(forKey: "sourceRevisionID") as? UUID
                let sourceRevision = UUID()
                let stored = InterviewProgress.decode(note.value(forKey: "interviewJSON") as? String)
                if var progress = InterviewProgress.decode(json), stored?.sourceRevisionID == oldRevision {
                    progress.sourceRevisionID = sourceRevision
                    json = progress.json()
                }
                try self.activeSourceObject(for: noteID)?.setValue(sourceRevision, forKey: "sourceRevisionID")
                note.setValue(sourceRevision, forKey: "sourceRevisionID")
            }
            note.setValue(json, forKey: "interviewJSON")
            if json != nil, note.value(forKey: "summaryJSON") == nil { note.setValue(LibraryNote.Status.interviewing.rawValue, forKey: "status") }
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Fixes the note's date when a summary starts. It sets the date only when the note has none,
    /// so an imported date or one set by an earlier summary is never overwritten.
    @discardableResult
    func setMeetingDateIfAbsent(_ noteID: UUID, date: Date, source: String, timeZone: TimeZone = .current, now: Date = Date()) throws -> LibraryNote {
        try write {
            let note = try self.fetchNote(noteID)
            guard note.value(forKey: "meetingDate") == nil else { return note }
            note.setValue(date, forKey: "meetingDate")
            note.setValue(source, forKey: "meetingDateSource")
            note.setValue(timeZone.identifier, forKey: "meetingTimeZone")
            note.setValue(date, forKey: "sortDate")
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Sets the note's date on purpose: an import's recording or calendar start, or a correction.
    /// Summarizing never calls this; it uses `setMeetingDateIfAbsent`.
    @discardableResult
    func setMeetingDate(_ noteID: UUID, date: Date, source: String, timeZone: TimeZone = .current, now: Date = Date()) throws -> LibraryNote {
        try write {
            let note = try self.fetchNote(noteID)
            note.setValue(date, forKey: "meetingDate")
            note.setValue(source, forKey: "meetingDateSource")
            note.setValue(timeZone.identifier, forKey: "meetingTimeZone")
            note.setValue(date, forKey: "sortDate")
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Applies a successful summary in one save: the summary JSON and generated Markdown become the
    /// new baseline, the body is replaced, and with Keep source text off the source moves to
    /// Recently Deleted. Returns what Undo Summarize needs.
    @discardableResult
    func applySummary(_ noteID: UUID, _ result: SummaryResult, keepSourceText: Bool, now: Date = Date()) throws -> SummaryUndo {
        guard result.markdown.utf8.count <= Self.maxTextBytes else { throw LibraryError.tooLarge }
        return try perform {
            let note = try self.fetchNote(noteID)
            let previous = try self.snapshot(note)
            try self.check(note, result.startedFromRevision)
            var discarded: UUID?
            do {
                note.setValue(LibraryNote.Kind.summary.rawValue, forKey: "kind")
                note.setValue(result.summaryJSON, forKey: "summaryJSON")
                note.setValue(result.markdown, forKey: "generatedMarkdown")
                note.setValue(result.markdown, forKey: "bodyMarkdown")
                note.setValue(result.providerID, forKey: "providerID")
                note.setValue(result.model, forKey: "model")
                note.setValue(result.usageJSON, forKey: "usageJSON")
                note.setValue(result.madeFromSourceRevision ?? note.value(forKey: "sourceRevisionID"), forKey: "summarySourceRevisionID")
                note.setValue(LibraryNote.Status.summarized.rawValue, forKey: "status")
                if !keepSourceText, let active = try self.activeSourceObject(for: noteID) {
                    active.setValue(now, forKey: "discardedAt")
                    discarded = active.value(forKey: "sourceID") as? UUID
                    note.setValue(false, forKey: "hasSource")
                    self.removeInterviewExcerpts(note)
                }
                self.bumpRevision(note, now: now)
                try self.save()
            } catch { self.context.rollback(); throw error }
            return SummaryUndo(previous: previous, discardedSourceID: discarded,
                               sourceRevisionAfter: note.value(forKey: "sourceRevisionID") as? UUID)
        }
    }

    /// Format only keeps its input as the note body, because that is the result.
    @discardableResult
    func applyFormat(_ noteID: UUID, keepSourceText: Bool, now: Date = Date()) throws -> LibraryNote {
        try write {
            let note = try self.fetchNote(noteID)
            guard let active = try self.activeSourceObject(for: noteID),
                  let text = active.value(forKey: "sourceText") as? String, !text.isEmpty else { throw LibraryError.nothingToFormat }
            note.setValue(LibraryNote.Kind.format.rawValue, forKey: "kind")
            // A summary made earlier no longer describes this body.
            for key in ["summaryJSON", "providerID", "model", "usageJSON"] { note.setValue(nil, forKey: key) }
            note.setValue(text, forKey: "generatedMarkdown")
            note.setValue(text, forKey: "bodyMarkdown")
            note.setValue(note.value(forKey: "sourceRevisionID"), forKey: "summarySourceRevisionID")
            note.setValue(LibraryNote.Status.summarized.rawValue, forKey: "status")
            if !keepSourceText {
                active.setValue(now, forKey: "discardedAt")
                note.setValue(false, forKey: "hasSource")
                self.removeInterviewExcerpts(note)
            }
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Edit > Undo Summarize: puts back the full previous state, hand edits included, and the
    /// source the summary discarded, unless that source has since been purged.
    @discardableResult
    func undoSummary(_ undo: SummaryUndo, now: Date = Date()) throws -> LibraryNote {
        try write {
            let note = try self.fetchNote(undo.previous.id)
            // A source pasted or edited after the summary would be overwritten or doubled by the
            // undo, so the undo is refused instead. Nothing changes.
            guard note.value(forKey: "sourceRevisionID") as? UUID == undo.sourceRevisionAfter else { throw LibraryError.sourceChangedSinceSummary }
            let previous = undo.previous
            note.setValue(previous.kind.rawValue, forKey: "kind")
            note.setValue(previous.summaryJSON, forKey: "summaryJSON")
            note.setValue(previous.generatedMarkdown, forKey: "generatedMarkdown")
            note.setValue(previous.bodyMarkdown, forKey: "bodyMarkdown")
            note.setValue(previous.providerID, forKey: "providerID")
            note.setValue(previous.model, forKey: "model")
            note.setValue(previous.usageJSON, forKey: "usageJSON")
            note.setValue(previous.summarySourceRevisionID, forKey: "summarySourceRevisionID")
            note.setValue(previous.interviewJSON, forKey: "interviewJSON")
            note.setValue(previous.status.rawValue, forKey: "status")
            if let id = undo.discardedSourceID, let record = try self.sourceObject(id),
               record.value(forKey: "purgedAt") == nil, try self.activeSourceObject(for: previous.id) == nil {
                record.setValue(nil, forKey: "discardedAt")
                note.setValue(true, forKey: "hasSource")
            }
            // Quotes only come back with their source. A source purged since stays gone, and so do they.
            if try self.activeSourceObject(for: previous.id) == nil { self.removeInterviewExcerpts(note) }
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Revert to generated: the body goes back to the latest generated baseline.
    @discardableResult
    func revertToGenerated(_ noteID: UUID, now: Date = Date()) throws -> LibraryNote {
        try write {
            let note = try self.fetchNote(noteID)
            guard let generated = note.value(forKey: "generatedMarkdown") as? String else { return note }
            guard (note.value(forKey: "bodyMarkdown") as? String) != generated else { return note }
            note.setValue(generated, forKey: "bodyMarkdown")
            self.bumpRevision(note, now: now)
            return note
        }
    }

    @discardableResult
    func moveNote(_ noteID: UUID, to folderID: UUID?, now: Date = Date()) throws -> LibraryNote {
        try write {
            let note = try self.fetchNote(noteID)
            note.setValue(try folderID.map(self.fetchFolder), forKey: "folder")
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Records that this Mac exported the note, so another Mac offers Export Again instead of a
    /// silent duplicate. It holds no Apple Notes id and gives no right to update.
    func recordExport(_ noteID: UUID, macName: String, account: String, folderName: String, now: Date = Date()) throws {
        _ = try write {
            let note = try self.fetchNote(noteID)
            let export = NSEntityDescription.insertNewObject(forEntityName: "AppleNotesExport", into: self.context)
            export.setValue(UUID(), forKey: "id")
            export.setValue(now, forKey: "exportedAt")
            export.setValue(macName, forKey: "macName")
            export.setValue(account, forKey: "account")
            export.setValue(folderName, forKey: "folderName")
            export.setValue(note, forKey: "note")
            return note
        }
    }

    func exports(for noteID: UUID) throws -> [(exportedAt: Date, macName: String, account: String, folderName: String)] {
        try perform {
            let note = try self.fetchNote(noteID)
            let exports = (note.value(forKey: "exports") as? Set<NSManagedObject>) ?? []
            return exports.map { ($0.value(forKey: "exportedAt") as? Date ?? .distantPast, $0.value(forKey: "macName") as? String ?? "",
                                  $0.value(forKey: "account") as? String ?? "", $0.value(forKey: "folderName") as? String ?? "") }
                .sorted { $0.exportedAt > $1.exportedAt }
        }
    }

    // MARK: Deleting and recovering

    /// Moves a note to Recently Deleted for 30 days. It never touches a linked Apple Note.
    func deleteNote(_ noteID: UUID, now: Date = Date()) throws {
        _ = try write {
            let note = try self.fetchNote(noteID)
            note.setValue(now, forKey: "deletedAt")
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Puts a note back. A folder deleted meanwhile has already been cleared, so it lands in All Notes.
    @discardableResult
    func recoverNote(_ noteID: UUID, now: Date = Date()) throws -> LibraryNote {
        try write {
            let note = try self.fetchNote(noteID)
            note.setValue(nil, forKey: "deletedAt")
            self.bumpRevision(note, now: now)
            return note
        }
    }

    /// Removes a note for good, with its sources (left as tombstones) and its Apple Notes link.
    func deleteNoteNow(_ noteID: UUID, now: Date = Date()) throws {
        try perform {
            do {
                try self.purgeNote(self.fetchNote(noteID), now: now)
                try self.save()
            } catch { self.context.rollback(); throw error }
        }
    }

    /// Removes a note that was never given any text, as when another note is selected after ⌘N.
    @discardableResult
    func removeIfEmpty(_ noteID: UUID) throws -> Bool {
        try perform {
            guard let note = try? self.fetchNote(noteID), try self.snapshot(note).isEmpty else { return false }
            // A source waiting in Recently Deleted keeps its note, so it can still be put back.
            guard try self.sourceObjects(for: noteID).allSatisfy({ $0.value(forKey: "discardedAt") == nil }) else { return false }
            do {
                for record in try self.sourceObjects(for: noteID) { self.context.delete(record) }
                self.context.delete(note)
                try self.save()
            } catch { self.context.rollback(); throw error }
            return true
        }
    }

    /// Recovers a discarded source onto its note. It comes back as a new source with a new id,
    /// so an earlier purge or a pending discard for the old id never removes it. It stays on this Mac.
    ///
    /// A source and its context travel together. A source the note holds now is never lost: it moves
    /// to Recently Deleted in its place, taking its context with it, and the recovered source brings
    /// back the context it was saved with. With no current source, a context edited since stays.
    /// The note's source revision is the recovered source's only when the note ends up with exactly
    /// the text and context that revision had; otherwise it gets a new one, so a summary shows as
    /// current only if it was made from what the note now holds.
    @discardableResult
    func recoverSource(_ sourceID: UUID, now: Date = Date()) throws -> LibrarySource {
        try perform {
            guard let old = try self.sourceObject(sourceID), old.value(forKey: "purgedAt") == nil,
                  old.value(forKey: "discardedAt") != nil, let noteID = old.value(forKey: "noteID") as? UUID else { throw LibraryError.sourceNotFound }
            do {
                let note = try self.fetchNote(noteID)
                let noteContext = note.value(forKey: "contextText") as? String ?? ""
                let savedContext = old.value(forKey: "contextText") as? String
                var context = noteContext
                if let current = try self.activeSourceObject(for: noteID) {
                    current.setValue(noteContext, forKey: "contextText")
                    current.setValue(now, forKey: "discardedAt")
                    if let savedContext { context = savedContext }
                }
                let revision = savedContext == context ? old.value(forKey: "sourceRevisionID") as? UUID ?? UUID() : UUID()
                let restored = self.insertSource(noteID: noteID, now: now)
                restored.setValue(old.value(forKey: "sourceText"), forKey: "sourceText")
                restored.setValue(context, forKey: "contextText")
                restored.setValue(revision, forKey: "sourceRevisionID")
                self.context.delete(old)
                note.setValue(context, forKey: "contextText")
                note.setValue(revision, forKey: "sourceRevisionID")
                note.setValue(true, forKey: "hasSource")
                self.bumpRevision(note, now: now)
                try self.save()
                return self.sourceSnapshot(restored)
            } catch { self.context.rollback(); throw error }
        }
    }

    /// Delete Now for one discarded source.
    func purgeSource(_ sourceID: UUID, now: Date = Date()) throws {
        try perform {
            guard let record = try self.sourceObject(sourceID) else { throw LibraryError.sourceNotFound }
            do { self.tombstone(record, now: now); try self.save() } catch { self.context.rollback(); throw error }
        }
    }

    /// Settings: Delete Discarded Sources Now. Leaves notes in Recently Deleted alone.
    @discardableResult
    func deleteDiscardedSourcesNow(now: Date = Date()) throws -> Int {
        try perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "SourceRecord")
            request.predicate = NSPredicate(format: "discardedAt != nil AND purgedAt == nil")
            let records = try self.context.fetch(request)
            do { records.forEach { self.tombstone($0, now: now) }; try self.save() } catch { self.context.rollback(); throw error }
            return records.count
        }
    }

    /// Empty Recently Deleted: deleted notes and discarded sources, at once.
    @discardableResult
    func emptyRecentlyDeleted(now: Date = Date()) throws -> Int {
        try perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "Note")
            request.predicate = NSPredicate(format: "deletedAt != nil")
            let notes = try self.context.fetch(request)
            let sources = NSFetchRequest<NSManagedObject>(entityName: "SourceRecord")
            sources.predicate = NSPredicate(format: "discardedAt != nil AND purgedAt == nil")
            let discarded = try self.context.fetch(sources)
            do {
                for note in notes { try self.purgeNote(note, now: now) }
                discarded.forEach { self.tombstone($0, now: now) }
                try self.save()
            } catch { self.context.rollback(); throw error }
            return notes.count + discarded.count
        }
    }

    /// Removes notes and discarded sources whose 30 days have run out. Run at launch and daily.
    @discardableResult
    func purgeExpired(now: Date = Date()) throws -> Int {
        try perform {
            let cutoff = now.addingTimeInterval(-Self.retention)
            let request = NSFetchRequest<NSManagedObject>(entityName: "Note")
            request.predicate = NSPredicate(format: "deletedAt != nil AND deletedAt <= %@", cutoff as NSDate)
            let notes = try self.context.fetch(request)
            let sources = NSFetchRequest<NSManagedObject>(entityName: "SourceRecord")
            sources.predicate = NSPredicate(format: "discardedAt != nil AND purgedAt == nil AND discardedAt <= %@", cutoff as NSDate)
            let discarded = try self.context.fetch(sources)
            do {
                for note in notes { try self.purgeNote(note, now: now) }
                discarded.forEach { self.tombstone($0, now: now) }
                try self.save()
            } catch { self.context.rollback(); throw error }
            return notes.count + discarded.count
        }
    }

    /// Delete All History: the one permanent delete, skipping Recently Deleted. Returns the number of notes.
    @discardableResult
    func deleteAllHistory() throws -> Int {
        try perform {
            let count = try self.context.count(for: NSFetchRequest<NSManagedObject>(entityName: "Note"))
            do {
                for entity in ["Note", "Folder", "AppleNotesExport", "SourceRecord", "AppleNoteLink"] {
                    for object in try self.context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity)) { self.context.delete(object) }
                }
                try self.save()
            } catch { self.context.rollback(); throw error }
            return count
        }
    }

    // MARK: Folders

    @discardableResult
    func createFolder(named name: String, now: Date = Date()) throws -> LibraryFolder {
        try perform {
            let folder = NSEntityDescription.insertNewObject(forEntityName: "Folder", into: self.context)
            folder.setValue(UUID(), forKey: "id")
            folder.setValue(name, forKey: "name")
            folder.setValue(now, forKey: "createdAt")
            let count = try self.context.count(for: NSFetchRequest<NSManagedObject>(entityName: "Folder"))
            folder.setValue(Int64(count), forKey: "sortIndex")
            do { try self.save() } catch { self.context.rollback(); throw error }
            return self.folderSnapshot(folder)
        }
    }

    func renameFolder(_ id: UUID, to name: String) throws {
        try perform {
            let folder = try self.fetchFolder(id)
            folder.setValue(name, forKey: "name")
            do { try self.save() } catch { self.context.rollback(); throw error }
        }
    }

    enum FolderDeletion { case moveNotesToAllNotes, deleteNotesToo }

    /// Deletes a folder. Its notes go to All Notes, or to Recently Deleted with `.deleteNotesToo`.
    func deleteFolder(_ id: UUID, notes choice: FolderDeletion, now: Date = Date()) throws {
        try perform {
            let folder = try self.fetchFolder(id)
            do {
                for note in (folder.value(forKey: "notes") as? Set<NSManagedObject>) ?? [] {
                    note.setValue(nil, forKey: "folder")
                    if choice == .deleteNotesToo, note.value(forKey: "deletedAt") == nil { note.setValue(now, forKey: "deletedAt") }
                    self.bumpRevision(note, now: now)
                }
                self.context.delete(folder)
                try self.save()
            } catch { self.context.rollback(); throw error }
        }
    }

    /// Whether a folder holds notes that aren't deleted, so an empty folder can go without asking.
    func folderHasNotes(_ id: UUID) throws -> Bool {
        try perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "Note")
            request.predicate = NSPredicate(format: "deletedAt == nil AND folder.id == %@", id as CVarArg)
            return try self.context.count(for: request) > 0
        }
    }

    // MARK: Internals (run on the context's queue)

    private func perform<T>(_ body: () throws -> T) throws -> T {
        var result: Result<T, Error>!
        context.performAndWait { result = Result { try body() } }
        return try result.get()
    }

    /// One mutation, one save. Anything that fails rolls the whole change back.
    private func write(_ body: @escaping () throws -> NSManagedObject) throws -> LibraryNote {
        try perform {
            do {
                let note = try body()
                try self.save()
                return try self.snapshot(note)
            } catch { self.context.rollback(); throw error }
        }
    }

    private func save() throws {
        guard context.hasChanges else { return }
        try context.save()
    }

    /// The interview's questions can quote the source. When the source is discarded, the quotes
    /// go with it, in the same save, whether the interview is unfinished or a finished record.
    private func removeInterviewExcerpts(_ note: NSManagedObject) {
        guard let progress = InterviewProgress.decode(note.value(forKey: "interviewJSON") as? String) else { return }
        let stripped = progress.withoutExcerpts()
        if stripped != progress { note.setValue(stripped.json(), forKey: "interviewJSON") }
    }

    private func check(_ note: NSManagedObject, _ expected: UUID?) throws {
        guard let expected else { return }
        let current = note.value(forKey: "revisionID") as? UUID
        guard current == expected else { throw LibraryError.staleRevision(current: current) }
    }

    /// Every saved change gets a new revision id and remembers the one it came from, plus a short
    /// list of recent ids, so 3.1 can find a stale write or a divergence without timestamps.
    private func bumpRevision(_ note: NSManagedObject, now: Date) {
        let old = note.value(forKey: "revisionID") as? UUID
        var recent = Self.decodeIDs(note.value(forKey: "recentRevisionIDs") as? String)
        if let old { recent.insert(old, at: 0) }
        note.setValue(UUID(), forKey: "revisionID")
        note.setValue(old, forKey: "parentRevisionID")
        note.setValue(Self.encodeIDs(Array(recent.prefix(Self.recentRevisionLimit))), forKey: "recentRevisionIDs")
        note.setValue(now, forKey: "updatedAt")
    }

    private func purgeNote(_ note: NSManagedObject, now: Date) throws {
        guard let id = note.value(forKey: "id") as? UUID else { context.delete(note); return }
        for record in try sourceObjects(for: id) { tombstone(record, now: now) }
        let links = NSFetchRequest<NSManagedObject>(entityName: "AppleNoteLink")
        links.predicate = NSPredicate(format: "noteID == %@", id as CVarArg)
        for link in try context.fetch(links) { context.delete(link) }
        context.delete(note)
    }

    /// A purge keeps only the note id, source id and date, never the text.
    private func tombstone(_ record: NSManagedObject, now: Date) {
        record.setValue(nil, forKey: "sourceText")
        record.setValue(nil, forKey: "contextText")
        if record.value(forKey: "purgedAt") == nil { record.setValue(now, forKey: "purgedAt") }
    }

    private func insertSource(noteID: UUID, now: Date) -> NSManagedObject {
        let record = NSEntityDescription.insertNewObject(forEntityName: "SourceRecord", into: context)
        record.setValue(UUID(), forKey: "sourceID")
        record.setValue(noteID, forKey: "noteID")
        record.setValue(now, forKey: "createdAt")
        return record
    }

    private func fetchNote(_ id: UUID) throws -> NSManagedObject {
        let request = NSFetchRequest<NSManagedObject>(entityName: "Note")
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        guard let note = try context.fetch(request).first else { throw LibraryError.noteNotFound }
        return note
    }

    private func fetchFolder(_ id: UUID) throws -> NSManagedObject {
        let request = NSFetchRequest<NSManagedObject>(entityName: "Folder")
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        guard let folder = try context.fetch(request).first else { throw LibraryError.folderNotFound }
        return folder
    }

    private func sourceObjects(for noteID: UUID) throws -> [NSManagedObject] {
        let request = NSFetchRequest<NSManagedObject>(entityName: "SourceRecord")
        request.predicate = NSPredicate(format: "noteID == %@", noteID as CVarArg)
        return try context.fetch(request)
    }

    private func sourceObject(_ sourceID: UUID) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: "SourceRecord")
        request.predicate = NSPredicate(format: "sourceID == %@", sourceID as CVarArg)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    private func activeSourceObject(for noteID: UUID) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: "SourceRecord")
        request.predicate = NSPredicate(format: "noteID == %@ AND discardedAt == nil AND purgedAt == nil", noteID as CVarArg)
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false)]
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    private func activeSources(matching query: String) throws -> [LibrarySource] {
        let request = NSFetchRequest<NSManagedObject>(entityName: "SourceRecord")
        request.predicate = NSPredicate(format: "discardedAt == nil AND purgedAt == nil AND sourceText CONTAINS[cd] %@", query)
        return try context.fetch(request).map(sourceSnapshot)
    }

    private func snapshot(_ note: NSManagedObject) throws -> LibraryNote {
        guard let id = note.value(forKey: "id") as? UUID else { throw LibraryError.noteNotFound }
        let created = note.value(forKey: "createdAt") as? Date ?? .distantPast
        return LibraryNote(
            id: id,
            createdAt: created,
            updatedAt: note.value(forKey: "updatedAt") as? Date ?? created,
            deletedAt: note.value(forKey: "deletedAt") as? Date,
            meetingDate: note.value(forKey: "meetingDate") as? Date,
            meetingDateSource: note.value(forKey: "meetingDateSource") as? String,
            meetingTimeZone: note.value(forKey: "meetingTimeZone") as? String,
            kind: LibraryNote.Kind(rawValue: note.value(forKey: "kind") as? String ?? "") ?? .summary,
            status: LibraryNote.Status(rawValue: note.value(forKey: "status") as? String ?? "") ?? .draft,
            contextText: note.value(forKey: "contextText") as? String ?? "",
            revisionID: note.value(forKey: "revisionID") as? UUID,
            parentRevisionID: note.value(forKey: "parentRevisionID") as? UUID,
            recentRevisionIDs: Self.decodeIDs(note.value(forKey: "recentRevisionIDs") as? String),
            sourceRevisionID: note.value(forKey: "sourceRevisionID") as? UUID,
            summarySourceRevisionID: note.value(forKey: "summarySourceRevisionID") as? UUID,
            interviewJSON: note.value(forKey: "interviewJSON") as? String,
            summaryJSON: note.value(forKey: "summaryJSON") as? String,
            generatedMarkdown: note.value(forKey: "generatedMarkdown") as? String,
            bodyMarkdown: note.value(forKey: "bodyMarkdown") as? String ?? "",
            providerID: note.value(forKey: "providerID") as? String,
            model: note.value(forKey: "model") as? String,
            usageJSON: note.value(forKey: "usageJSON") as? String,
            importSource: note.value(forKey: "importSource") as? String,
            importID: note.value(forKey: "importID") as? String,
            hasSource: note.value(forKey: "hasSource") as? Bool ?? false,
            folderID: (note.value(forKey: "folder") as? NSManagedObject)?.value(forKey: "id") as? UUID)
    }

    private func sourceSnapshot(_ record: NSManagedObject) -> LibrarySource {
        LibrarySource(sourceID: record.value(forKey: "sourceID") as? UUID ?? UUID(),
                      noteID: record.value(forKey: "noteID") as? UUID ?? UUID(),
                      text: record.value(forKey: "sourceText") as? String,
                      contextText: record.value(forKey: "contextText") as? String,
                      sourceRevisionID: record.value(forKey: "sourceRevisionID") as? UUID,
                      createdAt: record.value(forKey: "createdAt") as? Date ?? .distantPast,
                      discardedAt: record.value(forKey: "discardedAt") as? Date,
                      purgedAt: record.value(forKey: "purgedAt") as? Date)
    }

    private func folderSnapshot(_ folder: NSManagedObject) -> LibraryFolder {
        LibraryFolder(id: folder.value(forKey: "id") as? UUID ?? UUID(),
                      name: folder.value(forKey: "name") as? String ?? "",
                      sortIndex: Int(folder.value(forKey: "sortIndex") as? Int64 ?? 0))
    }

    private static func encodeIDs(_ ids: [UUID]) -> String {
        (try? String(data: JSONEncoder().encode(ids), encoding: .utf8)) ?? "[]"
    }

    private static func decodeIDs(_ json: String?) -> [UUID] {
        guard let data = json?.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([UUID].self, from: data)) ?? []
    }
}

extension LibraryStore {
    /// Makes the note for a finished meeting (S41), or finds the one made before. Nil when the
    /// meeting's note was deleted for good, so it isn't imported again.
    func importMeeting(_ meeting: ImportedMeeting, provider: SummaryProvider) throws -> (id: UUID, isNew: Bool)? {
        do {
            let made = try importMeeting(source: meeting.source, id: meeting.id, text: meeting.sourceText, context: meeting.context,
                                         date: meeting.startedAt, dateSource: meeting.dateSource, questions: meeting.speakerQuestions, provider: provider)
            return (made.note.id, made.isNew)
        } catch LibraryError.importedBefore {
            return nil
        }
    }
}
