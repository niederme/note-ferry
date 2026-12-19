// Library window checks appended to an isolated copy of main.swift by test-library-ui.sh.
// Uses an in-memory library and its own defaults suite. No network, model requests or
// clipboard writes: summaries come from Tests/fixture.json and are recorded the way finish() does.
var libraryChecks = 0
func verify(_ condition: @autoclosure () throws -> Bool, _ message: String) {
    libraryChecks += 1
    if (try? condition()) != true { fputs("FAIL: \(message)\n", stderr); exit(1) }
}
func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
func verify(throws work: () throws -> Void, _ message: String) {
    do { try work(); fputs("FAIL: \(message)\n", stderr); exit(1) } catch {}
}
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
/// Picks a state in the note's Source / Questions / Summary switch, the way a click does.
func show(_ state: NoteState, in app: AppDelegate) {
    guard let index = app.noteStates.firstIndex(of: state) else { fputs("FAIL: The switch has no \(state) state\n", stderr); exit(1) }
    app.noteViewPicker.selectedSegment = index
    app.showNoteView(app.noteViewPicker)
}
/// Starts a summary run on a note the way beginSummary does, with a stand-in task instead of a provider.
func startRun(_ app: AppDelegate, on id: UUID) -> UUID {
    app.library!.open(id)
    _ = app.flushNote()
    app.loadOpenNote(state: .source)
    app.operation = .codex
    app.raw = app.preview.string
    app.summaryDate = app.prepareLibrarySummary(date: Date())
    let token = UUID()
    app.jobID = token
    app.mode = .processing
    app.showProcessing(.codex, text: app.raw!)
    app.run = SummaryRun(token: token, noteID: app.summaryTarget?.noteID, operation: .codex, date: app.summaryDate!, text: app.raw!,
                         context: "", snapshot: ClipboardSnapshot(.general), started: Date())
    app.localTask = Task { try? await Task.sleep(nanoseconds: 600_000_000_000) }
    return token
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
// The toolbar saves its layout; start from the default one, whatever an earlier run left.
UserDefaults.standard.removeObject(forKey: "NSToolbar Configuration NoteFerryLibraryToolbar")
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
verify(app.columns.splitViewItems.count == 4 && app.columns.inspectorItem?.behavior == .inspector, "The window doesn't have three columns and an inspector")
verify(app.columns.inspectorItem?.isCollapsed == true, "The inspector shows before it was asked for")
verify(app.window.toolbar === app.libraryToolbar && app.window.titleVisibility == .hidden, "The library window has no toolbar")
let toolbarIDs = app.libraryToolbar.items.map(\.itemIdentifier)
for id in [NSToolbarItem.Identifier.toggleSidebar, .newFolder, .searchNotes, .newNote, .noteView, .share, .details] {
    verify(toolbarIDs.contains(id), "The toolbar has no \(id.rawValue)")
}
verify(app.libraryToolbar.items.filter { [.newFolder, .searchNotes, .newNote, .share, .details].contains($0.itemIdentifier) }.allSatisfy { !$0.label.isEmpty && ($0.toolTip != nil || $0 is NSSearchToolbarItem) }, "A toolbar button has no label or tooltip")
verify(app.noteHeader.isHidden && app.detail.superview === app.commandBar, "The note header still shows with the toolbar")
verify(app.newButton.isHidden && app.providerPicker.isHidden, "New Note or the provider still shows in the bottom bar")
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
verify(!app.noteViewPicker.isHidden && app.noteStates == [.source, .questions, .summary] && app.noteStates[app.noteViewPicker.selectedSegment] == .summary, "Source/Context/Summary switch is missing")
verify(app.noteViewPicker.label(forSegment: 0) == "Source" && app.noteViewPicker.label(forSegment: 1) == "Context" && app.noteViewPicker.label(forSegment: 2) == "Summary", "The switch isn't in Source, Context, Summary order")
verify(app.contextSection.isHidden, "The old context field still shows with history on")

let undoItem = NSMenuItem(title: "Undo Summarize", action: #selector(AppDelegate.undoSummarize), keyEquivalent: "")
verify(app.validateMenuItem(undoItem), "Undo Summarize is unavailable after a summary")

// The Source switch shows the source; editing it marks the summary out of date.
show(.source, in: app)
verify(app.mode == .input && app.preview.string.hasPrefix("Jamie:"), "Source view doesn't show the source")
type("Jamie: The NOVA proposal is ready. Casey will send it.", into: app.preview)
try app.sourceAutosaver?.flush()
verify(try store.note(firstID).summaryMayBeOutOfDate, "Editing the source didn't mark the summary out of date")
verify(!app.validateMenuItem(undoItem), "Undo Summarize offered after the source changed")
show(.summary, in: app)
verify(app.mode == .result && app.detail.stringValue.contains("changed after this summary"), "The summary doesn't say it may be out of date")
try capture(app.window, "library-summary")

// Context: with no interview, just the note's own context, editable and saved on its own.
show(.questions, in: app)
verify(!app.contextPane.isHidden && app.preview.enclosingScrollView!.isHidden && app.summaryEditor.scrollView.isHidden, "Context doesn't show its own view")
verify(app.contextPane.answers.isHidden && app.contextPane.textView.string == "NOVA is our scheduling project." && app.contextPane.textView.isEditable, "Context doesn't hold the note's context")
verify(app.contextPane.textView.placeholder == ContextPane.placeholder, "The context box has no placeholder")
verify(app.primaryButton.title == "Summarize Again", "Context offers the wrong main action")
type("NOVA is our scheduling project. Alex leads pricing.", into: app.contextPane.textView)
verify(app.contextAutosaver?.hasUnsavedChanges == true && app.contextEditor.string.hasSuffix("Alex leads pricing."), "Context edits aren't queued or kept for the next run")
verify(app.flushNote(), "Context didn't save")
verify(try store.note(firstID).contextText.hasSuffix("Alex leads pricing.") && (store.source(for: firstID)?.text ?? "").hasPrefix("Jamie:"), "Saving context changed the source or missed the context")
verify(try store.note(firstID).summaryMayBeOutOfDate && app.detail.stringValue.contains("Context changed"), "Changing context doesn't mark the summary out of date")
verify(!app.contextPane.clearButton.isHidden, "Clear doesn't show with text in the box")
let contextUndo = app.contextPane.textView.undoManager!
while contextUndo.groupingLevel > 0 { contextUndo.endUndoGrouping() }
contextUndo.groupsByEvent = false
contextUndo.removeAllActions()
contextUndo.beginUndoGrouping(); app.contextPane.clearContext(); contextUndo.endUndoGrouping()
verify(app.contextPane.textView.string.isEmpty && app.contextPane.clearButton.isHidden, "Clear left text")
contextUndo.undo(); contextUndo.groupsByEvent = true
verify(app.contextPane.textView.string.hasSuffix("Alex leads pricing."), "Undo didn't bring cleared context back")
verify(app.flushNote(), "Context didn't save after undo")
show(.summary, in: app)
verify(app.contextPane.isHidden && !app.summaryEditor.scrollView.isHidden, "Leaving Context kept its view")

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

// Notes can't change while an interview sheet is asking. (A running summary doesn't block; see below.)
app.interview = InterviewWindow(source: "x", context: "", provider: .codex, model: nil, apiKey: nil, workspaceID: nil, resources: URL(fileURLWithPath: "Resources"))
verify(!app.library!.canSwitchNotes(), "The list allows switching notes during an interview")
app.library!.list.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
verify(app.currentNoteID == secondID, "Selecting a row switched notes during an interview")
app.interview = nil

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
// ⌘⌫ deletes the note from the list, but deletes text while an editor has focus.
let deleteItem: NSMenuItem = NSApp.mainMenu!.items.compactMap({ $0.submenu }).flatMap({ $0.items }).first(where: { $0.action == #selector(AppDelegate.deleteCurrentNote) })!
verify(deleteItem.keyEquivalent == "\u{8}" && deleteItem.keyEquivalentModifierMask == [.command], "Delete Note isn't ⌘⌫")
let focusBefore = app.window.firstResponder
let focusEditor = NSTextView(); focusEditor.isEditable = true
app.window.contentView!.addSubview(focusEditor)
verify(app.window.makeFirstResponder(focusEditor), "The editor can not take focus")
verify(!app.validateMenuItem(deleteItem), "⌘⌫ would delete the note while its text is being edited")
app.window.makeFirstResponder(app.library!.list.table)
focusEditor.removeFromSuperview()
verify(app.validateMenuItem(deleteItem), "⌘⌫ can't delete the note from the list")
app.window.makeFirstResponder(focusBefore)
app.deleteCurrentNote()
verify(try store.note(secondID).deletedAt != nil, "Delete didn't move the note to Recently Deleted")
verify(app.currentNoteID == nil, "The deleted note is still open")
app.library!.sidebar.select(.recentlyDeleted)
verify(app.library!.list.rows.map(\.noteID) == [secondID], "Recently Deleted doesn't list the note")
app.library!.open(secondID)
verify(app.viewingDeletedNote && app.summaryBlockReason != nil, "A deleted note can be summarized")
verify(!app.preview.allowsTranscriptPaste, "A deleted note accepts a paste")
verify(app.sourceLabel.stringValue.hasSuffix("Read only"), "A deleted note doesn't say it's read only")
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
verify(app.noteStates == [.questions, .summary], "With no source kept, the switch offers Source")
app.library!.sidebar.select(.recentlyDeleted)
verify(app.library!.list.rows.contains { if case .source(let source, _) = $0 { return source.noteID == fourthID }; return false }, "The discarded source isn't in Recently Deleted")
app.undoSummarize()
verify(try store.source(for: fourthID)?.text == "Riley: Budget review moved to Friday.", "Undo Summarize didn't bring the source back")
verify(!app.canRedoSummary, "Redo Summarize is offered after an undo that brought a source back")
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
app.undoSummarize()
verify(try store.note(kindID).kind == .format, "Undo Summarize didn't restore Format Only")
let redoItem = NSMenuItem(title: "Redo Summarize", action: #selector(AppDelegate.redoSummarize), keyEquivalent: "")
verify(app.validateMenuItem(redoItem), "Redo Summarize isn't offered after Undo Summarize")
app.redoSummarize()
verify(try store.note(kindID).kind == .summary && store.note(kindID).bodyMarkdown.contains("Launch planning") && app.mode == .result, "Redo Summarize didn't put the summary back")
verify(app.canUndoSummary && !app.canRedoSummary, "After Redo, Undo Summarize isn't offered again")
app.undoSummarize()
verify(try store.note(kindID).kind == .format, "Undo after Redo didn't restore Format Only")
app.loadOpenNote(preferSource: true)
app.operation = .claude
app.raw = app.preview.string
app.summaryDate = Date()
app.prepareLibrarySummary(date: app.summaryDate!)
app.display(summary)
app.recordLibrarySummary(summary, usage: nil)
app.library!.open(firstID)
app.library!.open(kindID)
verify(app.operation == .claude && app.privacy.stringValue == "Summarized with Claude", "A summarized note reopens with Format Only attribution")
verify(!app.validateMenuItem(undoItem), "Undo Summarize outlived closing the note")
app.operation = .format
app.raw = app.preview.string
app.resultMarkdown = app.preview.string
try store.applySummary(kindID, SummaryResult(summaryJSON: "{}", markdown: "# S", providerID: ProviderID.claude, model: "m", usageJSON: "{}", startedFromRevision: store.note(kindID).revisionID), keepSourceText: true)
try store.applyFormat(kindID, keepSourceText: true)
let reformatted = try store.note(kindID)
verify(reformatted.kind == .format && reformatted.summaryJSON == nil && reformatted.providerID == nil && reformatted.model == nil && reformatted.usageJSON == nil, "Format Only kept the earlier summary's details")

// An unfinished interview is saved on its note and shows as the Questions state (S11, S14).
app.library!.sidebar.select(.all)
app.newNote()
type("Jamie: I can send it Friday. Alex: We still need to review the proposal.", into: app.preview)
let askedID = app.currentNoteID!
try app.sourceAutosaver?.flush()
let answered = Clarification(id: "a1", question: ClarificationQuestion(question: "Which project is this?", excerpt: "", options: []), answer: "NOVA")
let skipped = Clarification(id: "a2", question: ClarificationQuestion(question: "Is Friday this week?", excerpt: "", options: []), answer: "")
let waiting = Clarification(id: "a3", question: ClarificationQuestion(question: "Who is Alex?", excerpt: "", options: []), answer: "")
var asked = InterviewProgress(provider: SummaryProvider.codex.rawValue, sourceRevisionID: try store.note(askedID).sourceRevisionID)
asked.history = [answered, skipped]; asked.pending = [waiting]; asked.drafts = [""]; asked.selectedOptions = [nil]; asked.round = 2
app.interviewAutosaver?.update(InterviewDraft(noteID: askedID, json: asked.json()))
verify(app.flushNote(), "Interview progress didn't save")
verify(InterviewProgress.decode(try store.note(askedID).interviewJSON) == asked, "Interview progress wasn't saved on the note")
app.library!.open(firstID)
app.library!.open(askedID)
verify(app.showingQuestions && app.noteStates == [.source, .questions], "An unfinished interview didn't open in the Questions state")
verify(app.noteStates[app.noteViewPicker.selectedSegment] == .questions && !app.noteViewPicker.isHidden, "The switch doesn't show Questions")
verify(!app.contextPane.isHidden && !app.contextPane.answers.isHidden && app.contextPane.answers.fields.map(\.text) == ["NOVA", "", ""], "Context doesn't show the interview first")
// Answers can be edited in Context, submitted and pending alike, and clearing one can be undone.
let pendingField = app.contextPane.answers.fields[2]
pendingField.field.stringValue = "Alex leads pricing"
pendingField.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pendingField.field))
verify(!pendingField.clearButton.isHidden, "An answer with text has no clear button")
verify(try app.flushNote() && InterviewProgress.decode(try store.note(askedID).interviewJSON)?.drafts == ["Alex leads pricing"], "A pending answer edited in Context wasn't saved")
let answerUndo = app.window.undoManager!
while answerUndo.groupingLevel > 0 { answerUndo.endUndoGrouping() }
answerUndo.groupsByEvent = false
answerUndo.removeAllActions()
answerUndo.beginUndoGrouping(); app.contextPane.answers.fields[0].clear(); answerUndo.endUndoGrouping()
verify(try app.flushNote() && InterviewProgress.decode(try store.note(askedID).interviewJSON)?.history[0].answer == "", "Clearing a submitted answer wasn't saved")
answerUndo.undo()
verify(try app.contextPane.answers.fields[0].text == "NOVA" && app.flushNote() && InterviewProgress.decode(try store.note(askedID).interviewJSON)?.history[0].answer == "NOVA", "Undo didn't bring the cleared answer back")
answerUndo.redo()
verify(app.contextPane.answers.fields[0].text.isEmpty, "Redo didn't clear the answer again")
answerUndo.undo()
answerUndo.groupsByEvent = true
pendingField.field.stringValue = ""
pendingField.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pendingField.field))
verify(try app.flushNote() && InterviewProgress.decode(try store.note(askedID).interviewJSON) == asked, "Context edits didn't restore the interview")
verify(app.noteViewPicker.label(forSegment: app.noteViewPicker.selectedSegment) == "Context" && app.sourceLabel.stringValue == "Context", "Questions is not called Context")
app.toggleNoteInspector()
verify(app.columns.isInspectorShown && app.inspector.text.contains("Summarize with") && app.inspector.text.contains("Last edited"), "The inspector doesn't show the note's details")
verify(!app.inspector.providerPicker.isEnabled, "The inspector's summarizer can change while Context shows")
app.toggleNoteInspector()
verify(!app.columns.isInspectorShown, "Hide Inspector left it showing")
verify(app.preview.string.contains("NOVA") && app.preview.string.contains("Skipped") && app.preview.string.contains("Unanswered"), "Questions don't show answers, skipped and unanswered ones")
verify(!app.preview.isEditable, "The Questions record is editable")
verify(app.primaryButton.title == "Continue Interview" && app.primaryButton.isEnabled, "Questions has no Continue Interview")
verify(!app.noteActionButton.isHidden && app.noteActionButton.title == "Summarize With These Answers", "Questions with answers doesn't offer Summarize With These Answers")
verify(app.formatButton.isHidden, "Format Only shows in the Questions state")
let formatItem = NSMenuItem(title: "Format Only", action: #selector(AppDelegate.formatInput), keyEquivalent: "")
verify(!app.validateMenuItem(formatItem), "Format Only is available in the Questions state")
app.processInput(.codex)
verify(app.interview == nil && app.mode == .input && app.showingQuestions, "Summarizing ran on the Questions record")
try capture(app.window, "library-questions")
show(.source, in: app)
verify(app.mode == .input && !app.showingQuestions && app.preview.string.hasPrefix("Jamie:"), "The Source state doesn't show the source")
verify(try store.source(for: askedID)?.text?.hasPrefix("Jamie:") == true, "Showing Questions changed the source")
show(.questions, in: app)
verify(app.showingQuestions, "The switch doesn't go back to Questions")

// With nothing answered it's Skip Questions; a request running at quit reopens with Retry, never resent.
var unanswered = asked
unanswered.history = [skipped]; unanswered.pending = []; unanswered.drafts = []; unanswered.selectedOptions = []; unanswered.awaitingResponse = true
try store.saveInterview(askedID, json: unanswered.json())
app.reloadOpenNote()
verify(app.showingQuestions && app.primaryButton.title == "Retry Questions", "A request cut off at quit doesn't reopen with Retry Questions")
verify(app.noteActionButton.title == "Skip Questions", "Questions with no answers doesn't offer Skip Questions")
verify(app.interview == nil, "Reopening resent the cut-off request")

// Starting the interview again picks up the saved one; a changed source asks first.
try store.saveInterview(askedID, json: asked.json())
app.loadOpenNote(state: .source)
var sourceQuestionAsked = false
app.askInterviewSourceChanged = { sourceQuestionAsked = true; return .startOver }
var start = app.prepareInterview()
verify(start?.resuming == asked && !sourceQuestionAsked, "The saved interview isn't picked up")
type("Jamie: I can send it Monday. Alex: We still need to review the proposal.", into: app.preview)
start = app.prepareInterview()
verify(sourceQuestionAsked && start != nil && start?.resuming == nil, "Start Over kept the old questions")
app.askInterviewSourceChanged = { .carryOn }
start = app.prepareInterview()
verify(try start?.resuming == asked && start?.sourceRevisionID == store.note(askedID).sourceRevisionID, "Carry On didn't keep the answers")
app.askInterviewSourceChanged = { .cancel }
verify(app.prepareInterview() == nil, "Cancel still started the interview")
app.askInterviewSourceChanged = AppDelegate.askInterviewSourceChanged
// An interview that ends before asking anything leaves the note's interview as it was.
app.endInterview(InterviewStart(noteID: askedID, previousJSON: asked.json()), progress: InterviewProgress(provider: "codex", awaitingResponse: true))
verify(InterviewProgress.decode(try store.note(askedID).interviewJSON) == asked, "An interview that asked nothing replaced the saved one")

// Summarize With These Answers keeps the interview as a record; the summary finishes it.
app.loadOpenNote(state: .questions)
let usedAnswers = app.finishSavedInterview(skipping: false)
verify(usedAnswers.map(\.answer) == ["NOVA", "", ""], "The answers so far weren't used")
app.loadOpenNote(state: .source)
app.operation = .codex
app.raw = app.preview.string
app.summaryDate = Date()
app.started = Date().addingTimeInterval(-75)
app.prepareLibrarySummary(date: app.summaryDate!)
app.display(summary)
app.recordLibrarySummary(summary, usage: TokenUsage(input: 1200, output: 340))
let finishedInterview = InterviewProgress.decode(try store.note(askedID).interviewJSON)
verify(finishedInterview?.finished == true && finishedInterview?.pending.isEmpty == true, "The summary didn't finish the interview")
app.library!.open(firstID)
app.library!.open(askedID)
verify(app.mode == .result && app.noteStates == [.source, .questions, .summary], "Summary isn't the default once there is one, with Questions kept")
show(.questions, in: app)
verify(app.noteActionButton.isHidden && app.primaryButton.title == "Summarize Again", "A finished interview still offers to continue")
show(.summary, in: app)

// View > Show Source, Show Context and Show Summary work with the switcher removed from the toolbar.
let switcherIndex = app.libraryToolbar.items.firstIndex { $0.itemIdentifier == .noteView }!
app.libraryToolbar.removeItem(at: switcherIndex)
verify(!app.libraryToolbar.items.contains { $0.itemIdentifier == .noteView }, "The switcher couldn't be removed from the toolbar")
let viewMenuItems = NSApp.mainMenu!.items.first { $0.title == "View" }!.submenu!.items
func viewItem(_ key: String) -> NSMenuItem { viewMenuItems.first { $0.keyEquivalent == key && $0.action == #selector(AppDelegate.showNoteViewFromMenu(_:)) }! }
verify(viewItem("1").title == "Show Source" && viewItem("2").title == "Show Context" && viewItem("3").title == "Show Summary", "The View menu doesn't list the note's views with ⌘1, ⌘2 and ⌘3")
verify(app.validateMenuItem(viewItem("3")) && viewItem("3").state == .on && viewItem("1").state == .off, "The View menu doesn't mark the view showing")
verify(app.validateMenuItem(viewItem("1")) && app.validateMenuItem(viewItem("2")), "A view the note has is disabled in the View menu")
// A pending summary edit survives a menu switch.
let bodyBeforeMenu = app.summaryEditor.textView.string
app.summaryEditor.textView.window?.makeFirstResponder(app.summaryEditor.textView)
app.summaryEditor.textView.setSelectedRange(NSRange(location: (bodyBeforeMenu as NSString).length, length: 0))
app.summaryEditor.textView.insertText("\n\nMenu edit", replacementRange: app.summaryEditor.textView.selectedRange())
verify(app.bodyAutosaver?.hasUnsavedChanges == true, "The summary edit wasn't pending")
app.showNoteViewFromMenu(viewItem("1"))
verify(app.mode == .input && !app.showingQuestions && app.preview.string.hasPrefix("Jamie:"), "View > Show Source didn't show the source")
verify(try store.note(askedID).bodyMarkdown.hasSuffix("Menu edit"), "A pending summary edit was lost switching from the View menu")
app.showNoteViewFromMenu(viewItem("2"))
verify(app.showingQuestions, "View > Show Context didn't show Context")
app.showNoteViewFromMenu(viewItem("3"))
verify(app.mode == .result && !app.summaryEditor.scrollView.isHidden && app.window.firstResponder === app.summaryEditor.textView, "View > Show Summary didn't show the summary with the caret in it")
// ⌘C in the summary copies it formatted for Apple Notes, with its Markdown as plain text,
// and Restore Previous Clipboard still brings back what was there first (PR 51 review).
let editorBoard = NSPasteboard.withUniqueName()
editorBoard.clearContents()
let original = NSPasteboardItem(); original.setString("Original clipboard", forType: .string)
let originalExtra = NSPasteboardItem(); originalExtra.setData(Data([1, 2, 3]), forType: NSPasteboard.PasteboardType("me.nieder.test.binary"))
editorBoard.writeObjects([original, originalExtra])
app.clipboard = editorBoard
app.copySummary()
app.summaryEditor.textView.selectAll(nil)
app.summaryEditor.textView.copy(nil)
let editorMarkdown = app.summaryEditor.textView.string
let editorHTML = String(decoding: editorBoard.data(forType: .html) ?? Data(), as: UTF8.self)
verify(editorBoard.string(forType: .string) == editorMarkdown && editorBoard.data(forType: .rtf) != nil, "⌘C in the summary didn't copy rich text with its Markdown")
verify(editorHTML.contains("<h1") && !editorHTML.contains("**") && !editorHTML.contains("## "), "⌘C in the summary copied Markdown marks into the formatted text")
verify(app.lastWrite == editorBoard.changeCount && app.validateMenuItem(NSMenuItem(title: "", action: #selector(AppDelegate.restoreClipboard), keyEquivalent: "")), "Restore isn't offered after ⌘C in the summary")
app.copySummary()
app.restoreClipboard()
verify(editorBoard.pasteboardItems?.count == 2 && editorBoard.string(forType: .string) == "Original clipboard" && editorBoard.pasteboardItems?.last?.data(forType: NSPasteboard.PasteboardType("me.nieder.test.binary")) == Data([1, 2, 3]), "Restore didn't bring back the clipboard from before the first copy")
// Cut keeps the selection when nothing could be copied.
let workingCopy = app.summaryEditor.textView.copySelection
app.summaryEditor.textView.copySelection = { _ in false }
app.summaryEditor.textView.setSelectedRange(NSRange(location: 0, length: 5))
app.summaryEditor.textView.cut(nil)
verify(app.summaryEditor.textView.string == editorMarkdown, "Cut deleted the selection though nothing was copied")
app.summaryEditor.textView.copySelection = workingCopy
app.clipboard = .general
editorBoard.releaseGlobally()
app.summaryEditor.textView.selectAll(nil)
app.summaryEditor.textView.insertText(bodyBeforeMenu, replacementRange: app.summaryEditor.textView.selectedRange())
verify(try app.flushNote() && store.note(askedID).bodyMarkdown == bodyBeforeMenu, "The summary didn't go back after the menu check")
try store.revertToGenerated(askedID)
app.loadOpenNote(state: .summary)
// Without a summary, Show Summary is unavailable.
app.newNote()
verify(!app.validateMenuItem(viewItem("3")) && !app.validateMenuItem(viewItem("2")), "View menu offers views a new note doesn't have")
app.library!.open(askedID)
app.libraryToolbar.insertItem(withItemIdentifier: .noteView, at: switcherIndex)
verify(app.libraryToolbar.items.contains { $0.itemIdentifier == .noteView }, "The switcher didn't go back in the toolbar")

// Details shows the date and where it came from, summarizer, model, tokens, time and Apple Notes.
verify(app.window.firstResponder === app.summaryEditor.textView, "Switching to the summary didn't put the caret in it")
let summaryPage = app.summaryEditor.scrollView
summaryPage.tile()
verify(app.summaryEditor.textView.frame.height >= summaryPage.contentSize.height - 1, "The summary's I-beam stops below the last line")
// With history on, they're in the inspector (⌥⌘I or the toolbar's Details).
app.showDetails()
verify(app.columns.isInspectorShown, "Details didn't open the inspector")
var details = app.inspector.text
verify(details.contains("set when it was first summarized") && details.contains("Summarizer: Codex"), "Details doesn't show the date's origin or summarizer")
verify(details.contains("Tokens: 1,200 in, 340 out") && details.contains("Time: 1:15"), "Details doesn't show tokens and time")
verify(details.contains("Apple Notes: Not exported yet"), "Details doesn't show the Apple Notes state")
try store.recordExport(askedID, macName: "Studio", account: "iCloud", folderName: "Meetings")
app.refreshInspector()
details = app.inspector.text
verify(details.contains("Exported to Meetings in iCloud from Studio"), "Details doesn't show the export")
verify(app.inspector.providerPicker.isEnabled == false, "The summarizer can change on a summary")
try capture(app.window, "library-details")
app.showDetails()
verify(!app.columns.isInspectorShown, "Details didn't close the inspector")

// Summarize Again: shown on a summary; an edited summary warns first, with Cancel as the default (S13, S50).
verify(!app.noteActionButton.isHidden && app.noteActionButton.title == "Summarize Again" && app.noteActionButton.isEnabled, "Summarize Again is missing")
var warned = false
app.confirmReplaceEdits = { _, done in warned = true; done(false) }
let generated = try store.note(askedID).bodyMarkdown
try store.saveBody(askedID, markdown: generated + "\n\nMy own note.")
app.reloadOpenNote()
app.summarizeAgain()
verify(warned && app.mode == .result && app.interview == nil, "Cancelling the warning still summarized")
verify(try store.note(askedID).bodyMarkdown.hasSuffix("My own note."), "Cancelling the warning changed the summary")
app.confirmReplaceEdits = AppDelegate.confirmReplaceEdits

// Revert to Generated puts back the latest generated summary.
let revertItem = NSMenuItem(title: "Revert to Generated Summary", action: #selector(AppDelegate.revertToGeneratedSummary), keyEquivalent: "")
verify(app.validateMenuItem(revertItem), "Revert is unavailable for an edited summary")
let earlierConfirm = app.confirmHistoryCommand
app.confirmHistoryCommand = { _, _, _ in true }
app.revertToGeneratedSummary()
verify(try store.note(askedID).bodyMarkdown == generated && !app.validateMenuItem(revertItem), "Revert didn't restore the generated summary")
app.confirmHistoryCommand = earlierConfirm

// With the source no longer kept, Summarize Again becomes Paste New Source.
history.keepSourceText = false
try store.applySummary(askedID, SummaryResult(summaryJSON: "{}", markdown: generated, providerID: ProviderID.codex, model: nil, usageJSON: nil,
                                               startedFromRevision: store.note(askedID).revisionID), keepSourceText: false)
history.keepSourceText = true
app.reloadOpenNote()
verify(app.noteActionButton.title == "Paste New Source", "A note without its source still offers Summarize Again")
app.noteAction()
verify(app.mode == .input && app.preview.string.isEmpty && app.preview.isEditable && app.currentNoteID == askedID, "Paste New Source didn't open an empty source for this note")
type("A new source for the same note.", into: app.preview)
try app.sourceAutosaver?.flush()
verify(try store.source(for: askedID)?.text == "A new source for the same note." && store.note(askedID).summaryMayBeOutOfDate, "The new source wasn't saved on the note")

// A summary keeps running when another note is opened, and finishes for its own note (S14).
app.library!.sidebar.select(.all)
app.newNote()
type("Background run source. Priya will book the venue; Sam owns the budget review before Thursday’s offsite planning call.", into: app.preview)
let runID = app.currentNoteID!
let clipboardBefore = NSPasteboard.general.changeCount
var token = startRun(app, on: runID)
verify(app.isRunningSummary && app.mode == .processing && app.library!.canSwitchNotes(), "Notes can't be switched while a summary runs")
let runRow = app.library!.list.rows.firstIndex { if case .note(let note, _) = $0 { return note.id == runID }; return false }!
let runCell = app.library!.list.tableView(app.library!.list.table, viewFor: nil, row: runRow)!
verify(runCell.accessibilityLabel()?.hasSuffix("summarizing") == true, "The running note's row doesn't say it's summarizing")
verify(app.spinner.controlSize == .small && !(app.spinner.contentFilters.isEmpty), "The running bar isn't the small gray one")
app.library!.open(firstID)
verify(app.currentNoteID == firstID && app.mode != .processing && app.isRunningSummary, "Opening another note stopped or kept showing the run")
verify(app.spinner.isHidden && app.cancelButton.isHidden, "The other note shows the run's progress")
verify(app.summaryBlockReason?.contains("Another note is being summarized") == true, "Another summary could start during a run")
app.library!.open(runID)
verify(app.mode == .processing && !app.cancelButton.isHidden && app.preview.string.hasPrefix("Background run"), "Going back doesn't show the run's progress")
try capture(app.window, "library-running")
app.library!.open(firstID)
app.finish(token, result: .success(summary), usage: TokenUsage(input: 7, output: 3))
app.localTask?.cancel(); app.localTask = nil
verify(try store.note(runID).summaryJSON != nil && store.note(runID).bodyMarkdown.contains("Launch planning"), "A run that finished in the background wasn't saved on its note")
verify(app.currentNoteID == firstID && app.mode == .result && app.detail.stringValue.contains("is summarized"), "Finishing in the background changed the open note or said nothing")
verify(NSPasteboard.general.changeCount == clipboardBefore, "A background summary wrote the clipboard")
verify(!app.isRunningSummary && app.run == nil, "The run didn't end")

// A note with its own meeting date (as an agent can give it) uses that date in the summary's title,
// in the background and in front, so the title matches the list.
let meetingDay = Calendar.current.date(byAdding: .day, value: -3, to: Calendar.current.startOfDay(for: Date()))!
for background in [true, false] {
    let datedID = try store.createNote().id
    try store.saveSource(datedID, text: "Dated meeting source. Lee will send the notes to the team by Friday.", context: "")
    try store.setMeetingDate(datedID, date: meetingDay, source: "automation")
    token = startRun(app, on: datedID)
    verify(app.summaryDate == meetingDay, "The run didn't take the note's meeting date")
    if background { app.library!.open(firstID) }
    app.finish(token, result: .success(summary), usage: nil)
    app.localTask?.cancel(); app.localTask = nil
    verify(try store.note(datedID).bodyMarkdown == SummaryMarkdown.markdown(summary, date: meetingDay),
           "A \(background ? "background" : "foreground") summary's title doesn't use the note's meeting date")
    try store.deleteNoteNow(datedID)
}
app.library!.open(firstID)

// A move doesn't hold the result; a source edit does, and the held summary is offered, never applied over the edit.
token = startRun(app, on: runID)
app.library!.open(firstID)
try store.moveNote(runID, to: folder.id)
app.finish(token, result: .success(summary), usage: nil)
app.localTask?.cancel(); app.localTask = nil
verify(app.heldSummaries[runID] == nil, "Moving the note held its summary")
let beforeEdit = try store.note(runID).bodyMarkdown
try store.saveBody(runID, markdown: beforeEdit + "\n\nHand edit")
token = startRun(app, on: runID)
app.library!.open(firstID)
try store.saveSource(runID, text: "Background run source, corrected while it ran. Priya books the venue; Sam owns the budget review before the call.", context: "")
app.finish(token, result: .success(summary), usage: nil)
app.localTask?.cancel(); app.localTask = nil
verify(app.heldSummaries[runID] != nil && app.detail.stringValue.contains("held"), "A result for a changed note wasn't held")
verify(try store.note(runID).bodyMarkdown.hasSuffix("Hand edit"), "A held summary was applied over edits")
app.library!.open(runID)
verify(!app.noteActionButton.isHidden && app.noteActionButton.title == "Review Held Summary…", "The held summary isn't offered")
app.askAboutHeldSummary = { .cancel }
app.noteAction()
verify(app.heldSummaries[runID] != nil, "Cancel dropped the held summary")
app.askAboutHeldSummary = { .use }
app.noteAction()
let usedHeld = try store.note(runID)
verify(app.heldSummaries[runID] == nil && !usedHeld.bodyMarkdown.hasSuffix("Hand edit") && usedHeld.summaryMayBeOutOfDate, "Using the held summary didn't apply it as out of date")
verify(try store.source(for: runID)?.text?.contains("corrected while it ran") == true, "Using the held summary lost the edited source")
verify(app.validateMenuItem(undoItem), "Undo Summarize can't bring back the summary the held one replaced")

// An edit still waiting to autosave holds the result too, even with Keep source text off (review P1).
app.loadOpenNote(state: .source)
let queuedBody = try store.note(runID).bodyMarkdown
token = startRun(app, on: runID)
show(.source, in: app)
verify(app.mode == .input && app.preview.isEditable && app.isRunningSummary, "The source of a running note can't be edited")
history.keepSourceText = false
type("Background run source, edited while it ran and not saved yet. Priya books the venue; Sam owns the budget review.", into: app.preview)
verify(app.sourceAutosaver?.hasUnsavedChanges == true, "The edit was saved before the run finished, so this doesn't test a queued edit")
app.finish(token, result: .success(summary), usage: nil)
app.localTask?.cancel(); app.localTask = nil
history.keepSourceText = true
verify(try app.heldSummaries[runID] != nil && store.note(runID).bodyMarkdown == queuedBody, "A result was applied over an edit waiting to autosave")
verify(try store.source(for: runID)?.text?.contains("edited while it ran") == true && store.note(runID).hasSource, "The queued edit was lost or its source discarded")
app.heldSummaries[runID] = nil

// A note deleted for good while its summary runs isn't announced as summarized (review P2).
app.newNote()
type("Short-lived note. Riley will draft the launch email and Dana will check the pricing table before Friday’s review.", into: app.preview)
let goneID = app.currentNoteID!
token = startRun(app, on: goneID)
app.library!.open(firstID)
try store.deleteNoteNow(goneID)
app.finish(token, result: .success(summary), usage: nil)
app.localTask?.cancel(); app.localTask = nil
verify(!app.detail.stringValue.contains("is summarized") && app.detail.stringValue.contains("couldn’t be saved"), "A summary for a deleted note was announced as saved")

// Summarize With These Answers asks first when the source changed since the questions (review P1).
app.newNote()
type("Answers check. Morgan will send the revised contract on Tuesday, and Lee needs to confirm the delivery address first.", into: app.preview)
let answersID = app.currentNoteID!
try app.sourceAutosaver?.flush()
var oldAnswers = InterviewProgress(provider: SummaryProvider.codex.rawValue, sourceRevisionID: try store.note(answersID).sourceRevisionID)
oldAnswers.pending = [answered]; oldAnswers.drafts = ["NOVA"]; oldAnswers.selectedOptions = [nil]
try store.saveInterview(answersID, json: oldAnswers.json())
type("Answers check, edited. Morgan will send the revised contract on Wednesday, and Lee needs to confirm the delivery address.", into: app.preview)
try app.sourceAutosaver?.flush()
app.loadOpenNote(state: .questions)
verify(app.showingQuestions && app.noteActionButton.title == "Summarize With These Answers", "The answers note isn't in Questions")
var askedAboutSource = false
app.askInterviewSourceChanged = { askedAboutSource = true; return .cancel }
app.noteAction()
app.askInterviewSourceChanged = AppDelegate.askInterviewSourceChanged
verify(askedAboutSource, "Summarize With These Answers used answers about an older source without asking")
verify(app.run == nil && app.interview == nil && !app.isRunningSummary, "Cancel still summarized")
verify(InterviewProgress.decode(try store.note(answersID).interviewJSON) == oldAnswers, "Cancel changed the saved answers")

// A run that fails while another note is open says so there, and on its note offers waiting or another provider.
app.loadOpenNote(state: .source)
token = startRun(app, on: runID)
app.library!.open(firstID)
app.finish(token, result: .failure(AppError.unavailable("Claude is unavailable right now. Wait a little and try again.")), usage: nil)
app.localTask?.cancel(); app.localTask = nil
verify(app.detail.stringValue.contains("couldn’t be summarized") && app.currentNoteID == firstID, "A background failure wasn't reported")
app.library!.open(runID)
app.loadOpenNote(state: .source)
verify(app.failedRuns[runID] == nil, "The failure stayed pending after it was shown")
app.failedRuns[runID] = FailedRun(error: AppError.unavailable("Claude is unavailable right now."), operation: .claude)
app.loadOpenNote(state: .source)
verify(app.detail.stringValue.contains("unavailable") && !app.otherProviderButton.isHidden && app.retryButton.title == "Try Again" && app.recoverySettingsButton.isHidden,
       "An unavailable provider doesn't offer Try Again and Choose Another Provider")
app.showError(AppError.message("Claude returned 401."))
verify(app.otherProviderButton.isHidden && app.retryButton.title == "Retry", "Another provider is offered for an error that isn't about availability")
app.clearRecovery()

// The Summary state is the live Markdown editor (S15). Edits autosave, and Copy always starts from the Markdown.
func append(_ text: String, to view: NSTextView) {
    view.window?.makeFirstResponder(view)
    view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
    view.insertText(text, replacementRange: view.selectedRange())
}
app.confirmHistoryCommand = { _, _, _ in true }
app.library!.sidebar.select(.all)
app.newNote()
type("Editor check. Sam will book the venue and Priya will draft the agenda.", into: app.preview)
let editID = app.currentNoteID!
app.operation = .codex
app.raw = app.preview.string
app.summaryDate = Date()
app.prepareLibrarySummary(date: app.summaryDate!)
app.display(summary)
app.recordLibrarySummary(summary, usage: nil)
let editor = app.summaryEditor.textView
let generatedBody = try store.note(editID).bodyMarkdown
verify(app.isEditingSummary && !app.summaryEditor.scrollView.isHidden && app.preview.enclosingScrollView!.isHidden, "A saved summary didn't open in the live editor")
verify(editor.string == generatedBody && editor.isEditable, "The editor doesn't hold the summary's Markdown")
verify(editor.layoutManager is MDLayoutManager && editor.textLayoutManager == nil, "The summary editor isn't the TextKit 1 live editor")
verify(app.window.firstResponder === editor, "The editor isn't focused when the summary opens")
append("\n\n## Added by hand\n- Bring name tags, see https://example.com/tags", to: editor)
verify(app.resultMarkdown == editor.string && app.resultMarkdown!.hasSuffix("https://example.com/tags"), "An edit didn't update the note's Markdown")
verify(app.bodyAutosaver?.hasUnsavedChanges == true, "Editing the summary didn't queue a save")
verify(app.privacy.stringValue.hasSuffix(" · Edited"), "The bottom bar didn't add Edited after the first change")
let editRevertItem = NSMenuItem(title: "Revert", action: #selector(AppDelegate.revertToGeneratedSummary), keyEquivalent: "")
verify(app.validateMenuItem(editRevertItem), "Revert to Generated isn't offered while an edit is still saving")
let bodyDeadline = Date().addingTimeInterval(3)
while app.bodyAutosaver?.hasUnsavedChanges == true && Date() < bodyDeadline { spin() }
verify(app.bodyAutosaver?.hasUnsavedChanges == false, "The summary edit didn't autosave")
var editedNote = try store.note(editID)
verify(editedNote.bodyMarkdown == editor.string && editedNote.isEditedSinceGenerated && editedNote.generatedMarkdown == generatedBody, "The edit wasn't saved as the note's body")
verify(app.isEditingSummary && editor.string == editedNote.bodyMarkdown, "Autosave reloaded the editor")
// Copy renders the Markdown with MarkdownFormatter, never the editor's display (plan regression tests, through an edit).
let copiedRich = try app.richForCopy()!
verify(copiedRich.string == (try MarkdownFormatter.render(editedNote.bodyMarkdown)).string, "Copy summary didn't render the edited Markdown")
verify(copiedRich.string.contains("Added by hand") && !copiedRich.string.contains("##") && !copiedRich.string.contains("**"), "Copy summary carries Markdown syntax")
let tagURL = (copiedRich.string as NSString).range(of: "https://example.com/tags")
verify(tagURL.location != NSNotFound && copiedRich.attribute(.link, at: tagURL.location, effectiveRange: nil) != nil, "A bare URL typed in the editor didn't become a link in Copy")
let titleLine = copiedRich.string.components(separatedBy: "\n")
verify(titleLine.count > 1 && titleLine[0].hasSuffix("Launch planning") && !titleLine[1].isEmpty, "The subtitle under the # title gained a blank line in Copy")
let editCopyMarkdownItem = NSMenuItem(title: "Copy Markdown", action: #selector(AppDelegate.copyMarkdown), keyEquivalent: "")
verify(app.validateMenuItem(editCopyMarkdownItem) && app.resultMarkdown == editedNote.bodyMarkdown, "Copy Markdown doesn't offer the edited Markdown")
// Markdown commands edit the source, and leaving the note saves a pending edit.
let venue = (editor.string as NSString).range(of: "Bring")
editor.setSelectedRange(venue)
editor.toggleBold(nil)
verify(editor.string.contains("**Bring** name tags") && app.bodyAutosaver?.hasUnsavedChanges == true, "Bold didn't wrap the selection")
app.library!.open(firstID)
verify(try store.note(editID).bodyMarkdown.contains("**Bring** name tags"), "Switching notes lost the summary edit")
verify(try app.isEditingSummary && editor.string == store.note(firstID).bodyMarkdown, "The editor still shows the other note")
app.library!.open(editID)
verify(app.isEditingSummary && editor.string.contains("**Bring** name tags"), "Reopening the note didn't show the edit")
// S37: an agent's edit is one undoable change in the note, open or not.
let agentSettings = AutomationSettings(defaults: UserDefaults(suiteName: "note-ferry-ui-automation-\(UUID().uuidString)")!, tokens: MemoryTokenStore())
agentSettings.isEnabled = true
guard case .paired(let agentID, _) = agentSettings.pair(code: agentSettings.pairing.start()!, reportedName: "Agent") else { fatalError("Agent didn't pair") }
var agentClient = agentSettings.client(agentID)!
agentClient.setLevel(.allowed, for: .edit)
agentSettings.update(agentClient)
let agent = AutomationMCP(clientID: agentID, settings: agentSettings, host: app)
func agentUpdate(_ id: UUID, _ markdown: String) throws -> Bool {
    let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "update_note", "arguments": [
        "id": id.uuidString, "revision": try store.note(id).revisionID!.uuidString, "markdown": markdown]]]
    let response = try JSONSerialization.jsonObject(with: agent.handle(AutomationMCP.encode(request))!) as! [String: Any]
    return (response["result"] as? [String: Any])?["isError"] as? Bool == false
}
let beforeAgent = editor.string
verify(try agentUpdate(editID, "# Agent rewrite"), "The agent's edit to the open note was refused")
verify(try editor.string == "# Agent rewrite" && store.note(editID).bodyMarkdown == "# Agent rewrite", "The agent's edit didn't reach the open editor and the note")
verify(editor.undoManager?.undoActionName == "Agent Edit", "The agent's edit isn't on the note's Undo")
spin()
editor.undoManager?.undo()
verify(editor.string == beforeAgent, "Undo didn't bring back the text from before the agent's edit")
verify(app.flushNote(), "Saving after Undo failed")
verify(try store.note(editID).bodyMarkdown == beforeAgent, "Undoing the agent's edit didn't save")
let closedBody = try store.note(firstID).bodyMarkdown
verify(try agentUpdate(firstID, "# Agent edit while closed"), "The agent's edit to a closed note was refused")
app.library!.open(firstID)
verify(editor.string == "# Agent edit while closed" && editor.undoManager?.undoActionName == "Agent Edit", "Opening a note an agent edited didn't offer Undo Agent Edit")
spin()
editor.undoManager?.undo()
verify(editor.string == closedBody, "Undo didn't restore the closed note's earlier text")
verify(app.flushNote(), "Saving after Undo failed")
verify(try store.note(firstID).bodyMarkdown == closedBody, "Undoing the closed note's agent edit didn't save")
app.library!.open(editID)
// An agent's summary goes only to the provider that was checked. Opening a note with an unfinished
// interview switches to that interview's provider, so that's the one checked, and a mismatch stops.
let interviewedID = try store.createNote().id
try store.saveSource(interviewedID, text: "Interviewed source. Mo owns the rollout plan for March.", context: "")
var claudeInterview = InterviewProgress(provider: SummaryProvider.claude.rawValue, sourceRevisionID: try store.note(interviewedID).sourceRevisionID)
claudeInterview.pending = [Clarification(id: "q1", question: ClarificationQuestion(question: "Who is Mo?", excerpt: "", options: []), answer: "")]
claudeInterview.drafts = [""]; claudeInterview.selectedOptions = [nil]; claudeInterview.round = 1
try store.saveInterview(interviewedID, json: claudeInterview.json())
let providerBeforeAgent = app.selectedProvider
app.selectedProvider = .apple
agentClient = agentSettings.client(agentID)!
agentClient.setLevel(.off, for: .summarizeClaude)
agentSettings.update(agentClient)
verify(app.automationProvider(for: interviewedID) == .claude, "The provider check doesn't follow the note's unfinished interview")
let summarizeRequest: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "summarize_note", "arguments": ["id": interviewedID.uuidString]]]
let summarizeResponse = try JSONSerialization.jsonObject(with: agent.handle(AutomationMCP.encode(summarizeRequest))!) as! [String: Any]
verify((summarizeResponse["result"] as? [String: Any])?["isError"] as? Bool == true && !app.isRunningSummary, "Claude is off for this app, yet its summary request went ahead")
verify(throws: { try app.automationSummarize(interviewedID, provider: .apple) }, "A run approved for Apple Intelligence could go to Claude")
verify(!app.isRunningSummary && app.run == nil && app.mode != .processing, "A refused provider still started a run")
app.selectedProvider = providerBeforeAgent
app.library!.open(editID)
try store.deleteNoteNow(interviewedID)
// An edit still waiting to autosave counts: the agent can't summarize over it.
let bodyBeforePendingCheck = try store.note(editID).bodyMarkdown
try store.revertToGenerated(editID)
app.library!.open(firstID)
app.library!.open(editID)
verify(try !store.note(editID).isEditedSinceGenerated && app.isEditingSummary, "The note should start unedited")
app.selectedProvider = .apple
append("\n\nJust typed, not saved yet", to: editor)
verify(app.bodyAutosaver?.hasUnsavedChanges == true, "The edit should still be waiting to save")
let pendingRequest: [String: Any] = ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "summarize_note", "arguments": ["id": editID.uuidString]]]
let pendingResponse = try JSONSerialization.jsonObject(with: agent.handle(AutomationMCP.encode(pendingRequest))!) as! [String: Any]
verify((pendingResponse["result"] as? [String: Any])?["isError"] as? Bool == true && !app.isRunningSummary, "An agent summarized over an edit that hadn't autosaved yet")
verify(try store.note(editID).bodyMarkdown.hasSuffix("Just typed, not saved yet") && editor.string.hasSuffix("Just typed, not saved yet"), "The pending edit was lost")
app.selectedProvider = providerBeforeAgent
app.library!.open(firstID)
try store.saveBody(editID, markdown: bodyBeforePendingCheck)
app.library!.open(editID)
try capture(app.window, "library-editor")
// Summarize Again warns before replacing edits; Undo Summarize asks before dropping edits to a new summary.
var warnedAboutEdits = false
app.confirmReplaceEdits = { _, done in warnedAboutEdits = true; done(false) }
app.summarizeAgain()
verify(warnedAboutEdits && app.isEditingSummary, "Summarize Again replaced edits without warning")
app.confirmReplaceEdits = AppDelegate.confirmReplaceEdits
app.summaryUndo = SummaryUndo(previous: try store.note(editID), discardedSourceID: nil, sourceRevisionAfter: try store.note(editID).sourceRevisionID)
var undoAsked = false
app.confirmHistoryCommand = { _, _, _ in undoAsked = true; return false }
app.undoSummarize()
verify(try undoAsked && store.note(editID).bodyMarkdown.contains("**Bring**"), "Undo Summarize dropped edits without asking")
app.summaryUndo = nil
// Revert to Generated puts the editor back to the generatedBody summary.
app.confirmHistoryCommand = { _, _, _ in true }
append("\nUnsaved line", to: editor)
app.revertToGeneratedSummary()
verify(try store.note(editID).bodyMarkdown == generatedBody && editor.string == generatedBody && app.isEditingSummary, "Revert to Generated didn't reload the editor")
// An edit made while the note is being summarized holds the new summary instead of losing the edit (S14).
token = startRun(app, on: editID)
show(.summary, in: app)
verify(app.isEditingSummary, "The summary can’t be edited while the note is being summarized")
append("\nEdited mid-run", to: editor)
app.finish(token, result: .success(summary), usage: nil)
app.localTask?.cancel(); app.localTask = nil
verify(app.heldSummaries[editID] != nil, "A summary was applied over an edit made during the run")
verify(try store.note(editID).bodyMarkdown.hasSuffix("Edited mid-run"), "The edit made during the run was lost")
app.heldSummaries[editID] = nil
// Recently Deleted shows the summary read-only, in the preview.
app.deleteCurrentNote()
app.library!.sidebar.select(.recentlyDeleted)
app.library!.open(editID)
verify(app.viewingDeletedNote && !app.isEditingSummary && app.summaryEditor.scrollView.isHidden && !app.preview.isEditable, "A deleted note's summary is editable")
app.library!.recover(editID)
app.library!.sidebar.select(.all)
app.library!.open(editID)
verify(app.isEditingSummary, "A recovered note's summary isn't editable")
// PR 47 review: a new result replaces an existing, different body, and is copied and saved as made.
try store.saveBody(editID, markdown: "# Old body\n\nOLD TEXT THAT MUST GO")
app.library!.open(firstID); app.library!.open(editID)
verify(app.isEditingSummary && editor.string.contains("OLD TEXT"), "The old body isn't in the editor")
let rerun = Summary(title: "Fresh rerun", subtitle: "Made again", takeaways: summary.takeaways, actions: summary.actions, sections: summary.sections,
                    openQuestions: summary.openQuestions, uncertainties: summary.uncertainties)
app.loadOpenNote(state: .source)
app.operation = .codex
app.raw = app.preview.string
app.summaryDate = Date()
app.prepareLibrarySummary(date: app.summaryDate!)
app.mode = .processing
app.display(rerun)
verify(app.resultMarkdown?.contains("Fresh rerun") == true && !(app.resultMarkdown ?? "").contains("OLD TEXT"), "Showing a new result put the old body back")
verify(app.rich?.string.contains("Fresh rerun") == true && !app.isEditingSummary, "Showing a new result dropped it before it could be copied")
app.recordLibrarySummary(rerun, usage: nil)
verify(try store.note(editID).bodyMarkdown.contains("Fresh rerun") && !store.note(editID).bodyMarkdown.contains("OLD TEXT"), "The rerun saved the old body")
verify(try store.note(editID).generatedMarkdown?.contains("Fresh rerun") == true, "The rerun's generated baseline is the old body")
verify(app.isEditingSummary && editor.string.contains("Fresh rerun") && !editor.string.contains("OLD TEXT"), "The editor shows the old body after the rerun")
// The same for Format Only.
try store.saveBody(editID, markdown: "# Old body\n\nOLD TEXT THAT MUST GO")
app.loadOpenNote(state: .source)
type("# Formatted anew\n\n- NEW ITEM", into: app.preview)
app.operation = .format
app.raw = app.preview.string
app.resultMarkdown = app.preview.string
app.displayRich(try MarkdownFormatter.render(app.preview.string))
verify(app.resultMarkdown?.contains("NEW ITEM") == true && app.rich?.string.contains("NEW ITEM") == true, "Showing a formatted result put the old body back")
app.recordLibraryFormat()
verify(try store.note(editID).bodyMarkdown.contains("NEW ITEM"), "Format Only didn't save its text")
verify(app.isEditingSummary && editor.string.contains("NEW ITEM") && !editor.string.contains("OLD TEXT"), "The editor shows the old body after Format Only")
// Clearing the whole summary keeps the Summary state, empty, rather than sending the note back to Source.
editor.window?.makeFirstResponder(editor)
editor.selectAll(nil)
editor.deleteBackward(nil)
verify(editor.string.isEmpty && app.resultMarkdown == "", "Deleting all of the summary didn't empty it")
app.library!.open(firstID)
verify(try store.note(editID).bodyMarkdown.isEmpty, "The empty summary wasn't saved")
app.library!.open(editID)
verify(app.mode == .result && app.isEditingSummary && editor.string.isEmpty && app.noteStates.contains(.summary), "An emptied summary reopened as Source")
append("# Written again", to: editor)
app.library!.open(firstID); app.library!.open(editID)
verify(editor.string == "# Written again", "Writing into an emptied summary wasn't kept")
// PR 47 re-review: an emptied Format Only result with Keep source text off is still a note, and its
// discarded source stays recoverable when you switch away (removeIfEmpty must leave it alone).
history.keepSourceText = false
app.newNote()
type("Formatted then emptied, with no source kept", into: app.preview)
let emptiedID = app.currentNoteID!
app.operation = .format
app.raw = app.preview.string
app.resultMarkdown = app.preview.string
app.displayRich(try MarkdownFormatter.render(app.preview.string))
app.recordLibraryFormat()
verify(try !store.note(emptiedID).hasSource && store.discardedSources().contains { $0.noteID == emptiedID }, "Format Only with Keep source text off didn't discard the source")
verify(app.isEditingSummary, "The formatted note isn't in the editor")
editor.window?.makeFirstResponder(editor)
editor.selectAll(nil)
editor.deleteBackward(nil)
app.library!.open(firstID)
verify((try? store.note(emptiedID)) != nil, "Leaving an emptied Format Only note deleted it")
verify(try store.discardedSources().contains { $0.noteID == emptiedID && $0.text == "Formatted then emptied, with no source kept" }, "Leaving an emptied Format Only note deleted its recoverable source")
app.library!.open(emptiedID)
verify(app.mode == .result && app.isEditingSummary && editor.string.isEmpty, "The emptied Format Only note didn't reopen in Summary")
history.keepSourceText = true

// Turning history off returns to the single 2.1 window and keeps the library on disk.
let keptCount = try store.notes(in: .all).count
verify(keptCount == 12, "Expected twelve notes before turning history off")
history.choice = .dontKeep
app.applyHistorySetting()
verify(app.library == nil && app.columns.splitViewItems.count == 1, "Turning history off left the library showing")
verify(app.window.toolbar == nil && !app.noteHeader.isHidden && app.detail.superview === app.headerText, "Turning history off kept the library toolbar")
verify(app.noteViewPicker.superview === app.labelRow, "Turning history off left the view switcher in the toolbar")
verify(app.newButton.title == "Clear", "History off doesn't use Clear")
app.operation = .codex
app.display(summary)
verify(!app.isEditingSummary && app.summaryEditor.scrollView.isHidden && !app.preview.enclosingScrollView!.isHidden, "History off shows the live editor")
app.newTranscript()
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

// Suggested answers are cards in Context too. Changing an answer the summary used marks it out of date.
let cardID = try store.createNote().id
try store.saveSource(cardID, text: "Jamie: Send it Friday. Priya books the venue, Sam owns the budget review, and Lee confirms the delivery address before the call.", context: "")
let cardStart = try store.note(cardID).revisionID
try store.applySummary(cardID, SummaryResult(summaryJSON: "{}", markdown: "# Cards\n\nSummary", providerID: ProviderID.codex, startedFromRevision: cardStart), keepSourceText: true)
var cardInterview = InterviewProgress(provider: SummaryProvider.codex.rawValue, sourceRevisionID: try store.note(cardID).sourceRevisionID)
cardInterview.history = [Clarification(id: "c1", question: ClarificationQuestion(question: "Which Friday?", excerpt: "", options: ["This week", "Next week"]), answer: "This week")]
cardInterview.finished = true
try store.saveInterview(cardID, json: cardInterview.json())
app.library!.sidebar.select(.all)
app.library!.open(cardID)
show(.questions, in: app)
let cards = app.contextPane.answers.groups[0]!
verify(cards.cards.map(\.title) == ["This week", "Next week", "Other…"] && cards.selection == 0 && app.contextPane.answers.fields[0].isHidden, "Suggested answers don't show as cards with the answer chosen")
verify(cards.accessibilityRole() == .radioGroup, "VoiceOver doesn't read the cards as a radio group")
cards.cards[1].performClick(nil)
verify(try app.flushNote() && InterviewProgress.decode(try store.note(cardID).interviewJSON)?.history[0].answer == "Next week", "Choosing a card didn't change the answer")
verify(try store.note(cardID).summaryMayBeOutOfDate && app.detail.stringValue.contains("Context changed"), "Changing a used answer didn't mark the summary out of date")
cards.cards[1].performClick(nil)
verify(try cards.selection == nil && app.flushNote() && InterviewProgress.decode(try store.note(cardID).interviewJSON)?.history[0].answer == "", "Clicking the chosen card again didn't clear the answer")
cards.cards[2].performClick(nil)
verify(!app.contextPane.answers.fields[0].isHidden, "Other… didn't show a text field")
try capture(app.window, "library-context-cards")

// Summarize Again from Context sends the answers as edited there, without asking about the source (PR 50 review P1).
let otherField = app.contextPane.answers.fields[0]
otherField.field.stringValue = "The Friday after next"
otherField.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: otherField.field))
var startedWith: [Clarification]?
var startCount = 0
app.summaryStarter = { _, _, clarifications in startedWith = clarifications; startCount += 1 }
var askedAboutCardSource = false
app.askInterviewSourceChanged = { askedAboutCardSource = true; return .cancel }
verify(app.primaryButton.title == "Summarize Again", "A finished interview doesn't offer Summarize Again in Context")
app.questionsPrimaryAction()
verify(!askedAboutCardSource, "Summarize Again asked about the source after only an answer changed")
verify(startedWith?.map(\.answer) == ["The Friday after next"] && app.interview == nil, "Summarize Again didn't send the answer edited in Context")
// After a real source edit it asks first, and Cancel starts nothing.
try store.saveSource(cardID, text: "Jamie: Send it the Friday after next. Priya books the venue, Sam owns the budget review, and Lee confirms the delivery address before the call.", context: "")
app.library!.open(cardID)
show(.questions, in: app)
startedWith = nil
app.questionsPrimaryAction()
verify(askedAboutCardSource && startedWith == nil, "Summarize Again used answers about an older source without asking")
app.askInterviewSourceChanged = { .carryOn }
app.library!.open(cardID)
show(.questions, in: app)
app.questionsPrimaryAction()
verify(startedWith?.map(\.answer) == ["The Friday after next"], "Carry On didn't use the saved answers")
app.askInterviewSourceChanged = AppDelegate.askInterviewSourceChanged

// A first answer typed just before Summarize With These Answers is used, not skipped and erased (review P1).
let typedID = try store.createNote().id
try store.saveSource(typedID, text: "Jamie: Send it Friday. Alex reviews it first. Priya books the venue, Sam owns the budget review, and Lee confirms the delivery address before the call.", context: "")
var typedInterview = InterviewProgress(provider: SummaryProvider.codex.rawValue, sourceRevisionID: try store.note(typedID).sourceRevisionID)
typedInterview.pending = [waiting]; typedInterview.drafts = [""]; typedInterview.selectedOptions = [nil]
try store.saveInterview(typedID, json: typedInterview.json())
app.library!.open(typedID)
verify(app.showingQuestions && app.noteActionButton.title == "Skip Questions", "The new interview doesn't start at Skip Questions")
let firstAnswer = app.contextPane.answers.fields[0]
// A save that fails stops the run, and the typed answer stays.
let workingSaver = app.interviewAutosaver
app.interviewAutosaver = Autosaver<InterviewDraft>(save: { _ in throw LibraryError.tooLarge })
firstAnswer.field.stringValue = "Alex leads pricing"
firstAnswer.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: firstAnswer.field))
verify(app.noteActionButton.title == "Summarize With These Answers", "The bottom bar went by the saved answers, not the one just typed")
startedWith = nil; startCount = 0
app.askAboutFailedSave = { _ in .copyText }
app.noteAction()
verify(startCount == 0 && app.showingQuestions, "A run started though the typed answer couldn't be saved")
verify(try app.interviewAutosaver?.hasUnsavedChanges == true && InterviewProgress.decode(store.note(typedID).interviewJSON) == typedInterview, "A failed answer save lost the answer or changed the note")
app.askAboutFailedSave = { _ in .discardChanges }
app.interviewAutosaver = workingSaver
firstAnswer.field.stringValue = "Alex leads pricing."
firstAnswer.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: firstAnswer.field))
verify(app.interviewAutosaver?.hasUnsavedChanges == true, "The answer saved before the click, so this doesn't test a pending one")
app.noteAction()
verify(startedWith?.map(\.answer) == ["Alex leads pricing."], "The answer typed just before the click was skipped")
verify(try InterviewProgress.decode(store.note(typedID).interviewJSON)?.history.map(\.answer) == ["Alex leads pricing."], "The answer typed just before the click was erased")
app.summaryStarter = nil

