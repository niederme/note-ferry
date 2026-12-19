import Foundation
import SQLite3

// Wispr Flow import checks (S41), against a made-up Wispr Flow folder. Called from CoreTests.main.
extension CoreTests {
    /// A folder shaped like Wispr Flow's: `flow.sqlite` with a Meetings table, and transcripts.
    final class FakeWispr {
        let directory: URL
        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("note-ferry-wispr-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("meetings"), withIntermediateDirectories: true)
            try exec("""
                PRAGMA journal_mode=WAL;
                CREATE TABLE Meetings (id VARCHAR(36) PRIMARY KEY, title TEXT, notes TEXT, summary TEXT, speakerMap TEXT,
                  createdAt DATETIME NOT NULL, modifiedAt DATETIME NOT NULL, endedAt INTEGER, isDeleted TINYINT(1) NOT NULL DEFAULT 0,
                  finalized TINYINT(1) NOT NULL DEFAULT 0, transcriptReady TINYINT(1) NOT NULL DEFAULT 0, refineStatus TEXT,
                  latestRecordingStopSeq INTEGER NOT NULL DEFAULT 0, refinePipelineRanThroughStopSeq INTEGER NOT NULL DEFAULT 0,
                  calendarOccurrenceStartAtUtc INTEGER, recordedMs INTEGER, speakerAssignments TEXT, participantNames TEXT);
                """)
        }
        func exec(_ sql: String) throws {
            var db: OpaquePointer?
            guard sqlite3_open(directory.appendingPathComponent("flow.sqlite").path, &db) == SQLITE_OK else { throw AppError.message("open") }
            defer { sqlite3_close(db) }
            var error: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else { throw AppError.message(String(cString: error!)) }
        }
        static func quote(_ text: String?) -> String { text.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" } ?? "NULL" }
        func add(_ id: String, title: String = "Harbor sync", created: String, endedMs: Int64, recordedMs: Int64? = nil, calendarMs: Int64? = nil,
                 finalized: Bool = true, ready: Bool = true, status: String? = "complete", stops: (Int, Int) = (1, 1), deleted: Bool = false,
                 assignments: String? = nil, invitees: String? = nil, lines: [String]? = nil) throws {
            try exec("""
                INSERT OR REPLACE INTO Meetings (id, title, createdAt, modifiedAt, endedAt, isDeleted, finalized, transcriptReady, refineStatus,
                  latestRecordingStopSeq, refinePipelineRanThroughStopSeq, calendarOccurrenceStartAtUtc, recordedMs, speakerAssignments, participantNames)
                VALUES ('\(id)', \(Self.quote(title)), '\(created)', '\(created)', \(endedMs), \(deleted ? 1 : 0), \(finalized ? 1 : 0), \(ready ? 1 : 0),
                  \(Self.quote(status)), \(stops.0), \(stops.1), \(calendarMs.map(String.init) ?? "NULL"), \(recordedMs.map(String.init) ?? "NULL"),
                  \(Self.quote(assignments)), \(Self.quote(invitees)));
                """)
            if let lines { try write(id, lines) }
        }
        func write(_ id: String, _ lines: [String]) throws {
            let folder = directory.appendingPathComponent("meetings/\(id)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("refined.ndjson"), atomically: true, encoding: .utf8)
        }
        static func segment(_ speaker: Int, _ text: String) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: ["id": UUID().uuidString, "timestamp": "00:01", "text": text,
                                                                         "speaker": ["id": speaker, "source": "refined", "name": NSNull()]]), as: UTF8.self)
        }
    }

    static func meetingImportTests() throws {
        let wispr = try FakeWispr()
        defer { try? FileManager.default.removeItem(at: wispr.directory) }
        let source = WisprFlowSource(directory: wispr.directory)
        check(source.isInstalled, "The made-up Wispr Flow folder wasn't found")
        try source.checkFormat()
        check(!WisprFlowSource(directory: wispr.directory.appendingPathComponent("missing")).isInstalled, "A missing Wispr Flow counted as installed")

        // 2026-12-14 09:00 EST is 14:00 UTC.
        let nine: Int64 = 1_797_256_800_000
        let hour: Int64 = 3_600_000
        let words = String(repeating: "we should ship the beta on March third ", count: 4)
        let talk = [FakeWispr.segment(1, "Thanks for joining. " + words), FakeWispr.segment(2, "Engineering can be ready. " + words),
                    FakeWispr.segment(2, "If we cut offline sync."), FakeWispr.segment(3, "I'll draft the invite. " + words),
                    FakeWispr.segment(4, "Sounds good."), FakeWispr.segment(1, "Great, thanks.")]
        let assignments = #"{"1":{"user":null,"dom":null,"mic":null,"llm":{"name":"Guess Name"}},"2":{"user":{"name":"Leo Park"},"llm":{"name":"Wrong Guess"}},"3":{"user":null,"llm":null},"4":{}}"#
        try wispr.add("ready", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour, recordedMs: hour, assignments: assignments,
                      invitees: #"["Priya Raman","Leo Park","Sam Lee"]"#, lines: talk)
        try wispr.add("unfinished", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour, finalized: false, lines: talk)
        // Seen on a real resumed meeting: finalized and complete, but refined only up to the pause.
        try wispr.add("resumed", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + 3 * hour, stops: (2, 1), lines: talk)
        try wispr.add("refining", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour, status: "awaiting_audio", lines: talk)
        try wispr.add("no-file", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour)
        try wispr.add("old", created: "2026-12-10 09:00:00.000 -05:00", endedMs: nine - 96 * hour, lines: talk)
        try wispr.add("gone", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour, deleted: true, lines: talk)

        let since = Date(timeIntervalSince1970: Double(nine) / 1000)
        let listed = Dictionary(uniqueKeysWithValues: try source.meetings(endedSince: since).map { ($0.id, $0) })
        check(listed["old"] == nil, "A meeting that ended before the switch was turned on was listed")
        check(listed["ready"]?.waitingFor == nil && listed["ready"]?.transcriptStamp != nil, "A finished meeting wasn't ready")
        check(listed["unfinished"]?.waitingFor != nil, "An unfinalized meeting was ready")
        check(listed["resumed"]?.waitingFor?.contains("resumed") == true, "A resumed meeting refined only up to its pause was ready")
        check(listed["refining"]?.waitingFor != nil, "A meeting still refining was ready")
        check(listed["no-file"]?.waitingFor != nil, "A meeting without a refined transcript was ready")
        check(listed["gone"]?.isDeleted == true, "A deleted meeting wasn't flagged")

        let meeting = try source.meeting("ready", stamp: source.stamp("ready"))
        check(meeting.speaker("1").name == "Guess Name" && meeting.speaker("1").origin == "llm", "A guessed name wasn't used")
        check(meeting.speaker("2").name == "Leo Park" && meeting.speaker("2").origin == "user", "The person's own correction didn't win over a guess")
        check(meeting.speaker("3").name == nil && meeting.speaker("3").label == "Speaker 3", "An unnamed speaker got a name")
        check(meeting.sourceText.hasPrefix("Guess Name: Thanks for joining.") && meeting.sourceText.contains("Leo Park: Engineering can be ready. ")
              && meeting.sourceText.contains("If we cut offline sync.\n\nSpeaker 3: I'll draft"), "Turns weren't joined and labelled: \(meeting.sourceText.prefix(300))")
        check(meeting.context.contains("Speakers: Guess Name, Leo Park, Speaker 3, Speaker 4.") && meeting.context.hasPrefix("Meeting: Harbor sync."),
              "The context doesn't name the speakers: \(meeting.context)")
        check(Calendar.current.isDate(meeting.startedAt, inSameDayAs: since) && meeting.dateSource == "Wispr Flow", "The recording start wasn't the date")
        let questions = meeting.speakerQuestions
        check(questions.count == 1 && questions[0].question.contains("Speaker 3") && meeting.sourceText.contains(questions[0].excerpt)
              && questions[0].options == ["Priya Raman", "Sam Lee"], "Unnamed speakers weren't asked about well: \(questions)")
        check(InterviewBatch(questions: questions).questions.allSatisfy { $0.excerpt.isEmpty || meeting.sourceText.contains($0.excerpt) }, "A speaker question quoted text that isn't in the source")

        // A note made days ahead of a calendar meeting takes the calendar start.
        try wispr.add("ahead", created: "2026-12-11 08:00:00.000 -05:00", endedMs: nine + hour, recordedMs: hour, calendarMs: nine, lines: talk)
        let ahead = try source.meeting("ahead", stamp: source.stamp("ahead"))
        check(ahead.startedAt == since && ahead.dateSource.contains("calendar"), "A note made ahead of its meeting took the wrong date")
        // The read rechecks: a resume committed after the listing, or a replaced file, isn't read.
        try wispr.add("racing", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour, lines: talk)
        let racingStamp = source.stamp("racing")
        try wispr.exec("UPDATE Meetings SET latestRecordingStopSeq = 2 WHERE id = 'racing';")
        rejects({ _ = try source.meeting("racing", stamp: racingStamp) }, "A meeting resumed after it was listed was read")
        try wispr.exec("UPDATE Meetings SET latestRecordingStopSeq = 1 WHERE id = 'racing';")
        try wispr.write("racing", Array(talk.prefix(2)))
        rejects({ _ = try source.meeting("racing", stamp: racingStamp) }, "A transcript replaced after it settled was read")
        check((try? source.meeting("racing", stamp: source.stamp("racing"))) != nil, "A settled transcript couldn't be read")
        check(WisprFlowSource.waitingFor(["finalized": Int64(1), "latestRecordingStopSeq": Int64(1)]) != nil, "An unknown refined-through counted as finished")
        try wispr.add("racing", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour, deleted: true)

        // The context always fits Summarize's limit, naming whole speakers only.
        var crowd = meeting
        crowd.title = String(repeating: "Quarterly planning ", count: 15)
        crowd.speakers = (1...12).map { MeetingSpeaker(id: "\($0)", name: "Speaker Number \($0) " + String(repeating: "Longname", count: 8)) }
        crowd.segments = (1...12).map { MeetingSegment(speaker: "\($0)", text: "Hello.") }
        check((try? SummaryContext.validate(crowd.context)) != nil && crowd.context.hasSuffix("more.")
              && crowd.speakers.filter { crowd.context.contains($0.name!) }.count >= 1, "A long attendee list broke the context limit: \(crowd.context.count)")
        check(MeetingImporter.maxSourceBytes == LibraryStore.maxTextBytes, "The importer's size limit doesn't match the library's")
        var invited = meeting
        invited.invitees = ["  priya raman ", "Priya Raman", "leo park", "", "Sam Lee", "Ana Ruiz"]
        check(invited.speakerQuestions.first?.options == ["priya raman", "Sam Lee", "Ana Ruiz"], "Invitee options weren't trimmed and deduped: \(invited.speakerQuestions.first?.options ?? [])")

        try wispr.write("broken", [FakeWispr.segment(1, "Hello"), "{\"text\": \"cut off"])
        try wispr.add("broken", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour)
        rejects({ _ = try source.meeting("broken", stamp: source.stamp("broken")) }, "A half-written transcript was read")
        try wispr.add("broken", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour, deleted: true)

        // The importer, with a real library.
        let (store, folder) = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "me.nieder.note-ferry.meeting-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = MeetingSourceSettings(defaults: defaults)
        let queueURL = folder.appendingPathComponent("meeting-imports.json")
        var failNextSave = false
        func importer(_ queue: MeetingQueue) -> MeetingImporter {
            MeetingImporter(sources: [source], settings: settings, queue: queue, settleTime: 20) { meeting in
                if failNextSave { failNextSave = false; throw AppError.message("The disk is full.") }
                return try store.importMeeting(meeting, provider: .claude)
            }
        }
        let first = importer(MeetingQueue(url: queueURL))
        check(first.reconcile(now: since.addingTimeInterval(7200)).isEmpty, "A source that's off imported something")
        settings.setEnabled(WisprFlowSource.sourceID, true, now: since)
        let start = since.addingTimeInterval(7200)
        check(first.reconcile(now: start).isEmpty, "A meeting was imported before its transcript settled")
        check(first.queue[WisprFlowSource.sourceID, "ready"]?.detail?.contains("settle") == true, "The settling meeting wasn't queued")
        check(first.reconcile(now: start.addingTimeInterval(5)).isEmpty, "A meeting was imported before the settle time passed")
        let made = first.reconcile(now: start.addingTimeInterval(25))
        check(made.count == 2 && Set(made.map(\.title)) == ["Harbor sync"], "Finished meetings weren't imported once each: \(made)")
        let readyNote = try XCTUnwrapNote(store, made, meeting: "ready")
        check(readyNote.importSource == WisprFlowSource.sourceID && readyNote.importID == "ready" && readyNote.meetingDateSource == "Wispr Flow"
              && readyNote.meetingDate == meeting.startedAt && readyNote.contextText == meeting.context, "The imported note lost where it came from")
        check(try store.source(for: readyNote.id)?.text == meeting.sourceText, "The imported note's source isn't the transcript")
        let progress = InterviewProgress.decode(readyNote.interviewJSON)
        check(readyNote.status == .interviewing && progress?.pending.map(\.question) == questions && progress?.sourceRevisionID == readyNote.sourceRevisionID,
              "The speaker question wasn't waiting on the note")
        check(try store.notes(in: .readyToSummarize).contains { $0.id == readyNote.id }, "The imported meeting isn't in Ready to Summarize")
        check(first.reconcile(now: start.addingTimeInterval(60)).isEmpty, "A meeting was imported twice")
        check(first.queue[WisprFlowSource.sourceID, "resumed"]?.state == .waiting && first.queue[WisprFlowSource.sourceID, "gone"] == nil,
              "Waiting and deleted meetings weren't kept apart")

        // The queue survives a restart; losing it still never makes a second note.
        let reopened = importer(MeetingQueue(url: queueURL))
        check(reopened.queue[WisprFlowSource.sourceID, "ready"]?.state == .imported && reopened.reconcile(now: start.addingTimeInterval(90)).isEmpty,
              "The queue didn't survive a restart")
        try FileManager.default.removeItem(at: queueURL)
        let forgetful = importer(MeetingQueue(url: queueURL))
        _ = forgetful.reconcile(now: start.addingTimeInterval(100))
        let readyCount = try store.notes(in: .all).filter { $0.importID == "ready" }.count
        check(forgetful.reconcile(now: start.addingTimeInterval(130)).isEmpty && readyCount == 1,
              "A lost queue made a second note for the same meeting")

        // A resumed meeting waits until Wispr Flow refines the rest, then settles before import.
        try wispr.add("resumed", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + 3 * hour, stops: (2, 2), lines: talk + [FakeWispr.segment(1, "After the pause.")])
        check(forgetful.reconcile(now: start.addingTimeInterval(200)).isEmpty, "A newly refined resumed meeting skipped settling")
        let resumed = forgetful.reconcile(now: start.addingTimeInterval(230))
        check(resumed.count == 1, "The resumed meeting wasn't imported once refined")
        let resumedText = try store.source(for: resumed[0].noteID)?.text ?? ""
        check(resumedText.hasSuffix("Speaker 1: Great, thanks. After the pause."), "The resumed meeting lost its second part")

        // A transcript that changes while settling starts the wait again.
        try wispr.add("late", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + 2 * hour, lines: talk)
        _ = forgetful.reconcile(now: start.addingTimeInterval(300))
        try wispr.write("late", talk + [FakeWispr.segment(4, "One more thing about the launch date and the invite list.")])
        check(forgetful.reconcile(now: start.addingTimeInterval(330)).isEmpty, "A transcript still changing was imported")
        check(forgetful.reconcile(now: start.addingTimeInterval(355)).count == 1, "A settled transcript wasn't imported")

        // Turning the switch off drops waiting meetings; imported ones stay known.
        try wispr.add("waiting", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + 2 * hour, finalized: false, lines: talk)
        _ = forgetful.reconcile(now: start.addingTimeInterval(400))
        settings.setEnabled(WisprFlowSource.sourceID, false)
        forgetful.queue.dropWaiting(source: WisprFlowSource.sourceID)
        check(forgetful.queue[WisprFlowSource.sourceID, "waiting"] == nil && forgetful.queue[WisprFlowSource.sourceID, "ready"]?.state == .imported,
              "Turning the source off kept waiting meetings or forgot imported ones")
        check(forgetful.reconcile(now: start.addingTimeInterval(500)).isEmpty, "A source turned off kept importing")

        // Imports turned off mid-pass save nothing, and the meeting imports once they're back on.
        settings.setEnabled(WisprFlowSource.sourceID, true, now: since)
        try wispr.add("gated", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + 2 * hour, lines: talk)
        _ = forgetful.reconcile(now: start.addingTimeInterval(700))
        let gatedNone = forgetful.reconcile(now: start.addingTimeInterval(730), gate: { _ in false }).isEmpty
        let gatedSaved = try store.notes(in: .all).contains { $0.importID == "gated" }
        check(gatedNone && !gatedSaved, "A pass stopped before saving still made a note")
        check(forgetful.reconcile(now: start.addingTimeInterval(760), gate: { save in try save(); return true }).count == 1, "The meeting wasn't imported once allowed")

        // A failed save is tried again later instead of dropped.
        try wispr.add("retry", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + 2 * hour, lines: talk)
        _ = forgetful.reconcile(now: start.addingTimeInterval(800))
        failNextSave = true
        check(forgetful.reconcile(now: start.addingTimeInterval(830)).isEmpty && forgetful.queue[WisprFlowSource.sourceID, "retry"]?.state == .waiting
              && forgetful.lastError[WisprFlowSource.sourceID] != nil, "A failed save wasn't kept to retry and reported")
        check(forgetful.reconcile(now: start.addingTimeInterval(840)).isEmpty, "A failed save was retried without waiting")
        let retried = forgetful.reconcile(now: start.addingTimeInterval(870))
        check(retried.count == 1 && forgetful.lastError[WisprFlowSource.sourceID] == nil,
              "A failed save wasn't retried once the disk recovered")

        // A meeting whose note was deleted for good never comes back, even with the queue lost.
        let retryID = try XCTUnwrapNote(store, [], meeting: "retry", all: true).id
        try store.deleteNoteNow(retryID)
        try FileManager.default.removeItem(at: queueURL)
        let amnesiac = importer(MeetingQueue(url: queueURL))
        _ = amnesiac.reconcile(now: start.addingTimeInterval(900))
        let backAgain = amnesiac.reconcile(now: start.addingTimeInterval(930))
        let retryNotes = try store.notes(in: .all).filter { $0.importID == "retry" }
        check(backAgain.isEmpty && retryNotes.isEmpty, "A meeting deleted for good was imported again")

        // A settling meeting that drops out of the listing isn't waited on.
        try wispr.add("vanishing", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + 2 * hour, lines: talk)
        _ = forgetful.reconcile(now: start.addingTimeInterval(950))
        check(forgetful.nextCheck == start.addingTimeInterval(970), "A settling meeting didn't ask for a follow-up when it settles")
        try wispr.exec("DELETE FROM Meetings WHERE id = 'vanishing';")
        _ = forgetful.reconcile(now: start.addingTimeInterval(1000))
        check(forgetful.queue[WisprFlowSource.sourceID, "vanishing"] == nil && forgetful.nextCheck == nil,
              "A meeting no longer listed kept asking for follow-ups")

        // History off, a meeting ends, history on: that meeting never arrives, even after a relaunch.
        let offAt = since.addingTimeInterval(3 * 3600)
        settings.pause(WisprFlowSource.sourceID, at: offAt)
        let relaunched = MeetingSourceSettings(defaults: defaults)
        check(relaunched.pausedSince(WisprFlowSource.sourceID) == offAt, "History being off wasn't remembered")
        try wispr.add("while-off", created: "2026-12-14 12:05:00.000 -05:00", endedMs: Int64(offAt.timeIntervalSince1970 * 1000) + 600_000, lines: talk)
        relaunched.resume(WisprFlowSource.sourceID, at: offAt.addingTimeInterval(1200))
        check(relaunched.pausedSince(WisprFlowSource.sourceID) == nil, "History coming back didn't end the pause")
        _ = forgetful.reconcile(now: offAt.addingTimeInterval(1200))
        let afterGap = forgetful.reconcile(now: offAt.addingTimeInterval(1300))
        let gapNotes = try store.notes(in: .all).filter { $0.importID == "while-off" }
        check(afterGap.isEmpty && gapNotes.isEmpty, "A meeting that ended while history was off was imported")
        try wispr.add("after-on", created: "2026-12-14 12:30:00.000 -05:00", endedMs: Int64(offAt.timeIntervalSince1970 * 1000) + 1_800_000, lines: talk)
        _ = forgetful.reconcile(now: offAt.addingTimeInterval(1900))
        check(forgetful.reconcile(now: offAt.addingTimeInterval(1930)).count == 1, "A meeting after history came back wasn't imported")
        settings.moveCutoff(WisprFlowSource.sourceID, to: since)
        check(settings.enabledSince(WisprFlowSource.sourceID) == offAt.addingTimeInterval(1200), "The cutoff moved back")

        // S42: a revised transcript is noticed by meeting id, after it settles, and Update Source
        // replaces the source without touching the summary.
        let watched = try XCTUnwrapNote(store, [], meeting: "ready", all: true)
        try store.saveBody(watched.id, markdown: "# Summary\n\nShip in March.")
        let rev = offAt.addingTimeInterval(2000)
        // Imported by the S41 build: no revision key or source fingerprint yet.
        if var legacy = forgetful.queue[WisprFlowSource.sourceID, "ready"] {
            legacy.revisionKey = nil; legacy.sourceFingerprint = nil; legacy.contextFingerprint = nil
            forgetful.queue[WisprFlowSource.sourceID, "ready"] = legacy
        }
        forgetful.noteContent = { id in
            guard let note = try? store.note(id) else { return nil }
            return ((try? store.source(for: id))??.text, note.contextText)
        }
        // Before the first look: a new title, and a change only in who named a speaker. Neither
        // changes what the note would get, so neither is offered.
        let reorigined = assignments.replacingOccurrences(of: #""2":{"user":{"name":"Leo Park"},"llm":{"name":"Wrong Guess"}}"#, with: #""2":{"dom":{"name":"Leo Park"}}"#)
        try wispr.exec("UPDATE Meetings SET title = 'Renamed sync', speakerAssignments = \(FakeWispr.quote(reorigined)), modifiedAt = '2026-12-14 13:00:00.000 -05:00' WHERE id = 'ready';")
        _ = forgetful.reconcile(now: rev)
        _ = forgetful.reconcile(now: rev.addingTimeInterval(30))
        check(forgetful.revised.isEmpty && forgetful.pendingRevision(noteID: watched.id) == nil,
              "A title change or a change in who named a speaker counted as a revised transcript")
        check(forgetful.queue[WisprFlowSource.sourceID, "ready"]?.sourceFingerprint != nil, "An S41 import didn't get a baseline on its first look")
        check(forgetful.queue[WisprFlowSource.sourceID, "ready"]?.contextFingerprint == nil,
              "An S41 note's context was taken as imported though it no longer matches Wispr Flow's")
        _ = forgetful.reconcile(now: rev.addingTimeInterval(40))
        _ = forgetful.reconcile(now: rev.addingTimeInterval(70))
        let renamed = assignments.replacingOccurrences(of: #""3":{"user":null,"llm":null}"#, with: #""3":{"user":{"name":"Priya Raman"}}"#)
        func setAssignments(_ value: String, _ modified: String) throws {
            try wispr.exec("UPDATE Meetings SET speakerAssignments = \(FakeWispr.quote(value)), modifiedAt = '\(modified)' WHERE id = 'ready';")
        }
        try setAssignments(renamed, "2026-12-14 13:05:00.000 -05:00")
        try wispr.add("ready-twin", title: "Harbor sync", created: "2026-12-14 09:00:00.000 -05:00", endedMs: nine + hour, lines: talk)
        check(forgetful.reconcile(now: rev.addingTimeInterval(80)).isEmpty && forgetful.revised.isEmpty, "A revision was noticed before it settled")
        check(forgetful.reconcile(now: rev.addingTimeInterval(85)).isEmpty && forgetful.revised.isEmpty, "A revision was noticed before it settled")
        _ = forgetful.reconcile(now: rev.addingTimeInterval(110))
        check(forgetful.revised.map(\.noteID) == [watched.id] && forgetful.pendingRevision(noteID: watched.id)?.id == "ready",
              "A renamed speaker in Wispr Flow wasn't noticed for its note")
        _ = forgetful.reconcile(now: rev.addingTimeInterval(140))
        check(forgetful.revised.isEmpty, "The same revision was announced twice")
        let offered = forgetful.pendingToken(noteID: watched.id)!
        func update(_ token: String, replacingEdits: Bool, note: UUID? = nil) throws {
            try forgetful.applyRevision(source: WisprFlowSource.sourceID, id: "ready", token: token) { meeting, entry in
                try store.updateSource(note ?? watched.id, from: meeting, importedSource: entry.sourceFingerprint,
                                       importedContext: entry.contextFingerprint, replacingEdits: replacingEdits)
            }
        }
        // Changed again right before Update Source: nothing is written, and the new one is offered once settled.
        try setAssignments(renamed.replacingOccurrences(of: "Priya Raman", with: "Priya R."), "2026-12-14 13:10:00.000 -05:00")
        let beforeClick = try store.source(for: watched.id)?.text
        rejects({ try update(offered, replacingEdits: false) }, "A revision that changed after it was offered was applied")
        check(try store.source(for: watched.id)?.text == beforeClick && forgetful.pendingRevision(noteID: watched.id) == nil,
              "A changed revision was written, or still offered")
        _ = forgetful.reconcile(now: rev.addingTimeInterval(200))
        _ = forgetful.reconcile(now: rev.addingTimeInterval(230))
        let newer = forgetful.pendingToken(noteID: watched.id)
        check(newer != nil && newer != offered, "The newer revision wasn't offered once it settled")
        // Back to what was imported: the offer goes away.
        try setAssignments(assignments, "2026-12-14 13:15:00.000 -05:00")
        _ = forgetful.reconcile(now: rev.addingTimeInterval(260))
        _ = forgetful.reconcile(now: rev.addingTimeInterval(290))
        check(forgetful.pendingRevision(noteID: watched.id) == nil, "A revision reverted in Wispr Flow was still offered")
        try setAssignments(renamed, "2026-12-14 13:20:00.000 -05:00")
        _ = forgetful.reconcile(now: rev.addingTimeInterval(320))
        _ = forgetful.reconcile(now: rev.addingTimeInterval(350))
        let token = forgetful.pendingToken(noteID: watched.id)!
        // Only the live note for this meeting is updated.
        let twinID = try store.notes(in: .all).first { $0.importID == "after-on" }!.id
        rejects({ try update(token, replacingEdits: true, note: twinID) }, "Update Source wrote to another meeting's note")
        // An edited source isn't replaced without asking; a context the person changed is kept.
        let importedText = try store.source(for: watched.id)?.text ?? ""
        try store.saveSource(watched.id, text: importedText + " My note.", context: "My context.")
        rejects({ try update(token, replacingEdits: false) }, "Update Source replaced an edited source without asking")
        // The approval covers the note as it was when asked: a change since then isn't replaced.
        let askedAt = try store.note(watched.id).revisionID
        try store.saveContext(watched.id, "My context.")
        try store.saveSource(watched.id, text: importedText + " My note, edited again.", context: "My context.")
        rejects({ try forgetful.applyRevision(source: WisprFlowSource.sourceID, id: "ready", token: token) { meeting, entry in
            try store.updateSource(watched.id, from: meeting, importedSource: entry.sourceFingerprint, importedContext: entry.contextFingerprint,
                                   replacingEdits: true, expectedRevision: askedAt)
        } }, "Update Source replaced a source changed after the person approved it")
        check(try (store.source(for: watched.id)?.text ?? "").hasSuffix("edited again.") == true && true, "A newer edit was replaced")
        check(forgetful.pendingRevision(noteID: watched.id) != nil, "A refused update cleared the revision")
        try update(token, replacingEdits: true)
        let updated = try store.note(watched.id)
        let updatedSource = try store.source(for: watched.id)?.text ?? ""
        check(updatedSource.contains("Priya Raman: I'll draft the invite.") && updated.bodyMarkdown.contains("Ship in March."),
              "Update Source didn't bring in the new names, or changed the summary")
        check(updated.contextText == "My context.", "Update Source replaced context the person wrote")
        check(forgetful.pendingRevision(noteID: watched.id) == nil, "The revision still showed after Update Source")
        _ = forgetful.reconcile(now: rev.addingTimeInterval(380))
        check(forgetful.revised.isEmpty && forgetful.pendingRevision(noteID: watched.id) == nil, "An applied revision came back")
        // A note in Recently Deleted isn't updated.
        try setAssignments(assignments, "2026-12-14 13:25:00.000 -05:00")
        _ = forgetful.reconcile(now: rev.addingTimeInterval(400))
        _ = forgetful.reconcile(now: rev.addingTimeInterval(430))
        let lastToken = forgetful.pendingToken(noteID: watched.id)!
        try store.deleteNote(watched.id)
        rejects({ try update(lastToken, replacingEdits: true) }, "Update Source changed a note in Recently Deleted")
        _ = try store.recoverNote(watched.id)
        // Past two weeks, a meeting isn't watched for new revisions.
        try setAssignments(renamed, "2026-12-14 13:30:00.000 -05:00")
        let later = since.addingTimeInterval(15 * 86400)
        if var entry = forgetful.queue[WisprFlowSource.sourceID, "after-on"] { entry.pendingSourceFingerprint = nil; forgetful.queue[WisprFlowSource.sourceID, "after-on"] = entry }
        try wispr.exec("UPDATE Meetings SET speakerAssignments = \(FakeWispr.quote(renamed)), modifiedAt = '2026-12-14 13:35:00.000 -05:00' WHERE id = 'after-on';")
        _ = forgetful.reconcile(now: later)
        _ = forgetful.reconcile(now: later.addingTimeInterval(30))
        check(forgetful.pendingRevision(noteID: twinID) == nil, "A meeting older than two weeks was watched for revisions")

        // A changed format stops imports with a clear error, rather than guessing.
        try wispr.exec("ALTER TABLE Meetings RENAME COLUMN finalized TO isFinal;")
        settings.setEnabled(WisprFlowSource.sourceID, true, now: since)
        _ = forgetful.reconcile(now: start.addingTimeInterval(600))
        check(forgetful.lastError[WisprFlowSource.sourceID]?.contains("format") == true, "A changed Wispr Flow format wasn't reported")
    }

    static func XCTUnwrapNote(_ store: LibraryStore, _ made: [MeetingImporter.Imported], meeting id: String, all: Bool = false) throws -> LibraryNote {
        let notes = all ? try store.notes(in: .all) : try made.map { try store.note($0.noteID) }
        guard let note = notes.first(where: { $0.importID == id }) else {
            fatalError("No note was imported for \(id)")
        }
        return note
    }
}
