import AppKit
import CoreData

// Library, autosave and Copy checks for 3.0. Called from CoreTests.main.
extension CoreTests {
    static func libraryTests(root: URL) throws {
        try testLibraryModelFollowsCloudKitRules()
        try testVersionOneLibraryUpgrades()
        try testLibraryRevisionsAndPersistence()
        try testLibrarySummaryBaselineUndoAndRevert()
        try testLibrarySourcesStayInDeviceStore()
        try testLibrarySectionsSearchAndFolders()
        try testLibraryRecentlyDeletedAndPurges()
        try testLibraryReviewFixes()
        try testAutosave()
        try testSummaryMarkdownParity(root: root)
        try testNoteCopy(root: root)
    }

    static func temporaryLibrary() throws -> (LibraryStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("note-ferry-library-\(UUID().uuidString)", isDirectory: true)
        return (try LibraryStore(directory: directory), directory)
    }

    /// A library made by the 3.0 build before import receipts (model version 1, made by 2a7a92e)
    /// opens with this build, keeping its note and source, and can take receipts afterwards.
    static func testVersionOneLibraryUpgrades() throws {
        let fixture = URL(fileURLWithPath: "Tests/Fixtures/library-v1", isDirectory: true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("note-ferry-v1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: fixture, to: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: directory.appendingPathComponent("Device.sqlite"), options: nil)
        check(LibraryModel.make(version: 1).isConfiguration(withName: LibraryModel.deviceConfiguration, compatibleWithStoreMetadata: device),
              "The version 1 model doesn't match a library the version 1 build made")
        check(!LibraryModel.shared.isConfiguration(withName: LibraryModel.deviceConfiguration, compatibleWithStoreMetadata: device),
              "The fixture is already the current model, so this doesn't test an upgrade")
        let noteID = UUID(uuidString: "800ACDE2-0C75-4ECE-959D-7AAD59F5B295")!
        do {
            let store = try LibraryStore(directory: directory)
            check(try store.source(for: noteID)?.text == "Maya: Welcome to the v1 library." && store.note(noteID).contextText == "Made by 2a7a92e.",
                  "The version 1 library lost its note or source when upgraded")
            _ = try store.importMeeting(source: "wispr-flow", id: "after-upgrade", text: "Leo: Hi.", context: "", date: Date(), dateSource: "Wispr Flow", questions: [], provider: .claude)
        }
        let reopened = try LibraryStore(directory: directory)
        check(try reopened.notes(in: .all).contains { $0.importID == "after-upgrade" } && reopened.source(for: noteID) != nil,
              "The upgraded library didn't reopen with its notes")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("Migrating-") }
        check(leftovers.isEmpty, "The upgrade left a temporary copy behind: \(leftovers)")
    }

    static func testLibraryModelFollowsCloudKitRules() throws {
        let model = LibraryModel.make()
        check(Set(model.configurations) == [LibraryModel.libraryConfiguration, LibraryModel.deviceConfiguration], "Library model configurations changed")
        let library = Set(model.entities(forConfigurationName: LibraryModel.libraryConfiguration)?.compactMap(\.name) ?? [])
        let device = Set(model.entities(forConfigurationName: LibraryModel.deviceConfiguration)?.compactMap(\.name) ?? [])
        check(library == ["Note", "Folder", "AppleNotesExport"], "Synced configuration holds the wrong entities")
        check(device == ["SourceRecord", "AppleNoteLink", "ImportReceipt"], "Sources and Apple Notes links must stay in the device-only store")
        for entity in model.entities {
            check(entity.uniquenessConstraints.isEmpty, "\(entity.name ?? "") has a uniqueness constraint, which CloudKit can't sync")
            for attribute in entity.attributesByName.values {
                check(attribute.isOptional || attribute.defaultValue != nil, "\(entity.name ?? "").\(attribute.name) needs to be optional or have a default for CloudKit")
                check(attribute.allowsCloudEncryption == LibraryModel.encryptedAttributes.contains(attribute.name),
                      "\(entity.name ?? "").\(attribute.name) has the wrong CloudKit encryption setting")
            }
            for relationship in entity.relationshipsByName.values {
                check(relationship.isOptional && relationship.inverseRelationship != nil, "\(entity.name ?? "").\(relationship.name) must be optional with an inverse")
                check(relationship.deleteRule != .denyDeleteRule, "CloudKit doesn't allow a deny delete rule")
                check(relationship.destinationEntity.map { library.contains($0.name ?? "") } == library.contains(entity.name ?? ""),
                      "A relationship crosses stores; use UUID keys instead")
            }
        }
        for field in ["sourceText", "contextText", "interviewJSON", "summaryJSON", "generatedMarkdown", "bodyMarkdown"] {
            check(model.entities.contains { $0.attributesByName[field]?.allowsCloudEncryption == true }, "\(field) is not marked for CloudKit encryption")
        }
        check(model.entitiesByName["Folder"]?.relationshipsByName["parent"] != nil, "Folder.parent is needed so nesting needs no schema change")
        check(ProviderID.openAI == "openai-api" && ProviderID.claude == "claude-api" && ProviderID.codex == "codex"
              && ProviderID.appleIntelligence == "apple-intelligence", "Stable provider ids changed")
    }

    static func testLibraryRevisionsAndPersistence() throws {
        let (store, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let created = try store.createNote(now: start)
        check(created.revisionID != nil && created.parentRevisionID == nil && created.status == .draft && created.isEmpty, "New note state is wrong")
        let sourced = try store.saveSource(created.id, text: "Raw meeting notes", context: "Weekly sync", now: start.addingTimeInterval(1))
        check(sourced.parentRevisionID == created.revisionID && sourced.recentRevisionIDs.first == created.revisionID, "Revision ancestry not recorded")
        check(sourced.status == .readyToSummarize && sourced.hasSource && sourced.sourceRevisionID != nil, "Saved source not ready to summarize")
        let unchanged = try store.saveSource(created.id, text: "Raw meeting notes", context: "Weekly sync")
        check(unchanged.revisionID == sourced.revisionID, "An unchanged save made a new revision")
        let edited = try store.saveBody(created.id, markdown: "# Hand title\nBody")
        check(edited.sourceRevisionID == sourced.sourceRevisionID && edited.revisionID != sourced.revisionID, "Body edit changed the source revision")
        let folder = try store.createFolder(named: "Work")
        let moved = try store.moveNote(created.id, to: folder.id)
        check(moved.sourceRevisionID == sourced.sourceRevisionID && moved.folderID == folder.id, "Folder move changed the source revision")
        do { _ = try store.saveBody(created.id, markdown: "stale", expectedRevision: sourced.revisionID); fatalError("Stale write accepted") }
        catch let error as LibraryError { check(error == .staleRevision(current: moved.revisionID), "Stale write reported the wrong revision") }
        var latest = moved
        for index in 0..<30 { latest = try store.saveBody(created.id, markdown: "Body \(index)") }
        check(latest.recentRevisionIDs.count == LibraryStore.recentRevisionLimit && Set(latest.recentRevisionIDs).count == LibraryStore.recentRevisionLimit,
              "Recent revision list is not bounded and unique")
        do { _ = try store.saveBody(created.id, markdown: String(repeating: "x", count: 400_001)); fatalError("Oversized body saved") }
        catch let error as LibraryError { check(error == .tooLarge, "Oversized body gave the wrong error") }
        check(try store.note(created.id).bodyMarkdown == "Body 29", "A refused save changed the stored note")

        let reopened = try LibraryStore(directory: directory)
        let restored = try reopened.note(created.id)
        check(restored == latest, "Note did not survive reopening the library")
        check(try reopened.source(for: created.id)?.text == "Raw meeting notes", "Source did not survive reopening the library")
        check(try reopened.folders().map(\.name) == ["Work"], "Folders did not survive reopening the library")

        let memory = try LibraryStore(directory: nil)
        let note = try memory.createNote()
        check(try memory.note(note.id).id == note.id, "In-memory library does not work")
    }

    static func testLibrarySummaryBaselineUndoAndRevert() throws {
        let (store, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let summary = try JSONDecoder().decode(Summary.self, from: Data(contentsOf: URL(fileURLWithPath: "Tests/fixture.json")))
        let summaryJSON = String(data: try JSONEncoder().encode(summary), encoding: .utf8)!
        let date = Date(timeIntervalSince1970: 1_796_400_000)
        let markdown = SummaryMarkdown.markdown(summary, date: date, timeZone: TimeZone(identifier: "UTC")!)
        var note = try store.createNote()
        note = try store.saveSource(note.id, text: "Source text", context: "")
        note = try store.setMeetingDateIfAbsent(note.id, date: date, source: "summary-start", timeZone: TimeZone(identifier: "UTC")!)
        let started = note.revisionID
        note = try store.saveBody(note.id, markdown: "typed while it ran")
        do {
            try store.applySummary(note.id, SummaryResult(summaryJSON: summaryJSON, markdown: markdown, providerID: ProviderID.claude, startedFromRevision: started), keepSourceText: true)
            fatalError("A result for a note that changed while it ran was applied")
        } catch let error as LibraryError {
            if case .staleRevision = error {} else { fatalError("Wrong error for a stale result") }
        }
        check(try store.note(note.id).bodyMarkdown == "typed while it ran", "A held result changed the note")
        let first = try store.applySummary(note.id, SummaryResult(summaryJSON: summaryJSON, markdown: markdown, providerID: ProviderID.claude, model: "claude-test",
                                                                  usageJSON: #"{"formatVersion":1}"#, startedFromRevision: note.revisionID), keepSourceText: true)
        note = try store.note(note.id)
        check(first.previous.bodyMarkdown == "typed while it ran" && first.discardedSourceID == nil, "Undo state not captured")
        check(note.status == .summarized && note.bodyMarkdown == markdown && note.generatedMarkdown == markdown && note.summaryJSON == summaryJSON, "Summary baseline not saved")
        check(note.providerID == ProviderID.claude && note.model == "claude-test" && !note.summaryMayBeOutOfDate && !note.isEditedSinceGenerated, "Summary metadata wrong")
        check(note.title.hasPrefix(NoteTitle.stamp(date, timeZone: TimeZone(identifier: "UTC")!) + " ") && !NoteTitle.hasDatePrefix(note.listTitle), "Title or list title wrong")
        check(try store.notes(in: .readyToSummarize).isEmpty, "Summarized note still waiting in Ready to Summarize")

        note = try store.saveBody(note.id, markdown: markdown + "\nMy edit\n")
        check(note.isEditedSinceGenerated, "Hand edit not detected")
        note = try store.revertToGenerated(note.id)
        check(note.bodyMarkdown == markdown, "Revert to generated failed")
        note = try store.saveBody(note.id, markdown: markdown + "\nMy edit\n")
        note = try store.saveSource(note.id, text: "Source text, corrected", context: "")
        check(note.summaryMayBeOutOfDate, "Source edit did not mark the summary out of date")

        let second = try store.applySummary(note.id, SummaryResult(summaryJSON: summaryJSON, markdown: "# Second\n", providerID: ProviderID.openAI, startedFromRevision: note.revisionID), keepSourceText: false)
        note = try store.note(note.id)
        check(note.bodyMarkdown == "# Second\n" && !note.hasSource && second.discardedSourceID != nil, "Summarize again did not replace the summary and discard the source")
        check(try store.source(for: note.id) == nil && (try store.discardedSources()).map(\.noteID) == [note.id], "Discarded source not in Recently Deleted")
        note = try store.undoSummary(second)
        check(note.bodyMarkdown == markdown + "\nMy edit\n" && note.providerID == ProviderID.claude && note.hasSource, "Undo Summarize did not restore hand edits and source")
        check(try store.source(for: note.id)?.text == "Source text, corrected", "Undo Summarize did not bring the source back")

        let format = try store.createNote()
        _ = try store.saveSource(format.id, text: "- one\n- two", context: "")
        let formatted = try store.applyFormat(format.id, keepSourceText: true)
        check(formatted.kind == .format && formatted.bodyMarkdown == "- one\n- two" && formatted.status == .summarized, "Format only did not keep its input as the body")
        let empty = try store.createNote()
        do { _ = try store.applyFormat(empty.id, keepSourceText: true); fatalError("Formatted an empty note") }
        catch let error as LibraryError { check(error == .nothingToFormat, "Empty format gave the wrong error") }
    }

    static func testLibrarySourcesStayInDeviceStore() throws {
        let (store, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = "SOURCE-ONLY-\(UUID().uuidString)"
        let bodyMarker = "BODY-\(UUID().uuidString)"
        let note = try store.createNote()
        _ = try store.saveSource(note.id, text: marker, context: "")
        _ = try store.saveBody(note.id, markdown: bodyMarker)
        func contains(_ prefix: String, _ text: String) throws -> Bool {
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(prefix) }
            return try files.contains { try Data(contentsOf: directory.appendingPathComponent($0)).range(of: Data(text.utf8)) != nil }
        }
        check(try contains("Device.sqlite", marker), "Source text not in the device-only store")
        check(try !contains("Library.sqlite", marker), "Source text leaked into the store that syncs")
        check(try contains("Library.sqlite", bodyMarker), "Note body not in the library store")
    }

    static func testLibrarySectionsSearchAndFolders() throws {
        let store = try LibraryStore(directory: nil)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let old = try store.createNote(now: base)
        _ = try store.saveBody(old.id, markdown: "# 20260101 Budget review\nNumbers")
        let new = try store.createNote(now: base.addingTimeInterval(60))
        _ = try store.saveSource(new.id, text: "Pasted transcript mentioning Zanzibar", context: "")
        let titled = try store.createNote(now: base.addingTimeInterval(120))
        _ = try store.saveBody(titled.id, markdown: "\n\nFirst line only\nsecond")
        check(try store.notes(in: .all).map(\.id) == [titled.id, new.id, old.id], "Notes are not newest first")
        check(try store.notes(in: .readyToSummarize).map(\.id) == [new.id], "Ready to Summarize lists the wrong notes")
        check(try store.note(old.id).listTitle == "Budget review" && (try store.note(old.id)).title == "20260101 Budget review", "Heading title wrong")
        check(try store.note(titled.id).title == "First line only", "First-line title wrong")
        check(NoteMarkdownTitle.title(of: "# AT\\&T \\*review\\*", fallbackDate: base) == "AT&T *review*", "Escapes shown in the title")
        check(!NoteMarkdownTitle.title(of: "", fallbackDate: base).isEmpty, "Empty note has no title")
        check(try store.notes(in: .all, matching: "budget").map(\.id) == [old.id], "Body search failed")
        check(try store.notes(in: .all, matching: "zanzibar").isEmpty, "Search read source text without the toggle")
        check(try store.notes(in: .all, matching: "zanzibar", includeSource: true).map(\.id) == [new.id], "Include source text toggle failed")

        let work = try store.createFolder(named: "Work")
        let personal = try store.createFolder(named: "Personal")
        try store.renameFolder(personal.id, to: "Home")
        check(try store.folders().map(\.name) == ["Work", "Home"], "Folder order or rename wrong")
        let inFolder = try store.createNote(folderID: work.id, now: base.addingTimeInterval(200))
        _ = try store.moveNote(old.id, to: work.id)
        check(Set(try store.notes(in: .folder(work.id)).map(\.id)) == [inFolder.id, old.id] && inFolder.folderID == work.id, "Folder contents wrong")
        check(try store.removeIfEmpty(inFolder.id) && (try? store.note(inFolder.id)) == nil, "Empty new note was not removed")
        check(try !store.removeIfEmpty(old.id), "A note with text was removed as empty")
        // A formatted note emptied by hand, its source discarded, is not an empty draft (PR 47 re-review).
        let emptied = try store.createNote()
        try store.saveSource(emptied.id, text: "Formatted, then cleared", context: "")
        try store.applyFormat(emptied.id, keepSourceText: false)
        try store.saveBody(emptied.id, markdown: "")
        check(try !store.removeIfEmpty(emptied.id) && (try? store.note(emptied.id)) != nil, "An emptied Format Only note was removed as empty")
        check(try store.discardedSources().contains { $0.noteID == emptied.id }, "Removing an emptied note took its recoverable source")
        try store.deleteNoteNow(emptied.id)
        check(try !store.folderHasNotes(personal.id) && store.folderHasNotes(work.id), "Folder emptiness wrong")
        try store.deleteFolder(work.id, notes: .moveNotesToAllNotes)
        check(try store.note(old.id).folderID == nil && (try store.note(old.id)).deletedAt == nil, "Move Notes to All Notes failed")
        let trip = try store.createFolder(named: "Trip")
        _ = try store.moveNote(titled.id, to: trip.id)
        try store.deleteFolder(trip.id, notes: .deleteNotesToo)
        check(try store.notes(in: .recentlyDeleted).map(\.id) == [titled.id], "Delete Notes Too did not use Recently Deleted")
        check(try store.recoverNote(titled.id).folderID == nil, "A note from a deleted folder did not recover to All Notes")
        try store.recordExport(old.id, macName: "MacBook Pro", account: "iCloud", folderName: "Notes")
        check(try store.exports(for: old.id).map(\.macName) == ["MacBook Pro"], "Export record not saved")
    }

    static func testLibraryRecentlyDeletedAndPurges() throws {
        let store = try LibraryStore(directory: nil)
        let day: TimeInterval = 24 * 60 * 60
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let note = try store.createNote(now: now)
        _ = try store.saveSource(note.id, text: "Private source", context: "")
        _ = try store.applySummary(note.id, SummaryResult(summaryJSON: "{}", markdown: "# Kept\n", providerID: ProviderID.codex), keepSourceText: false, now: now)
        let discarded = try store.discardedSources()
        check(discarded.count == 1 && discarded[0].text == "Private source", "Source not discarded after summary")
        check(try store.purgeExpired(now: now.addingTimeInterval(29 * day)) == 0, "Purged before 30 days")
        let recovered = try store.recoverSource(discarded[0].sourceID, now: now.addingTimeInterval(day))
        check(recovered.sourceID != discarded[0].sourceID && recovered.text == "Private source", "Recovered source did not get a new id")
        check(try store.note(note.id).hasSource && (try store.discardedSources()).isEmpty, "Recovered source not back on its note")
        _ = try store.applySummary(note.id, SummaryResult(summaryJSON: "{}", markdown: "# Again\n", providerID: ProviderID.codex), keepSourceText: false, now: now.addingTimeInterval(2 * day))
        check(try store.purgeExpired(now: now.addingTimeInterval(33 * day)) == 1, "Source not purged after 30 days")
        let tombstones = try store.sourceRecords(for: note.id)
        check(tombstones.count == 1 && tombstones[0].text == nil && tombstones[0].purgedAt != nil, "Purge did not leave a text-free tombstone")
        check(try store.source(for: note.id) == nil && (try store.discardedSources()).isEmpty, "Purged source came back")

        let other = try store.createNote(now: now)
        _ = try store.saveSource(other.id, text: "Another source", context: "")
        _ = try store.applySummary(other.id, SummaryResult(summaryJSON: "{}", markdown: "# Other\n", providerID: ProviderID.codex), keepSourceText: false, now: now)
        check(try store.deleteDiscardedSourcesNow(now: now) == 1 && (try store.discardedSources()).isEmpty, "Delete Discarded Sources Now failed")

        try store.deleteNote(other.id, now: now)
        check(try store.notes(in: .all).map(\.id) == [note.id] && (try store.notes(in: .recentlyDeleted)).map(\.id) == [other.id], "Delete did not move to Recently Deleted")
        check(try store.purgeExpired(now: now.addingTimeInterval(31 * day)) == 1 && (try? store.note(other.id)) == nil, "Deleted note not purged after 30 days")
        check(try store.sourceRecords(for: other.id).allSatisfy { $0.text == nil }, "Purged note kept source text")

        let third = try store.createNote()
        _ = try store.saveSource(third.id, text: "Third", context: "")
        try store.deleteNote(third.id)
        check(try store.emptyRecentlyDeleted() == 1 && (try? store.note(third.id)) == nil, "Empty Recently Deleted failed")
        let fourth = try store.createNote()
        try store.deleteNoteNow(fourth.id)
        check((try? store.note(fourth.id)) == nil, "Delete Now failed")
        _ = try store.createFolder(named: "Gone")
        check(try store.deleteAllHistory() == 1 && (try store.notes(in: .all)).isEmpty && (try store.folders()).isEmpty, "Delete All History left data")
        check(try store.sourceRecords(for: note.id).isEmpty, "Delete All History left source records")
    }

    // PR 43 review: source recovery, Undo Summarize after a source change, and imported dates.
    static func testLibraryReviewFixes() throws {
        let store = try LibraryStore(directory: nil)
        func activeSources(_ id: UUID) throws -> [LibrarySource] { try store.sourceRecords(for: id).filter { $0.discardedAt == nil && $0.purgedAt == nil } }

        // Recovering A after B was pasted and summarized keeps B in Recently Deleted and marks B's summary out of date.
        var note = try store.createNote()
        note = try store.saveSource(note.id, text: "Transcript A", context: "")
        try store.applySummary(note.id, SummaryResult(summaryJSON: "{}", markdown: "# A\n", providerID: ProviderID.claude), keepSourceText: false)
        let sourceA = try store.discardedSources().first { $0.text == "Transcript A" }!
        note = try store.saveSource(note.id, text: "Transcript B", context: "")
        try store.applySummary(note.id, SummaryResult(summaryJSON: "{}", markdown: "# B\n", providerID: ProviderID.claude), keepSourceText: true)
        check(!(try store.note(note.id)).summaryMayBeOutOfDate, "Fresh summary of B marked out of date")
        _ = try store.recoverSource(sourceA.sourceID)
        note = try store.note(note.id)
        check(try store.source(for: note.id)?.text == "Transcript A" && (try activeSources(note.id)).count == 1, "Recovery left more or less than one active source")
        check(try store.discardedSources().map(\.text) == ["Transcript B"], "Recovering A permanently removed the newer source B")
        check(note.summaryMayBeOutOfDate && note.sourceRevisionID == sourceA.sourceRevisionID, "Summary of B not marked out of date after recovering A")
        let sourceB = try store.discardedSources()[0]
        _ = try store.recoverSource(sourceB.sourceID)
        note = try store.note(note.id)
        check(try store.source(for: note.id)?.text == "Transcript B" && !note.summaryMayBeOutOfDate, "Recovering B back did not make its summary current again")
        check(try store.discardedSources().map(\.text) == ["Transcript A"], "Swapping sources back lost A")

        // A source and its context travel together: recovering A over an unsummarized B restores A's
        // speaker context, sends B's with B, and A's summary is current again only because both match.
        var speakers = try store.createNote()
        speakers = try store.saveSource(speakers.id, text: "Transcript A", context: "Speakers: Sam, Priya")
        try store.applySummary(speakers.id, SummaryResult(summaryJSON: "{}", markdown: "# A\n", providerID: ProviderID.claude), keepSourceText: false)
        let speakersA = try store.discardedSources().first { $0.noteID == speakers.id }!
        check(speakersA.contextText == "Speakers: Sam, Priya", "Discarded source lost its context")
        speakers = try store.saveSource(speakers.id, text: "Transcript B", context: "Speakers: Lee")
        check(speakers.summaryMayBeOutOfDate, "Pasting B did not mark A's summary out of date")
        _ = try store.recoverSource(speakersA.sourceID)
        speakers = try store.note(speakers.id)
        check(try speakers.contextText == "Speakers: Sam, Priya" && (store.source(for: speakers.id))?.text == "Transcript A", "Recovered A came back with another source's context")
        check(!speakers.summaryMayBeOutOfDate, "A's summary not current after A and its context came back")
        let speakersB = try store.discardedSources().first { $0.noteID == speakers.id }!
        check(speakersB.text == "Transcript B" && speakersB.contextText == "Speakers: Lee", "B's context did not go to Recently Deleted with B")
        _ = try store.recoverSource(speakersB.sourceID)
        speakers = try store.note(speakers.id)
        check(speakers.contextText == "Speakers: Lee" && speakers.summaryMayBeOutOfDate, "Recovering B did not bring its context back or mark A's summary out of date")

        // With no current source, a context edited after the discard stays, and the summary is out of date.
        var edited = try store.createNote()
        edited = try store.saveSource(edited.id, text: "Transcript C", context: "Speakers: Ana")
        try store.applySummary(edited.id, SummaryResult(summaryJSON: "{}", markdown: "# C\n", providerID: ProviderID.claude), keepSourceText: false)
        let sourceC = try store.discardedSources().first { $0.noteID == edited.id }!
        edited = try store.saveSource(edited.id, text: "", context: "Speakers: Ana, Ben")
        _ = try store.recoverSource(sourceC.sourceID)
        edited = try store.note(edited.id)
        check(edited.contextText == "Speakers: Ana, Ben" && edited.summaryMayBeOutOfDate, "Recovery overwrote a newer context edit or called the summary current")
        try store.deleteNoteNow(edited.id)
        check(try store.sourceRecords(for: edited.id).allSatisfy { $0.text == nil && $0.contextText == nil }, "A purge kept the source's context")

        // Undo Summarize after a new source is pasted is refused and changes nothing.
        var other = try store.createNote()
        other = try store.saveSource(other.id, text: "Original A", context: "")
        let undo = try store.applySummary(other.id, SummaryResult(summaryJSON: "{}", markdown: "# Summary\n", providerID: ProviderID.claude), keepSourceText: false)
        other = try store.saveSource(other.id, text: "Pasted B", context: "")
        do { _ = try store.undoSummary(undo); fatalError("Undo Summarize ran after the source changed") }
        catch let error as LibraryError { check(error == .sourceChangedSinceSummary, "Stale undo gave the wrong error") }
        check(try store.note(other.id) == other, "A refused undo changed the note")
        check(try activeSources(other.id).map(\.text) == ["Pasted B"] && (try store.source(for: other.id))?.text == "Pasted B", "Refused undo left two active sources")
        check(try store.notes(in: .all, matching: "Pasted B", includeSource: true).map(\.id) == [other.id]
              && (try store.notes(in: .all, matching: "Original A", includeSource: true)).isEmpty, "Search and source lookup disagree after undo")

        // An imported date survives summarizing, and summarizing again, unchanged.
        let utc = TimeZone(identifier: "UTC")!, tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let recorded = Date(timeIntervalSince1970: 1_796_000_000)
        var imported = try store.createNote()
        imported = try store.setMeetingDate(imported.id, date: recorded, source: "recording", timeZone: tokyo)
        for start in [recorded.addingTimeInterval(86_400), recorded.addingTimeInterval(3 * 86_400)] {
            imported = try store.setMeetingDateIfAbsent(imported.id, date: start, source: "summary-start", timeZone: utc)
            check(imported.meetingDate == recorded && imported.meetingDateSource == "recording" && imported.meetingTimeZone == tokyo.identifier,
                  "Starting a summary overwrote the imported date")
        }
        check(try store.notes(in: .all).first { $0.id == imported.id }?.date == recorded, "Sort date moved off the imported date")
        var fresh = try store.createNote()
        fresh = try store.setMeetingDateIfAbsent(fresh.id, date: recorded, source: "summary-start", timeZone: utc)
        fresh = try store.setMeetingDateIfAbsent(fresh.id, date: recorded.addingTimeInterval(86_400), source: "summary-start", timeZone: utc)
        check(fresh.meetingDate == recorded && fresh.meetingDateSource == "summary-start", "Summarize again changed the first summary's date")

        // Discarding the source removes source quotes from the note's interview, even a finished one, in the same save.
        let quoted = Clarification(id: "q", question: ClarificationQuestion(question: "Who is Alex?", excerpt: "Alex: We still need", options: []), answer: "Alex Kim")
        var record = InterviewProgress(provider: "codex")
        record.history = [quoted]; record.finished = true
        var reSummarized = try store.createNote()
        reSummarized = try store.saveSource(reSummarized.id, text: "Alex: We still need the proposal.", context: "")
        try store.applySummary(reSummarized.id, SummaryResult(summaryJSON: "{}", markdown: "# One\n", providerID: ProviderID.codex), keepSourceText: true)
        try store.saveInterview(reSummarized.id, json: record.json())
        check(InterviewProgress.decode(try store.note(reSummarized.id).interviewJSON)?.history.first?.question.excerpt == "Alex: We still need", "Keeping the source dropped its quotes")
        let reUndo = try store.applySummary(reSummarized.id, SummaryResult(summaryJSON: "{}", markdown: "# Two\n", providerID: ProviderID.codex), keepSourceText: false)
        let scrubbed = InterviewProgress.decode(try store.note(reSummarized.id).interviewJSON)
        check(try activeSources(reSummarized.id).isEmpty, "The source wasn't discarded")
        check(scrubbed?.history.first?.question.excerpt == "" && scrubbed?.history.first?.answer == "Alex Kim" && scrubbed?.finished == true,
              "A finished interview kept a source quote after the source was discarded")
        try store.undoSummary(reUndo)
        check(InterviewProgress.decode(try store.note(reSummarized.id).interviewJSON)?.history.first?.question.excerpt == "Alex: We still need",
              "Undo Summarize didn't bring the quote back with the source")
        // A source deleted for good after the summary stays gone on Undo, and so do its quotes.
        let purgeUndo = try store.applySummary(reSummarized.id, SummaryResult(summaryJSON: "{}", markdown: "# Three\n", providerID: ProviderID.codex), keepSourceText: false)
        check(try store.deleteDiscardedSourcesNow() >= 1, "The discarded source wasn't deleted")
        try store.undoSummary(purgeUndo)
        check(try activeSources(reSummarized.id).isEmpty && !store.note(reSummarized.id).hasSource, "Undo brought back a purged source")
        check(InterviewProgress.decode(try store.note(reSummarized.id).interviewJSON)?.history.first?.question.excerpt == "",
              "Undo Summarize brought back quotes from a source deleted for good")
        var formatted = try store.createNote()
        formatted = try store.saveSource(formatted.id, text: "Alex: We still need the proposal.", context: "")
        try store.saveInterview(formatted.id, json: record.json())
        try store.applyFormat(formatted.id, keepSourceText: false)
        check(InterviewProgress.decode(try store.note(formatted.id).interviewJSON)?.history.first?.question.excerpt == "", "Format Only kept a source quote after discarding the source")
    }

    static func testAutosave() throws {
        let policy = AutosavePolicy(idleDelay: 1, maxInterval: 1)
        let t0 = Date(timeIntervalSince1970: 0)
        check(policy.deadline(firstUnsavedChange: t0, lastChange: t0) == t0.addingTimeInterval(1), "Pause deadline wrong")
        check(policy.deadline(firstUnsavedChange: t0, lastChange: t0.addingTimeInterval(0.9)) == t0.addingTimeInterval(1), "Typing must still save once a second")
        let relaxed = AutosavePolicy(idleDelay: 1, maxInterval: 5)
        check(relaxed.deadline(firstUnsavedChange: t0, lastChange: t0.addingTimeInterval(2)) == t0.addingTimeInterval(3), "Idle deadline wrong")
        check(relaxed.deadline(firstUnsavedChange: t0, lastChange: t0.addingTimeInterval(4.5)) == t0.addingTimeInterval(5), "Max interval not enforced")

        // Continuous typing with a short policy: saves keep happening while typing never pauses.
        let lock = NSLock()
        var saved: [String] = []
        let fast = Autosaver<String>(policy: AutosavePolicy(idleDelay: 0.1, maxInterval: 0.1), save: { value in
            lock.lock(); saved.append(value); lock.unlock()
        })
        var typed = ""
        for index in 0..<40 {
            typed += String(index % 10)
            fast.update(typed)
            Thread.sleep(forTimeInterval: 0.02)
        }
        lock.lock(); let duringTyping = saved.count; lock.unlock()
        check(duringTyping >= 4, "Continuous typing saved only \(duringTyping) times in 0.8 s")
        Thread.sleep(forTimeInterval: 0.3)
        lock.lock(); let last = saved.last; lock.unlock()
        check(last == typed && !fast.hasUnsavedChanges, "The final value was not saved after a pause")

        // Flush saves at once, for switching notes and quitting.
        let slow = Autosaver<String>(policy: AutosavePolicy(idleDelay: 60, maxInterval: 60), save: { value in
            lock.lock(); saved.append("flush:" + value); lock.unlock()
        })
        slow.update("switch now")
        try slow.flush()
        lock.lock(); let flushed = saved.last; lock.unlock()
        check(flushed == "flush:switch now" && !slow.hasUnsavedChanges, "Flush did not save at once")

        // A failed save keeps the value, reports, and saves on retry.
        var fail = true
        var failures = 0
        let flaky = Autosaver<String>(policy: AutosavePolicy(idleDelay: 60, maxInterval: 60), save: { value in
            if fail { throw LibraryError.tooLarge }
            lock.lock(); saved.append("retry:" + value); lock.unlock()
        }, onFailure: { _ in failures += 1 })
        flaky.update("keep me")
        do { try flaky.flush(); fatalError("A failed save was hidden") } catch {}
        check(flaky.hasUnsavedChanges && flaky.isFailing && failures == 1, "A failed save dropped the text")
        fail = false
        try flaky.flush()
        lock.lock(); let retried = saved.last; lock.unlock()
        check(retried == "retry:keep me" && !flaky.isFailing, "Retry after a failed save did not save")
        flaky.update("discard me")
        flaky.discard()
        check(!flaky.hasUnsavedChanges, "Discard kept the pending value")

        // Autosave into a real store: the body is on disk within the policy's interval.
        let (store, directory) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let note = try store.createNote()
        let bodySaver = Autosaver<String>(policy: AutosavePolicy(idleDelay: 0.1, maxInterval: 0.1), save: { try store.saveBody(note.id, markdown: $0) })
        bodySaver.update("# Draft\nAutosaved")
        Thread.sleep(forTimeInterval: 0.4)
        check(try LibraryStore(directory: directory).note(note.id).bodyMarkdown == "# Draft\nAutosaved", "Autosaved body not on disk")
    }

    static func testSummaryMarkdownParity(root: URL) throws {
        let fixture = try JSONDecoder().decode(Summary.self, from: Data(contentsOf: root.appendingPathComponent("Tests/fixture.json")))
        let hostile = Summary(title: "AT&T *launch* <b>plan</b>", subtitle: "# not a heading", takeaways: [
            NoteItem(label: "Q&A", text: "12. not a list, ~~not struck~~, a | pipe, &copy; stays literal, `code`, [link](javascript:alert(1)) \\ end"),
            NoteItem(label: "", text: "- leading dash"),
            NoteItem(label: "", text: "+ leading plus"),
        ], actions: [], sections: [NoteSection(heading: "Multi\nline", items: [NoteItem(label: "", text: "  spaced\n text  ")])],
            openQuestions: [], uncertainties: [])
        let noSubtitle = Summary(title: fixture.title, subtitle: "", takeaways: fixture.takeaways, actions: fixture.actions,
                                 sections: fixture.sections, openQuestions: fixture.openQuestions, uncertainties: fixture.uncertainties)
        let utc = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 1_796_400_000)
        for (name, summary) in [("fixture", fixture), ("hostile", hostile), ("no subtitle", noSubtitle)] {
            for dated in [false, true] {
                let expected = NoteRenderer.render(summary, date: dated ? date : nil, timeZone: utc)
                let markdown = SummaryMarkdown.markdown(summary, date: dated ? date : nil, timeZone: utc)
                let actual = try MarkdownFormatter.render(markdown)
                check(actual.string == expected.string, "Summary Markdown text differs from 2.1 for \(name)\(dated ? ", dated" : "")")
                check(NoteRenderer.plainText(actual) == NoteRenderer.plainText(expected), "Plain text Copy differs from 2.1 for \(name)")
                let roundTrip = try NSAttributedString(data: NoteRenderer.rtf(actual), options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
                check(roundTrip.string == expected.string, "RTF Copy differs from 2.1 for \(name)")
                func isBold(_ rich: NSAttributedString, _ phrase: String) -> Bool {
                    let range = (rich.string as NSString).range(of: phrase)
                    guard range.location != NSNotFound else { return false }
                    return (rich.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true
                }
                func size(_ rich: NSAttributedString, _ phrase: String) -> CGFloat? {
                    let range = (rich.string as NSString).range(of: phrase)
                    guard range.location != NSNotFound else { return nil }
                    return (rich.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)?.pointSize
                }
                let title = dated ? NoteTitle.prefixed(SummaryMarkdown.clean(summary.title), date: date, timeZone: utc) : SummaryMarkdown.clean(summary.title)
                check(size(actual, title) == size(expected, title) && isBold(actual, title), "Title style differs for \(name)")
                check(isBold(actual, "Key takeaways") && size(actual, "Key takeaways") == 17, "Section heading style differs for \(name)")
                if let label = summary.takeaways.first?.label, !label.isEmpty {
                    check(isBold(actual, label + ":"), "Item label not bold for \(name)")
                }
            }
        }
        let markdown = SummaryMarkdown.markdown(hostile)
        check(markdown.contains("AT&T") && markdown.contains("Q&A") && markdown.contains("\\&copy;"), "& escaping is not narrow: AT&T must stay readable, entities escaped")
        check(markdown.contains("\\~\\~not struck\\~\\~") && markdown.contains("\\|"), "Strike or pipe not escaped")
        check(!SummaryMarkdown.escape("a ~ b", lineStart: false).contains("\\~"), "A single ~ was escaped")

        // Regression tests from spike 4: a bare URL becomes a link, and a user's # heading
        // followed directly by text renders without a blank line (a blank line keeps the gap).
        let url = try MarkdownFormatter.render(SummaryMarkdown.markdown(Summary(title: "Links", subtitle: "", takeaways: [NoteItem(label: "", text: "See https://example.com/x for details")],
                                                                                actions: [], sections: [], openQuestions: [], uncertainties: [])))
        let urlRange = (url.string as NSString).range(of: "https://example.com/x")
        check(urlRange.location != NSNotFound && url.attribute(.link, at: urlRange.location, effectiveRange: nil) != nil, "A bare URL in a summary no longer becomes a link")
        check(try MarkdownFormatter.render("# Heading\nText right under").string == "Heading\nText right under\n", "Text right under a # heading gained a blank line")
        check(try MarkdownFormatter.render("# Heading\n\nText after a gap").string == "Heading\n\nText after a gap\n", "A blank line under a # heading was lost")
        check(try MarkdownFormatter.render("## Heading\nText").string == "Heading\n\nText\n", "Second-level headings must keep their gap")
    }

    static func testNoteCopy(root: URL) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let markdown = "# 20261204 Plan\nSubtitle\n\n## Key takeaways\n- **Owner:** Sam"
        check(try NoteCopy.copy(markdown, to: board), "Copy refused on an unchanged clipboard")
        check(board.data(forType: .rtf) != nil && board.string(forType: .string)?.contains("Owner: Sam") == true, "Copy did not write RTF and plain text")
        check(board.string(forType: ClipboardOutput.marker) == "1", "Copy lost its marker")
        // Headings go as HTML too, so Apple Notes pastes them as Title and Heading, not bold text.
        let headingHTML = String(decoding: board.data(forType: .html) ?? Data(), as: UTF8.self)
        func tagged(_ tag: String, _ html: String) -> String? { html.range(of: "<\(tag)").flatMap { start in html.range(of: "</\(tag)>", range: start.upperBound..<html.endIndex).map { String(html[start.upperBound..<$0.lowerBound]) } } }
        check(tagged("h1", headingHTML)?.contains("20261204 Plan") == true && tagged("h2", headingHTML)?.contains("Key takeaways") == true, "Copy didn't mark the title and section as headings")
        check(headingHTML.contains("<ul") && headingHTML.contains("<li") && headingHTML.contains("Owner:") && !headingHTML.contains("<h3"), "Copy's HTML lost the list or marked body text as a heading")
        // A selection in the summary editor keeps the formatting it has in the whole note.
        func selected(_ note: String, _ text: String, from offset: Int = 0) throws -> NSAttributedString? {
            var range = (note as NSString).range(of: text); range.location += offset; range.length -= offset
            return try NoteCopy.selection(of: note, range: range)
        }
        func isBold(_ rich: NSAttributedString?) -> Bool { rich.map { NSFontManager.shared.traits(of: $0.attribute(.font, at: 0, effectiveRange: nil) as! NSFont).contains(.boldFontMask) } ?? false }
        func headerLevel(_ rich: NSAttributedString?) -> Int { (rich?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.headerLevel ?? 0 }
        let sentence = "# Plan\n\nWe say **owner** next, then a snippet here.\n\n| Name | Role |\n| --- | --- |\n| Sam | Owner |\n"
        let word = try selected(sentence, "owner")
        check(word?.string == "owner" && isBold(word) && headerLevel(word) == 0, "A bold word copied alone lost its bold")
        let marked = try selected(sentence, "**owner**")
        check(marked?.string == "owner" && isBold(marked) && headerLevel(marked) == 0, "A bold word copied with its marks became a heading or kept its marks")
        let intoMark = try selected(sentence, "**owner**", from: 1)
        check(intoMark?.string == "owner" && isBold(intoMark), "A selection starting inside ** copied a stray mark")
        let snippet = try selected(sentence, "snippet")
        check(snippet?.string == "snippet" && !isBold(snippet), "A word copied from mid-sentence gained a line break or formatting")
        let row = try selected(sentence, "| Sam | Owner |")
        let rowStyle = row?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        check(row?.string.contains("|") == false && row?.string.contains("Sam") == true && rowStyle?.textBlocks.contains { $0 is NSTextTableBlock } == true, "A table row copied alone became pipes")
        let line = try selected(sentence, "# Plan\n")
        check(line?.string.hasPrefix("Plan") == true && headerLevel(line) == 1, "A whole heading line copied lost its heading")
        // Checklist rows keep their boxes, a partly selected numbered list keeps its numbers,
        // and moving an edge out of emphasis never adds characters (PR 51 follow-up review).
        let tasks = "- [x] checked\n- [ ] unchecked"
        check(try NoteCopy.selection(of: tasks, range: NSRange(location: 0, length: (tasks as NSString).length))?.string.hasPrefix("☑") == true, "A copied checklist lost its first checkbox")
        check(try selected(tasks, "- [x] checked")?.string.hasPrefix("☑") == true, "A copied checklist row lost its checkbox")
        let numbered = "4. alpha\n5. bravo"
        let bravo = try selected(numbered, "5. bravo")
        check((bravo?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.textLists.last?.startingItemNumber == 5, "A copied list item took the list's first number")
        check(String(decoding: try NoteRenderer.rtf(bravo!), as: UTF8.self).contains("levelstartat5"), "A copied list item's RTF took the list's first number")
        let headedList = "# Steps\n\n4. alpha\n5. bravo"
        let headedBravo = try NoteCopy.selection(of: headedList, range: NSRange(location: 0, length: (headedList as NSString).length - 8))
        check(headedBravo != nil, "A heading and list item couldn't be copied")
        let lastItem = try NoteCopy.selection(of: headedList, range: (headedList as NSString).range(of: "5. bravo"))
        let withHeading = NSMutableAttributedString(attributedString: try NoteCopy.selection(of: headedList, range: (headedList as NSString).range(of: "# Steps"))!)
        withHeading.append(NSAttributedString(string: "\n")); withHeading.append(lastItem!)
        check(String(decoding: try NoteRenderer.html(withHeading) ?? Data(), as: UTF8.self).contains("<ol start=\"5\""), "A copied list item's HTML took the list's first number")
        check(try selected("one_foo__bar", "foo_")?.string == "foo_", "Moving the selection out of a mark run copied extra characters")
        // Copy also writes Apple Notes' own format, so Notes pastes native Title, Heading,
        // Subheading, list and checklist styles instead of bold body text.
        func fields(_ data: Data) -> [(Int, UInt64, Data)] {
            var out: [(Int, UInt64, Data)] = [], bytes = [UInt8](data), i = 0
            func varint() -> UInt64 { var r: UInt64 = 0, s: UInt64 = 0; while true { let c = bytes[i]; i += 1; r |= UInt64(c & 0x7f) << s; s += 7; if c < 0x80 { return r } } }
            while i < bytes.count {
                let key = varint()
                if key & 7 == 0 { out.append((Int(key >> 3), varint(), Data())) }
                else { let n = Int(varint()); out.append((Int(key >> 3), 0, Data(bytes[i..<i + n]))); i += n }
            }
            return out
        }
        let notesNote = "# Title\n\n## Heading\n\n### Sub\n\nBody **bold**\n\n- dot\n\n1. num\n\n- [x] done"
        check(try NoteCopy.copy(notesNote, to: board) && board.data(forType: NotesRichText.type) != nil, "Copy didn't write Apple Notes' own format")
        let notesRich = try NoteCopy.rich(notesNote)
        let notesProto = fields(NotesRichText.protobuf(notesRich)!)
        let notesText = String(decoding: notesProto.first { $0.0 == 2 }!.2, as: UTF8.self)
        var styleOf: [String: Int] = [:], checked = false, boldBody = false, position = 0
        for run in notesProto where run.0 == 5 {
            let parts = fields(run.2)
            let length = Int(parts.first { $0.0 == 1 }!.1)
            let piece = String((notesText as NSString).substring(with: NSRange(location: position, length: length)))
            position += length
            let paragraph = fields(parts.first { $0.0 == 2 }!.2)
            let style = paragraph.first { $0.0 == 1 }.map { Int($0.1) } ?? -1
            if let word = piece.split(whereSeparator: \.isWhitespace).first.map(String.init), styleOf[word] == nil { styleOf[word] = style }
            if let box = paragraph.first(where: { $0.0 == 5 }) { checked = fields(box.2).contains { $0.0 == 2 && $0.1 == 1 } }
            if piece == "bold", parts.contains(where: { $0.0 == 5 && $0.1 == 1 }) { boldBody = true }
        }
        check(position == (notesText as NSString).length && !notesText.contains("☑"), "Notes' format didn't cover the note's text exactly")
        check(styleOf["Title"] == 0 && styleOf["Heading"] == 1 && styleOf["Sub"] == 2 && styleOf["Body"] == -1, "Notes' format lost the title or heading styles")
        check(styleOf["dot"] == 100 && styleOf["num"] == 102 && styleOf["done"] == 103 && checked && boldBody, "Notes' format lost lists, a checked box or bold")
        check(NotesRichText.data(try NoteCopy.rich("| A | B |\n| --- | --- |\n| 1 | 2 |")) == nil, "Notes' format was written for a table it can't hold")
        // Each paragraph as Notes would read it: style, indent, quote and checked state (PR 52 review).
        func notesParagraphs(_ markdown: String) throws -> [(text: String, style: Int, indent: Int, quote: Bool, done: Bool)]? {
            guard let proto = NotesRichText.protobuf(try NoteCopy.rich(markdown)) else { return nil }
            let parts = fields(proto)
            let whole = String(decoding: parts.first { $0.0 == 2 }!.2, as: UTF8.self) as NSString
            var out: [(text: String, style: Int, indent: Int, quote: Bool, done: Bool)] = [], position = 0
            for run in parts where run.0 == 5 {
                let pieces = fields(run.2)
                let length = Int(pieces.first { $0.0 == 1 }!.1)
                let piece = whole.substring(with: NSRange(location: position, length: length)).trimmingCharacters(in: .whitespacesAndNewlines)
                position += length
                guard !piece.isEmpty else { continue }
                let p = fields(pieces.first { $0.0 == 2 }!.2)
                let value = { (field: Int) in p.first { $0.0 == field }.map { Int($0.1) } }
                let done = p.first { $0.0 == 5 }.map { fields($0.2).contains { $0.0 == 2 && $0.1 == 1 } } ?? false
                out.append((piece, value(1) ?? -1, value(4) ?? 0, value(8) == 1, done))
            }
            return out
        }
        check(try notesParagraphs("4. alpha\n5. bravo") == nil && NotesRichText.data(try selected("4. alpha\n5. bravo", "5. bravo")!) == nil,
              "Notes' format was written for a list Notes would renumber from 1")
        check(try notesParagraphs("1. alpha\n2. bravo")?.map(\.style) == [102, 102], "A list starting at 1 lost Notes' format")
        let nestedTasks = try notesParagraphs("- [ ] parent\n  - [x] child\n    - [ ] grandchild")
        check(nestedTasks?.map(\.indent) == [0, 1, 2] && nestedTasks?.map(\.done) == [false, true, false] && nestedTasks?.allSatisfy { $0.style == 103 } == true,
              "Nested checklist items lost their indent or checked state")
        let codeParagraphs = try notesParagraphs("`echo` is a command\n\nRun `ls` here\n\n```\nfenced line\n```")
        check(codeParagraphs?.filter { $0.style == 4 }.map(\.text) == ["fenced line"], "Inline code made a paragraph monospace, or a code block lost it")
        // A literal ☐ or ☑ and a tab is text, not a task; a real task still is (PR 52 review 2).
        let literals = try notesParagraphs("```\n☑\tROW\n```\n\n☐\tLiteral column one\n\n- [x] ROW")
        check(literals?.map(\.text) == ["☑\tROW", "☐\tLiteral column one", "ROW"] && literals?.map(\.style) == [4, -1, 103] && literals?.last?.done == true,
              "A literal checkbox and tab became a task in Notes' format")
        // A literal box selected from inside a real task is text; the whole line is still the task (review 3).
        let literalTask = "- [ ] Before ☑\tROW"
        let inside = try selected(literalTask, "☑\tROW")
        let insideNotes = fields(NotesRichText.protobuf(inside!)!)
        check(String(decoding: insideNotes.first { $0.0 == 2 }!.2, as: UTF8.self) == "☑\tROW"
              && !insideNotes.contains { $0.0 == 5 && fields(fields($0.2).first { $0.0 == 2 }!.2).contains { $0.0 == 1 && $0.1 == 103 } },
              "A literal box selected from inside a task became a task")
        let wholeTask = try notesParagraphs(literalTask)
        check(wholeTask?.map(\.text) == ["Before ☑\tROW"] && wholeTask?.first?.style == 103 && wholeTask?.first?.done == false,
              "A task containing a literal box lost its own unchecked box or its text")
        let quoted = try notesParagraphs("Body\n\n> quoted text")
        check(quoted?.map(\.quote) == [false, true], "A quote lost its block quote style")
        check(try notesParagraphs("> outer\n>\n> > inner") == nil, "Notes' format flattened a nested quote")
        // Numbered lists keep their starting number in the HTML, as in RTF.
        check(try NoteCopy.copy("# Header\n\n4. alpha\n5. bravo", to: board) && String(decoding: board.data(forType: .html) ?? Data(), as: UTF8.self).contains("<ol start=\"4\""), "Copy's HTML renumbered a list that starts at 4")
        check(try NoteCopy.copy("Just a paragraph.\n\n- and a list", to: board) && board.data(forType: .html) == nil, "Copy wrote HTML for a note with no headings or tables")
        check(try NoteCopy.copyMarkdown(markdown, to: board) && board.string(forType: .string) == markdown && board.data(forType: .rtf) == nil, "Copy Markdown did not write raw Markdown only")
        let table = "| A | B |\n| --- | --- |\n| 1 | 2 |"
        check(try NoteCopy.copy(table, to: board) && board.data(forType: .html) != nil, "Copy dropped the HTML table flavour")
        let change = board.changeCount
        board.clearContents(); board.setString("newer", forType: .string)
        check(try !NoteCopy.copy(markdown, to: board, expectedChange: change) && board.string(forType: .string) == "newer", "Copy overwrote a newer clipboard")
        rejects({ _ = try NoteCopy.copyMarkdown("  \n", to: board) }, "Copy Markdown accepted an empty note")
    }
}