// A run finishing while Context has unsaved edits holds its result, even with Keep source text off (review P1).
var heldToken = startRun(app, on: cardID)
show(.questions, in: app)
let cardBody = try store.note(cardID).bodyMarkdown
history.keepSourceText = false
type("Friday means the 21st.", into: app.contextPane.textView)
verify(app.contextAutosaver?.hasUnsavedChanges == true, "The context saved before the run finished, so this doesn't test a pending one")
app.finish(heldToken, result: .success(summary), usage: nil)
app.localTask?.cancel(); app.localTask = nil
verify(try app.heldSummaries[cardID] != nil && store.note(cardID).bodyMarkdown == cardBody, "A result was applied over a context edit waiting to save")
verify(try store.note(cardID).contextText == "Friday means the 21st." && store.note(cardID).hasSource, "The context edit was lost or the source discarded")
app.heldSummaries[cardID] = nil
// An imported Wispr Flow meeting opens on its speaker question and says where it came from (S41).
let speakerQuestion = ClarificationQuestion(question: "Wispr Flow didn’t name Speaker 3. Who is it?", excerpt: "I'll draft the invite.", options: ["Priya Raman"])
let imported = try store.importMeeting(source: WisprFlowSource.sourceID, id: "ui-meeting", text: "Maya: Welcome.\n\nSpeaker 3: I'll draft the invite.",
                                       context: "Meeting: Harbor sync. Recorded in Wispr Flow. Speakers: Maya, Speaker 3.",
                                       date: Date(timeIntervalSince1970: 1_797_256_800), dateSource: "Wispr Flow", questions: [speakerQuestion], provider: .codex)
