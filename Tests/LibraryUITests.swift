// Library window checks appended to an isolated copy of main.swift by test-library-ui.sh.
// Uses an in-memory library and its own defaults suite. No network, model requests or
// clipboard writes: summaries come from Tests/fixture.json and are recorded the way finish() does.
var libraryChecks = 0
func verify(_ condition: @autoclosure () throws -> Bool, _ message: String) {
    libraryChecks += 1
    if (try? condition()) != true { fputs("FAIL: \(message)\n", stderr); exit(1) }
}
func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
func spin(_ seconds: TimeInterval = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
func capture(_ window: NSWindow, _ name: String) throws {
    window.contentView!.layoutSubtreeIfNeeded()
    spin(0.1)
    let view = window.contentView!.superview!
    if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/library-ui/\(name).png"))
    }
}
/// Types into the editor the way a person does, so textDidChange runs.
func type(_ text: String, into view: NSTextView) {
    view.window?.makeFirstResponder(view)
    view.selectAll(nil)
    view.insertText(text, replacementRange: view.selectedRange())
}

let testApplication = NSApplication.shared
testApplication.setActivationPolicy(.prohibited)
UserDefaults.standard.register(defaults: ["hasCompletedProviderOnboarding": true])
let suite = "me.nieder.note-ferry.library-checks.\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suite)!
let history = HistorySettings(defaults: defaults)
let store = try LibraryStore(directory: nil)
let summary = try JSONDecoder().decode(Summary.self, from: Data(contentsOf: URL(fileURLWithPath: "Tests/fixture.json")))

// An upgrade from 2.1: no history choice yet, so the app asks once and keeps nothing until then.
let app = AppDelegate()
app.history = history
app.makeLibraryStore = { store }
app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
spin()
verify(app.library == nil, "History is on before a choice")
verify(app.columns.splitViewItems.count == 1, "Library columns show before a choice")
let choice = app.historyChoiceWindow
verify(choice.window?.isVisible == true, "Upgrade launch didn't ask about note history")
verify(choice.keepButton.state == .off && choice.dontKeepButton.state == .off, "A history choice was preselected")
verify(!choice.continueButton.isEnabled, "Continue is available with no choice")
verify(!choice.keepSourceToggle.isEnabled, "Keep source text is available before Keep my notes")
type("Unsaved before the choice", into: app.preview)
verify(try store.notes(in: .all).isEmpty, "Text was saved before choosing to keep notes")
try capture(choice.window!, "history-choice")
choice.dontKeepButton.performClick(nil)
verify(choice.continueButton.isEnabled, "Continue stays off after a choice")
verify(!choice.keepSourceToggle.isEnabled, "Keep source text is available with Don't keep notes")
choice.keepButton.performClick(nil)
verify(choice.dontKeepButton.state == .off, "Both history choices are on")
verify(choice.keepSourceToggle.isEnabled, "Keep source text stays off after Keep my notes")
choice.continueButton.performClick(nil)
verify(history.choice == .keep && history.keepSourceText, "The history choice wasn't saved")
verify(app.library != nil, "Keep my notes didn't open the library")
verify(app.columns.splitViewItems.count == 3, "The window doesn't have three columns")
verify(app.window.minSize.width >= 900 || app.window.minSize.width == app.window.screen?.visibleFrame.width, "The library window can be narrower than 900 points")

// Text already in the window becomes the first note once history is on.
try app.sourceAutosaver?.flush()
var notes = try store.notes(in: .all)
verify(notes.count == 1, "Text in the window didn't become a note")
verify(try store.source(for: notes[0].id)?.text == "Unsaved before the choice", "The first note's source is wrong")
let firstID = notes[0].id
verify(app.currentNoteID == firstID, "The new note isn't the open note")