let importedAgain = try store.importMeeting(source: WisprFlowSource.sourceID, id: "ui-meeting", text: "Other", context: "", date: Date(),
                                            dateSource: "Wispr Flow", questions: [], provider: .codex)
verify(imported.isNew && !importedAgain.isNew && importedAgain.note.id == imported.note.id, "The same meeting became two notes")
app.library!.open(imported.note.id)
verify(app.showingQuestions && app.contextPane.answers.fields.count == 1, "An imported meeting didn't open on its speaker question")
let importedRows = app.inspectorGroups().flatMap(\.1)
verify(importedRows.contains { $0 == ("From", "Wispr Flow") } && importedRows.contains { $0.0 == "Date" && $0.1.contains("from Wispr Flow") },
       "Details don't say the note came from Wispr Flow")
// S42: a revised meeting shows Update Source with a notice; other notes don't.
app.noteHasRevision = { $0 == imported.note.id }
app.library!.open(firstID)
verify(app.updateSourceButton.isHidden, "Update Source showed on a note Wispr Flow didn't revise")
app.library!.open(imported.note.id)
verify(!app.updateSourceButton.isHidden && app.updateSourceButton.isEnabled && app.detail.stringValue.contains("newer transcript"),
       "A revised meeting didn't offer Update Source")
// Update Source runs off the main thread: while it's out, the note can't be edited, switched or
// summarized. On an edited source it asks first, bound to that note, revision and local version.
let otherNoteID = try store.createNote().id
try store.saveSource(otherNoteID, text: "Another note.", context: "")
var updates: [(id: UUID, token: String, revision: UUID?, replacing: Bool, done: (Error?) -> Void)] = []
var askedToReplace: ((Bool) -> Void)?
app.sourceRevisionToken = { $0 == imported.note.id ? "rev-1" : nil }
app.applySourceUpdate = { id, token, revision, replacing, done in updates.append((id, token, revision, replacing, done)) }
app.confirmReplaceSource = { _, done in askedToReplace = done; return {} }
let localRevision = app.openedNote?.revisionID
app.updateSourceAction()
verify(updates.count == 1 && updates[0].id == imported.note.id && updates[0].revision == localRevision && !updates[0].replacing,
       "Update Source didn't start for the open note and its version")
verify(!app.canSwitchNotes && app.window.attachedSheet != nil, "The window took input while the note's source was updating")
app.library!.open(otherNoteID)
app.updateSourceAction()
verify(app.currentNoteID == imported.note.id && updates.count == 1, "A second update or a note switch got through mid-update")
updates[0].done(LibraryError.sourceEditedSinceImport)
verify(!app.canSwitchNotes && askedToReplace != nil, "An edited source wasn't asked about, or notes could switch under the question")
app.library!.open(otherNoteID)
verify(app.currentNoteID == imported.note.id, "Notes switched while the replace question was up")
askedToReplace?(false)
verify(updates.count == 1 && app.canSwitchNotes, "Cancelling the question updated the source, or left notes locked")
askedToReplace = nil
app.updateSourceAction()
updates[1].done(LibraryError.sourceEditedSinceImport)
app.sourceRevisionToken = { $0 == imported.note.id ? "rev-2" : nil }
askedToReplace?(true)
verify(updates.count == 2, "A revision that changed while asking was applied")
askedToReplace = nil
app.updateSourceAction()
updates[2].done(LibraryError.sourceEditedSinceImport)
askedToReplace?(true)
verify(updates.count == 4 && updates[3].token == "rev-2" && updates[3].replacing && updates[3].revision == app.openedNote?.revisionID,
       "Confirming Update Source didn't replace the source for that version")