// Typing autosaves without a Save command.
type("Jamie: The NOVA proposal is ready. Alex will review pricing tomorrow.", into: app.preview)
type("NOVA is our scheduling project.", into: app.contextEditor)
verify(app.sourceAutosaver?.hasUnsavedChanges == true, "Typing didn't queue a save")
let saveDeadline = Date().addingTimeInterval(3)
while app.sourceAutosaver?.hasUnsavedChanges == true && Date() < saveDeadline { spin() }
verify(app.sourceAutosaver?.hasUnsavedChanges == false, "Autosave didn't save within its interval")
verify(try store.source(for: firstID)?.text == "Jamie: The NOVA proposal is ready. Alex will review pricing tomorrow.", "Autosave saved the wrong source")
verify(try store.note(firstID).contextText == "NOVA is our scheduling project.", "Autosave didn't save context")
verify(app.library!.list.rows.count == 1, "The list doesn't show the note")
verify(try store.notes(in: .readyToSummarize).map(\.id) == [firstID], "The note isn't ready to summarize")

// A summary is recorded on the open note, with Undo Summarize.
app.operation = .codex
app.raw = app.preview.string
app.summaryDate = Date()
app.prepareLibrarySummary(date: app.summaryDate!)
verify(app.summaryTarget?.noteID == firstID, "The summary isn't aimed at the open note")
app.display(summary)
app.recordLibrarySummary(summary, usage: TokenUsage(input: 10, output: 5))
var first = try store.note(firstID)
verify(first.summaryJSON != nil && first.bodyMarkdown == app.resultMarkdown, "The summary wasn't saved to the note")
verify(first.providerID == ProviderID.codex && first.usageJSON?.contains("\"input\":10") == true, "Provider or usage wasn't recorded")
verify(first.meetingDate != nil, "Summarizing didn't date the note")
verify(app.library!.list.rows.count == 1 && first.listTitle == "Launch planning", "The list title isn't the summary title")
verify(try store.notes(in: .readyToSummarize).isEmpty, "A summarized note is still ready to summarize")
verify(!app.noteViewPicker.isHidden && app.noteViewPicker.selectedSegment == 0, "Summary/Source switch is missing")
let undoItem = NSMenuItem(title: "Undo Summarize", action: #selector(AppDelegate.undoSummarize), keyEquivalent: "")
verify(app.validateMenuItem(undoItem), "Undo Summarize is unavailable after a summary")

// The Source switch shows the source; editing it marks the summary out of date.
app.noteViewPicker.selectedSegment = 1
app.showNoteView(app.noteViewPicker)
verify(app.mode == .input && app.preview.string.hasPrefix("Jamie:"), "Source view doesn't show the source")
type("Jamie: The NOVA proposal is ready. Casey will send it.", into: app.preview)
try app.sourceAutosaver?.flush()
verify(try store.note(firstID).summaryMayBeOutOfDate, "Editing the source didn't mark the summary out of date")
verify(!app.validateMenuItem(undoItem), "Undo Summarize offered after the source changed")
app.noteViewPicker.selectedSegment = 0
app.showNoteView(app.noteViewPicker)
verify(app.mode == .result && app.detail.stringValue.contains("source changed"), "The summary doesn't say it may be out of date")
try capture(app.window, "library-summary")

// ⌘N starts an empty note that isn't saved until it has text.
app.newNote()
verify(app.currentNoteID == nil && app.preview.string.isEmpty && app.mode == .input, "New Note didn't clear the editor")
verify(try store.notes(in: .all).count == 1, "New Note saved an empty note")
type("# Launch checklist\n\n- Ship the build\n- Tell the team", into: app.preview)
let secondID = app.currentNoteID!
verify(secondID != firstID, "Typing after New Note edited the old note")

// Format Only keeps the input as the body.
app.operation = .format
app.raw = app.preview.string
app.resultMarkdown = app.preview.string
app.displayRich(try MarkdownFormatter.render(app.preview.string))
app.recordLibraryFormat()
var second = try store.note(secondID)
verify(second.kind == .format && second.bodyMarkdown.hasPrefix("# Launch checklist"), "Format Only wasn't saved as the body")
verify(second.listTitle == "Launch checklist", "A formatted note's title isn't its heading")

// Opening a note from the list saves the one you leave and shows the other.
app.newNote()
type("Draft that is still being written", into: app.preview)
let thirdID = app.currentNoteID!
app.library!.open(firstID)
verify(app.currentNoteID == firstID && app.mode == .result, "Opening a summarized note didn't show its summary")
verify(try store.source(for: thirdID)?.text == "Draft that is still being written", "Switching notes lost the draft")
verify(app.snapshot == nil, "Opening a note touched the clipboard")
app.newNote()
app.library!.open(secondID)
verify(try store.notes(in: .all).count == 3, "An empty note was left behind after switching")

// Notes can't change while a summary runs.
app.mode = .processing
verify(!app.library!.canSwitchNotes(), "The list allows switching notes during a summary")
app.library!.list.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
verify(app.currentNoteID == secondID, "Selecting a row switched notes during a summary")
app.mode = .result

// Folders: new notes go in the selected folder, and moving a note changes its folder.
let folder = try store.createFolder(named: "Projects")
app.library!.reload()
app.library!.sidebar.select(.folder(folder.id))
verify(app.library!.list.rows.isEmpty, "A new folder isn't empty")
app.newNote()
type("Folder note", into: app.preview)
try app.sourceAutosaver?.flush()
verify(try store.note(app.currentNoteID!).folderID == folder.id, "⌘N in a folder didn't put the note there")
app.library!.move(firstID, to: folder.id)
verify(try store.notes(in: .folder(folder.id)).count == 2, "Moving a note to a folder didn't work")
verify(app.library!.sidebar.count(for: .folder(folder.id)) == 2, "The folder count is wrong")

// Search matches titles, bodies and kept source text.
app.library!.sidebar.select(.all)
app.library!.setSearch("Casey")
verify(app.library!.list.rows.map(\.noteID) == [firstID], "Search didn't match source text")
app.library!.setSearch("checklist")
verify(app.library!.list.rows.map(\.noteID) == [secondID], "Search didn't match the title")
app.library!.setSearch("")

// Delete moves a note to Recently Deleted, where it's read-only until recovered.
app.library!.open(secondID)
app.deleteCurrentNote()
verify(try store.note(secondID).deletedAt != nil, "Delete didn't move the note to Recently Deleted")
verify(app.currentNoteID == nil, "The deleted note is still open")
app.library!.sidebar.select(.recentlyDeleted)
verify(app.library!.list.rows.map(\.noteID) == [secondID], "Recently Deleted doesn't list the note")
app.library!.open(secondID)
verify(app.viewingDeletedNote && app.summaryBlockReason != nil, "A deleted note can be summarized")
verify(!app.preview.allowsTranscriptPaste, "A deleted note accepts a paste")
try capture(app.window, "library-recently-deleted")
app.library!.recover(secondID)
verify(try store.note(secondID).deletedAt == nil, "Recover didn't put the note back")
verify(!app.viewingDeletedNote, "A recovered note is still read-only")

// With Keep source text off, a summary moves the source to Recently Deleted.
history.keepSourceText = false
app.library!.sidebar.select(.all)
app.newNote()
type("Riley: Budget review moved to Friday.", into: app.preview)
let fourthID = app.currentNoteID!
app.operation = .claude
app.raw = app.preview.string
app.summaryDate = Date()
app.prepareLibrarySummary(date: app.summaryDate!)
app.display(summary)
app.recordLibrarySummary(summary, usage: nil)
verify(try store.source(for: fourthID) == nil && !(try store.note(fourthID).hasSource), "Keep source text off kept the source")
verify(app.noteViewPicker.isHidden, "Source switch shows with no source kept")
app.library!.sidebar.select(.recentlyDeleted)
verify(app.library!.list.rows.contains { if case .source(let source, _) = $0 { return source.noteID == fourthID }; return false }, "The discarded source isn't in Recently Deleted")
app.undoSummarize()
verify(try store.source(for: fourthID)?.text == "Riley: Budget review moved to Friday.", "Undo Summarize didn't bring the source back")
history.keepSourceText = true

// Put Back saves the open note's pending edit first, so it can't overwrite the source put back.
let swapID = try store.createNote().id
try store.saveSource(swapID, text: "Transcript A", context: "")
let swapStart = try store.note(swapID).revisionID
try store.applySummary(swapID, SummaryResult(summaryJSON: "{}", markdown: "# Swap\n\nSummary of A", providerID: ProviderID.codex, startedFromRevision: swapStart), keepSourceText: false)
let sourceA = try store.discardedSources().first { $0.noteID == swapID }!
try store.saveSource(swapID, text: "Transcript B", context: "")
app.library!.sidebar.select(.all)
app.library!.open(swapID)
app.loadOpenNote(preferSource: true)
verify(app.preview.string == "Transcript B", "The source view doesn't show B")
type("Transcript B, edited", into: app.preview)
verify(app.sourceAutosaver?.hasUnsavedChanges == true, "The edit to B isn't pending")
app.library!.putBack(sourceA)
verify(try store.source(for: swapID)?.text == "Transcript A", "Put Back lost the recovered transcript")
verify(try store.discardedSources().contains { $0.noteID == swapID && $0.text == "Transcript B, edited" }, "The pending edit to B wasn't saved before Put Back")
verify(app.preview.string == "Transcript A", "The editor doesn't show the source put back")
spin(1.5)
verify(try store.source(for: swapID)?.text == "Transcript A", "A late autosave overwrote the source put back")

// A failed save stops commands unless the person chooses Discard Changes. Copy Text keeps the edit.
var copiedText: String?
var saveChoice = AppDelegate.FailedSaveChoice.copyText
app.copyUnsavedText = { copiedText = $0 }
app.askAboutFailedSave = { _ in saveChoice }
app.library!.open(fourthID)
app.loadOpenNote(preferSource: true)
let tooLarge = String(repeating: "x", count: LibraryStore.maxTextBytes + 1)
type(tooLarge, into: app.preview)
history.choice = .dontKeep
app.applyHistorySetting()
verify(app.library != nil && history.choice == .keep, "Turning history off went ahead after a failed save")
verify(copiedText == tooLarge, "Copy Text didn't copy the unsaved text")
verify(app.sourceAutosaver?.hasUnsavedChanges == true, "Copy Text dropped the pending edit")
app.deleteCurrentNote()
verify(try store.note(fourthID).deletedAt == nil, "Delete went ahead after a failed save")
app.library!.move(fourthID, to: folder.id)
verify(try store.note(fourthID).folderID == nil, "Move went ahead after a failed save")
saveChoice = .discardChanges
app.deleteCurrentNote()
verify(try store.note(fourthID).deletedAt != nil, "Discard Changes didn't let Delete go ahead")
verify(app.sourceAutosaver?.hasUnsavedChanges == false, "Discard Changes kept the edit")
app.askAboutFailedSave = { _ in .discardChanges }

// Settings cleanups use the same save guard as the sidebar, so the editor never falls back to older text.
app.confirmHistoryCommand = { _, _, _ in true }
app.library!.sidebar.select(.all)
app.newNote()
type("Settings guard draft", into: app.preview)
let guardID = app.currentNoteID!
try app.sourceAutosaver?.flush()
let recentlyDeletedBefore = try store.notes(in: .recentlyDeleted).count + store.discardedSources().count
verify(recentlyDeletedBefore > 0, "Nothing in Recently Deleted to test the Settings cleanup with")
type(tooLarge, into: app.preview)
app.askAboutFailedSave = { _ in .copyText }
for command in [ProviderSettingsWindow.HistoryCommand.emptyRecentlyDeleted, .deleteDiscardedSources] {
    verify(app.runHistoryCommand(command)?.hasPrefix("Nothing was deleted") == true, "A Settings cleanup went ahead after a failed save")
}
verify(try store.notes(in: .recentlyDeleted).count + store.discardedSources().count == recentlyDeletedBefore, "A Settings cleanup deleted items after a failed save")
verify(app.preview.string == tooLarge, "A Settings cleanup reloaded older text over the unsaved edit")
verify(app.sourceAutosaver?.hasUnsavedChanges == true, "A Settings cleanup dropped the unsaved edit")
app.askAboutFailedSave = { _ in .discardChanges }
type("Settings guard, edited", into: app.preview)
verify(app.runHistoryCommand(.emptyRecentlyDeleted)?.hasPrefix("Removed") == true, "Empty Recently Deleted from Settings didn't run")
verify(try store.source(for: guardID)?.text == "Settings guard, edited", "Empty Recently Deleted didn't save the pending edit first")
verify(app.preview.string == "Settings guard, edited" && app.currentNoteID == guardID, "Empty Recently Deleted changed the open note")
verify(try store.notes(in: .recentlyDeleted).isEmpty, "Empty Recently Deleted left deleted notes")

// A formatted note that's later summarized is a summary, and Format Only clears summary details.
app.library!.sidebar.select(.all)
app.newNote()
type("# Kind check\n\nSome notes", into: app.preview)
let kindID = app.currentNoteID!
app.operation = .format
app.raw = app.preview.string
app.resultMarkdown = app.preview.string
app.displayRich(try MarkdownFormatter.render(app.preview.string))
app.recordLibraryFormat()
app.loadOpenNote(preferSource: true)
app.operation = .claude
app.raw = app.preview.string
app.summaryDate = Date()
app.prepareLibrarySummary(date: app.summaryDate!)
app.display(summary)
app.recordLibrarySummary(summary, usage: nil)
verify(try store.note(kindID).kind == .summary, "Summarizing a formatted note left it as Format Only")
app.library!.open(firstID)
app.library!.open(kindID)
verify(app.operation == .claude && app.privacy.stringValue == "Summarized with Claude", "A summarized note reopens with Format Only attribution")
app.undoSummarize()
verify(try store.note(kindID).kind == .format, "Undo Summarize didn't restore Format Only")
app.operation = .format
app.raw = app.preview.string
app.resultMarkdown = app.preview.string
try store.applySummary(kindID, SummaryResult(summaryJSON: "{}", markdown: "# S", providerID: ProviderID.claude, model: "m", usageJSON: "{}", startedFromRevision: store.note(kindID).revisionID), keepSourceText: true)
try store.applyFormat(kindID, keepSourceText: true)
let reformatted = try store.note(kindID)
verify(reformatted.kind == .format && reformatted.summaryJSON == nil && reformatted.providerID == nil && reformatted.model == nil && reformatted.usageJSON == nil, "Format Only kept the earlier summary's details")

// Turning history off returns to the single 2.1 window and keeps the library on disk.
let keptCount = try store.notes(in: .all).count
verify(keptCount == 7, "Expected seven notes before turning history off")
history.choice = .dontKeep
app.applyHistorySetting()
verify(app.library == nil && app.columns.splitViewItems.count == 1, "Turning history off left the library showing")
verify(app.newButton.title == "Clear", "History off doesn't use Clear")
type("Not kept", into: app.preview)
verify(try store.notes(in: .all).count == keptCount, "History off saved a note or lost notes")

// Expired notes are removed even with history off, as long as a library exists.
let expiredID = try store.createNote().id
try store.saveSource(expiredID, text: "Old", context: "")
try store.deleteNote(expiredID, now: Date().addingTimeInterval(-31 * 24 * 60 * 60))
app.libraryExists = { true }
app.purgeExpiredHistory()
verify((try? store.note(expiredID)) == nil, "Expired notes weren't removed with history off")

// Delete All History drops a pending edit only after the deletion succeeds.
history.choice = .keep
app.applyHistorySetting()
app.newNote()
type("Draft before deleting everything", into: app.preview)
verify(app.runHistoryCommand(.deleteAllHistory) == "All note history on this Mac was deleted.", "Delete All History from Settings didn't run")
verify(try store.notes(in: .all).isEmpty && store.notes(in: .recentlyDeleted).isEmpty, "Delete All History left notes")
verify(app.sourceAutosaver?.hasUnsavedChanges == false, "Delete All History kept the pending edit")
verify(app.currentNoteID == nil && app.preview.string.isEmpty, "Delete All History left the deleted note open")
spin(1.5)
verify(try store.notes(in: .all).isEmpty, "A late autosave brought back a deleted note")

defaults.removePersistentDomain(forName: suite)
print("Passed \(libraryChecks) library UI checks. In-memory library; no network, model requests or clipboard writes.")
exit(0)