updates[3].done(nil)
verify(app.detail.stringValue.contains("Source updated") && app.canSwitchNotes && app.window.attachedSheet == nil, "A finished update didn't say so or unlock the window")
app.confirmReplaceSource = AppDelegate.confirmReplaceSource
app.noteHasRevision = { _ in false }
app.library!.open(firstID)
// And an answer changed in Context on a note with no summary yet.
let answerRunID = try store.createNote().id
try store.saveSource(answerRunID, text: "Jamie: Send it Friday. Alex reviews it first, then Sam signs. Priya books the venue, Sam owns the budget review, and Lee confirms the delivery address before the call.", context: "")
var runInterview = InterviewProgress(provider: SummaryProvider.codex.rawValue, sourceRevisionID: try store.note(answerRunID).sourceRevisionID)
runInterview.history = [answered]; runInterview.finished = true
try store.saveInterview(answerRunID, json: runInterview.json())
heldToken = startRun(app, on: answerRunID)
show(.questions, in: app)
let runAnswer = app.contextPane.answers.fields[0]
runAnswer.field.stringValue = "NOVA 2"
runAnswer.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: runAnswer.field))
verify(app.interviewAutosaver?.hasUnsavedChanges == true, "The answer saved before the run finished, so this doesn't test a pending one")
app.finish(heldToken, result: .success(summary), usage: nil)
app.localTask?.cancel(); app.localTask = nil
history.keepSourceText = true
verify(try app.heldSummaries[answerRunID] != nil && store.note(answerRunID).summaryJSON == nil, "A result was applied over an answer changed while it ran")
verify(try InterviewProgress.decode(store.note(answerRunID).interviewJSON)?.history.first?.answer == "NOVA 2", "The answer changed while it ran was lost")
// Using that held summary keeps the newer answer and shows the summary as out of date (re-review P2).
app.library!.open(answerRunID)
app.askAboutHeldSummary = { .use }
app.loadOpenNote(state: .source)
app.noteAction()
verify(try app.heldSummaries[answerRunID] == nil && store.note(answerRunID).summaryJSON != nil, "Use Summary didn't apply the held summary")
verify(try InterviewProgress.decode(store.note(answerRunID).interviewJSON)?.history.first?.answer == "NOVA 2", "Use Summary lost the answer changed while it ran")
app.library!.open(firstID)
app.library!.open(answerRunID)
verify(try store.note(answerRunID).summaryMayBeOutOfDate && app.detail.stringValue.contains("changed"), "A held summary made from older answers looks up to date")
// Context counts as a change for the saved answers, and the prompt says so.
try store.saveContext(answerRunID, "Sam signs on Monday.")
app.library!.open(answerRunID)
show(.questions, in: app)
var contextPromptShown = false
app.askInterviewSourceChanged = { contextPromptShown = true; return .cancel }
app.summaryStarter = { _, _, _ in fputs("FAIL: Cancel still summarized\n", stderr); exit(1) }
app.questionsPrimaryAction()
app.summaryStarter = nil
app.askInterviewSourceChanged = AppDelegate.askInterviewSourceChanged
verify(contextPromptShown, "A context edit didn't ask before reusing the answers")

// Turning history off from Context returns to the plain editor (review P2).
app.library!.open(cardID)
show(.questions, in: app)
verify(!app.contextPane.isHidden, "Context isn't showing before history goes off")
history.choice = .dontKeep
app.applyHistorySetting()
verify(app.library == nil && app.contextPane.isHidden && !app.showingQuestions, "Turning history off left Context showing")
verify(!app.preview.enclosingScrollView!.isHidden && app.preview.isEditable && app.preview.string.isEmpty && app.mode == .input, "Turning history off from Context didn't leave an empty editor")
verify(app.sourceLabel.stringValue != "Context" && app.editedInterview == nil, "Turning history off kept Context's label or answers")
type("Not kept either", into: app.preview)
verify((try? store.note(cardID).contextText) == "Friday means the 21st.", "Turning history off from Context changed the note")
// An old import notification clicked with history off leaves the plain editor alone.
app.meetingImports.onOpenNote?(imported.note.id)
verify(app.preview.string == "Not kept either" && app.library == nil, "Clicking an import notification with history off cleared the editor")
history.choice = .keep
app.applyHistorySetting()

// Update Source still out when history goes away: turning history off, or Delete All History,
// ends it, and its late result changes nothing on screen.
app.library!.open(imported.note.id)
app.sourceRevisionToken = { $0 == imported.note.id ? "rev-3" : nil }
var lateUpdates: [(Error?) -> Void] = []
app.applySourceUpdate = { _, _, _, _, done in lateUpdates.append(done) }
app.updateSourceAction()
verify(lateUpdates.count == 1 && app.window.attachedSheet != nil, "Update Source didn't cover the window while it ran")
// An agent can't change or move that note meanwhile; other notes are unaffected.
agentClient.setLevel(.allowed, for: .move)
agentSettings.update(agentClient)
func agentCall(_ name: String, _ arguments: [String: Any]) throws -> String {
    let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
    let response = try JSONSerialization.jsonObject(with: agent.handle(AutomationMCP.encode(request))!) as! [String: Any]
    let result = response["result"] as? [String: Any]
    guard result?["isError"] as? Bool == true else { return "ok" }
    return ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "error"
}
let updatingRevision = try store.note(imported.note.id).revisionID!.uuidString
verify(try agentCall("update_note", ["id": imported.note.id.uuidString, "revision": updatingRevision, "markdown": "# Agent"]).contains("updating this note’s source"),
       "An agent edited a note while Update Source was replacing its source")
verify(try agentCall("move_note", ["id": imported.note.id.uuidString, "folder_id": NSNull()]).contains("updating this note’s source"),
       "An agent moved a note while Update Source was replacing its source")
verify(try store.note(imported.note.id).revisionID?.uuidString == updatingRevision, "An agent's change reached the updating note")
let otherSummarized = try store.notes(in: .all).first { $0.id != imported.note.id && $0.hasResult }!
let elsewhere = try agentCall("update_note", ["id": otherSummarized.id.uuidString, "revision": otherSummarized.revisionID!.uuidString, "markdown": "# Agent edit elsewhere"])
verify(elsewhere == "ok", "An agent's edit to another note was refused during Update Source: \(elsewhere)")
// The replace question is part of the update: turning history off retires it, so a late
// Update Source answer does nothing, even with the same note and offer back after reopening.
var lateAnswer: ((Bool) -> Void)?
// Teardown dismisses only this question: an unrelated sheet on the window stays.
var questionDismissed = false
app.confirmReplaceSource = { _, done in lateAnswer = done; return { questionDismissed = true } }
let unrelatedSheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
lateUpdates[0](LibraryError.sourceEditedSinceImport)
verify(lateAnswer != nil && app.sourceConfirm != nil, "An edited source wasn't asked about")
app.window.beginSheet(unrelatedSheet)
// While it's asked, a notification for another note can't switch away from the note it's about.
let askedNote = app.currentNoteID
app.meetingImports.onOpenNote?(otherNoteID)
verify(app.currentNoteID == askedNote, "A notification switched notes while the replace question was up")
verify(try agentCall("update_note", ["id": imported.note.id.uuidString, "revision": updatingRevision, "markdown": "# Agent"]).contains("updating this note’s source"),
       "An agent edited a note while its replace question was up")
history.choice = .dontKeep
app.applyHistorySetting()
verify(app.sourceConfirm == nil && questionDismissed, "Turning history off left the replace question up")
verify(app.window.attachedSheet === unrelatedSheet, "Turning history off dismissed an unrelated sheet")
app.window.endSheet(unrelatedSheet)
history.choice = .keep
app.applyHistorySetting()
app.library!.open(imported.note.id)
lateAnswer?(true)
verify(lateUpdates.count == 1, "Answering a question from before history was turned off replaced the source")
app.confirmReplaceSource = AppDelegate.confirmReplaceSource
app.updateSourceAction()
history.choice = .dontKeep
app.applyHistorySetting()
verify(app.library == nil && app.window.attachedSheet == nil, "Turning history off during an update left the window covered")
history.choice = .keep
app.applyHistorySetting()
app.library!.open(imported.note.id)
app.updateSourceAction()
lateUpdates[1](nil)
verify(app.window.attachedSheet != nil && !app.detail.stringValue.contains("Source updated"),
       "A result from before history was turned off ended or reported the newer update")
// Delete All History with the real replace question up: it's dismissed with the note.
lateUpdates[2](LibraryError.sourceEditedSinceImport)
verify(app.sourceConfirm != nil && app.window.attachedSheet != nil, "The replace question didn't show")
app.confirmHistoryCommand = { _, _, _ in true }
verify(app.runHistoryCommand(.deleteAllHistory) != nil && app.window.attachedSheet == nil && app.currentNoteID == nil && app.sourceConfirm == nil,
       "Delete All History left the replace question up, the note open or the window covered")
verify(app.preview.string.isEmpty && lateUpdates.count == 3, "Deleted text stayed in the editor, or the dismissed question replaced a source")

// The real replace question, queued behind an unrelated sheet: History Off retires it, the
// unrelated sheet stays until it's ended, the question never shows afterwards, and the reopened
// library can switch notes. Then a real attached question ended with Cancel and no click unlocks.
history.choice = .keep
app.applyHistorySetting()
let realA = try store.createNote().id, realB = try store.createNote().id
try store.saveSource(realA, text: "Real A.", context: ""); try store.saveSource(realB, text: "Real B.", context: "")
app.library!.reload(); app.library!.open(realA)
app.sourceRevisionToken = { $0 == realA ? "rev-real" : nil }
var realUpdates: [(Error?) -> Void] = []
app.applySourceUpdate = { _, _, _, _, done in realUpdates.append(done) }
app.confirmReplaceSource = AppDelegate.confirmReplaceSource
app.updateSourceAction()
let blocker = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
realUpdates[0](LibraryError.sourceEditedSinceImport)  // Ends the progress sheet, then asks.
spin()
let realQuestion = app.window.attachedSheet
verify(realQuestion is NSPanel && app.sourceConfirm != nil, "The real replace question didn't show")
// An agent asking to summarize another note can't switch away under the question.
verify(throws: { try app.automationSummarize(realB, provider: app.selectedProvider) }, "An agent's summarize was accepted while the replace question was up")
verify(app.currentNoteID == realA && app.window.attachedSheet === realQuestion, "An agent's summarize switched notes under the replace question")
app.window.endSheet(realQuestion!, returnCode: .cancel)
spin()
verify(app.sourceConfirm == nil && app.canSwitchNotes && app.window.attachedSheet == nil, "Ending the real question with Cancel, no click, left notes locked")
app.updateSourceAction()
app.window.beginSheet(blocker)
realUpdates[1](LibraryError.sourceEditedSinceImport)
spin()
verify(app.window.attachedSheet === blocker && app.window.sheets.count == 2 && app.sourceConfirm != nil, "The question didn't queue behind the unrelated sheet")
history.choice = .dontKeep
app.applyHistorySetting()
spin()
verify(app.window.attachedSheet === blocker, "Turning history off ended the unrelated sheet")
app.window.endSheet(blocker)
spin(0.3)
verify(app.window.attachedSheet == nil && app.window.sheets.isEmpty, "The retired question showed after the unrelated sheet ended")
history.choice = .keep
app.applyHistorySetting()
app.library!.open(realA); app.library!.open(realB)
verify(app.currentNoteID == realB && realUpdates.count == 2, "The reopened library couldn't switch notes, or the retired question replaced a source")
app.confirmReplaceSource = AppDelegate.confirmReplaceSource

defaults.removePersistentDomain(forName: suite)
print("Passed \(libraryChecks) library UI checks. In-memory library; no network, model requests or clipboard writes.")
exit(0)
