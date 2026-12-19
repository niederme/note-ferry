import AppKit

/// The states a note shows: the text it was made from, the interview, and the result (S11).
enum NoteState { case source, questions, summary }

/// What the Questions state asked the next summary run to do.
enum ResumeChoice: Equatable { case continueInterview, skip, answers, savedAnswers }

/// What the interview autosaver writes: the open note's interview, as JSON.
struct InterviewDraft {
    var noteID: UUID
    var json: String?
    /// Answers changed after they were used for the summary, which may now be out of date.
    var marksSummaryStale = false
}

/// The answer when the source changed after an interview asked its questions.
enum InterviewSourceChoice { case carryOn, startOver, cancel }

/// An interview about to run: the note it's saved on, the saved interview it picks up, and what
/// the note had before, put back when a new interview ends without asking anything.
struct InterviewStart {
    var noteID: UUID?
    var resuming: InterviewProgress?
    var sourceRevisionID: UUID?
    var previousJSON: String?
}

/// The note's states, the saved interview, Summarize Again and the Details popover.
extension AppDelegate {
    var openedNote: LibraryNote? { currentNoteID.flatMap { try? libraryStore?.note($0) } }

    /// The open note's interview, when it asked anything or was waiting for questions.
    var openInterview: InterviewProgress? {
        InterviewProgress.decode(openedNote?.interviewJSON).flatMap { $0.hasContent ? $0 : nil }
    }

    // MARK: The saved interview (S14)

    /// Saves the source, and finds the note's unfinished interview to pick up. Asks first when
    /// the source changed since its questions. Returns nil when the person cancelled or the
    /// source couldn't be saved.
    func prepareInterview() -> InterviewStart? {
        guard library != nil else { return InterviewStart() }
        let id: UUID?
        do { id = try saveSourceNow() } catch { showError(error); return nil }
        guard let id, let note = try? libraryStore?.note(id) else { return InterviewStart() }
        var start = InterviewStart(noteID: id, sourceRevisionID: note.sourceRevisionID, previousJSON: note.interviewJSON)
        if let saved = InterviewProgress.decode(note.interviewJSON), saved.isUnfinished, saved.hasContent {
            if let asked = saved.sourceRevisionID, asked != note.sourceRevisionID {
                switch askInterviewSourceChanged() {
                case .carryOn: start.resuming = saved
                case .startOver: break
                case .cancel: return nil
                }
            } else {
                start.resuming = saved
            }
        }
        return start
    }

    /// Writes where the interview ended. One that never asked anything leaves the note as it was.
    func endInterview(_ start: InterviewStart, progress: InterviewProgress?) {
        guard let id = start.noteID, let store = libraryStore else { return }
        interviewAutosaver?.discard()
        var json = start.previousJSON
        if var progress, progress.hasQuestions {
            progress.awaitingResponse = false
            json = progress.json()
        }
        do { try store.saveInterview(id, json: json) } catch { autosaveFailed(error) }
    }

    /// Skip Questions or Summarize With These Answers: drafts become answers, and the interview
    /// is kept as a record of what the summary used. Returns the answers to summarize with.
    func finishSavedInterview(skipping: Bool, sourceRevisionID: UUID? = nil) -> [Clarification] {
        guard let id = currentNoteID, let store = libraryStore,
              var progress = InterviewProgress.decode(openedNote?.interviewJSON) else { return [] }
        let answers = skipping ? progress.history : progress.answersSoFar
        progress.history = answers
        progress.pending = []; progress.drafts = []; progress.selectedOptions = []
        progress.currentQuestion = 0; progress.awaitingResponse = false
        if let sourceRevisionID { progress.sourceRevisionID = sourceRevisionID }
        do { try store.saveInterview(id, json: progress.json()) } catch { autosaveFailed(error) }
        return answers
    }

    /// A summary was saved: the interview it used is a record now, not a task.
    func markInterviewFinished(_ id: UUID) {
        guard let store = libraryStore, let note = try? store.note(id),
              var progress = InterviewProgress.decode(note.interviewJSON), progress.isUnfinished else { return }
        progress.finished = true
        progress.awaitingResponse = false
        _ = try? store.saveInterview(id, json: progress.json())
    }

    static func askInterviewSourceChanged() -> InterviewSourceChoice {
        let alert = NSAlert()
        alert.messageText = "The source or context changed since these questions."
        alert.informativeText = "Carry on with your answers so far, or start over with new questions about the current source and context."
        alert.addButton(withTitle: "Carry On")
        alert.addButton(withTitle: "Start Over")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .carryOn
        case .alertSecondButtonReturn: return .startOver
        default: return .cancel
        }
    }

    // MARK: Showing a state

    func loadOpenNote(preferSource: Bool) { loadOpenNote(state: preferSource ? .source : nil) }

    /// Shows a state of the open note. With no state given: Summary once there is one, Questions
    /// for an unfinished interview, else Source. A missing state falls back the same way.
    func loadOpenNote(state requested: NoteState?, allowEmptySource: Bool = false) {
        guard let store = libraryStore, let id = currentNoteID, let note = try? store.note(id) else {
            currentNoteID = nil; clearNoteEditor(); return
        }
        let source = (try? store.source(for: id)) ?? nil
        detachRunView()
        hideContextPane()
        showingQuestions = false
        editedInterview = nil
        detailsPopover.close()
        viewingDeletedNote = note.deletedAt != nil
        snapshot = nil; lastWrite = nil; rich = nil; resultMarkdown = nil
        clarificationRetry = nil
        let interview = InterviewProgress.decode(note.interviewJSON).flatMap { $0.hasContent ? $0 : nil }
        let hasBody = note.hasResult
        // The note being summarized shows its progress, with Cancel, until another state is chosen.
        if requested == nil, let run, run.noteID == id, isRunningSummary {
            showRunningState(note, source: source)
            refreshLibraryControls()
            return
        }
        let state: NoteState
        switch requested {
        case .summary? where hasBody: state = .summary
        case .questions?: state = .questions
        case .source? where source != nil || !hasBody || allowEmptySource: state = .source
        default:
            if hasBody { state = .summary }
            else if interview?.isUnfinished == true { state = .questions }
            else { state = .source }
        }
        switch state {
        case .summary: showLibraryResult(note, source: source)
        case .questions: showQuestions(note, interview)
        case .source: showSourceState(note, source: source)
        }
        if heldSummaries[id] != nil && !viewingDeletedNote {
            detail.stringValue = "A summary finished after you changed this note, so it wasn’t applied. Choose Review Held Summary to use it or discard it."
        }
        refreshSourceUpdate()
        if let failure = failedRuns.removeValue(forKey: id) {
            let shown = operation
            operation = failure.operation
            showError(failure.error)
            operation = shown
        }
        refreshLibraryControls()
    }

    func showSourceState(_ note: LibraryNote, source: LibrarySource?) {
        updatingText = true
        preview.textStorage?.setAttributedString(NSAttributedString(string: source?.text ?? "", attributes: inputAttributes))
        preview.typingAttributes = inputAttributes
        preview.undoManager?.removeAllActions()
        contextEditor.string = note.contextText
        contextEditor.undoManager?.removeAllActions()
        contextExpanded = !note.contextText.isEmpty
        updatingText = false
        raw = nil
        showInputControls()
        preview.scrollToBeginningOfDocument(nil)
        if viewingDeletedNote {
            preview.isEditable = false; preview.allowsTranscriptPaste = false
            contextEditor.isEditable = false
            detail.stringValue = "This note is in Recently Deleted. Recover it to edit or summarize it."
            refreshCommandBar()
        } else if note.summaryJSON != nil || note.kind == .format {
            detail.stringValue = note.summaryMayBeOutOfDate
                ? "Source changed since the summary. Summarize again to update it."
                : "The source this note was made from."
        }
    }

    /// The Questions state: a read-only record of the interview, with its next steps in the
    /// bottom bar. The editor never holds source text here, so nothing in it is saved.
    func showQuestions(_ note: LibraryNote, _ interview: InterviewProgress?) {
        showingQuestions = true
        mode = .input
        clearRecovery()
        providerInfoPopover.close()
        progress.isHidden = true
        providerAttribution.isHidden = true
        contextSection.isHidden = true
        sourceLabel.stringValue = "Context"
        raw = nil
        updatingText = true
        preview.textStorage?.setAttributedString(interview.map(Self.questionsRecord) ?? NSAttributedString())
        preview.setSelectedRange(NSRange(location: 0, length: 0))
        preview.undoManager?.removeAllActions()
        updatingText = false
        preview.isEditable = false; preview.allowsTranscriptPaste = false
        preview.setAccessibilityLabel("Context: questions and answers, read only")
        (preview.enclosingScrollView as? EditorScrollView)?.showsEditingBackground = false
        preview.scrollToBeginningOfDocument(nil)
        // The interview first, then the person's own context, editable unless deleted.
        contextEditor.string = note.contextText
        contextPane.show(interview: interview, context: note.contextText,
                         editable: !viewingDeletedNote && canSwitchNotes)
        contextPane.isHidden = false
        preview.enclosingScrollView?.isHidden = true
        if let provider = interview?.summaryProvider { selectedProvider = provider }
        if viewingDeletedNote {
            detail.stringValue = "This note is in Recently Deleted. Recover it to continue."
        } else if note.summaryMayBeOutOfDate {
            detail.stringValue = "The source or context changed since this summary. Summarize again to use it."
        } else if let interview, !interview.isUnfinished {
            detail.stringValue = "The questions and answers used for this note’s summary."
        } else if let interview, interview.awaitingResponse && interview.pending.isEmpty {
            detail.stringValue = "Note Ferry stopped while waiting for questions. Nothing is sent again until you choose Retry Questions."
        } else if interview != nil {
            detail.stringValue = "Your answers are saved as you type. Continue the interview, or summarize now."
        } else {
            detail.stringValue = "Anything you add here goes with the source when you summarize."
        }
        refreshCommandBar()
    }

    /// The person typed in the context box: saved on its own, and kept in step with the
    /// context that runs send.
    func contextPaneChanged(_ text: String) {
        guard library != nil, let id = currentNoteID, showingQuestions, !viewingDeletedNote else { return }
        updatingText = true
        contextEditor.string = text
        updatingText = false
        contextAutosaver?.update(ContextDraft(noteID: id, text: text))
        if openedNote?.summaryJSON != nil {
            detail.stringValue = "Context changed since this summary. Summarize again to use it."
        }
    }

    /// The person changed an answer in Context: saved with the note, and a summary made from
    /// the earlier answers is marked as possibly out of date.
    func contextAnswersChanged(_ progress: InterviewProgress) {
        guard library != nil, let id = currentNoteID, showingQuestions, !viewingDeletedNote else { return }
        let summarized = openedNote?.summaryJSON != nil
        editedInterview = progress
        interviewAutosaver?.update(InterviewDraft(noteID: id, json: progress.json(), marksSummaryStale: summarized && progress.finished))
        if summarized { detail.stringValue = "Context changed since this summary. Summarize again to use it." }
        refreshQuestionsCommandBar()
    }

    func hideContextPane() {
        guard !contextPane.isHidden else { return }
        if window.firstResponder === contextPane.textView { window.makeFirstResponder(preview) }
        contextPane.isHidden = true
        preview.enclosingScrollView?.isHidden = false
    }

    /// Each question with its answer. Skipped ones say so; pending ones show the draft so far.
    static func questionsRecord(_ interview: InterviewProgress) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let question: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.textColor]
        let answer: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.textColor]
        let quiet: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.secondaryLabelColor]
        var number = 0
        func add(_ item: Clarification, _ reply: String, emptyLabel: String) {
            number += 1
            if text.length > 0 { text.append(NSAttributedString(string: "\n\n", attributes: answer)) }
            text.append(NSAttributedString(string: "\(number). \(item.question.question)\n", attributes: question))
            let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            text.append(NSAttributedString(string: trimmed.isEmpty ? emptyLabel : trimmed, attributes: trimmed.isEmpty ? quiet : answer))
        }
        for item in interview.history { add(item, item.answer, emptyLabel: "Skipped") }
        for (item, draft) in zip(interview.pending, interview.pendingAnswers) { add(item, draft, emptyLabel: "Unanswered") }
        if interview.awaitingResponse && interview.pending.isEmpty {
            if text.length > 0 { text.append(NSAttributedString(string: "\n\n", attributes: answer)) }
            text.append(NSAttributedString(string: "Waiting for more questions when Note Ferry stopped.", attributes: quiet))
        }
        return text
    }

    func refreshQuestionsCommandBar() {
        let interview = editedInterview ?? openInterview
        let unfinished = interview?.isUnfinished ?? false
        let waiting = interview.map { $0.awaitingResponse && $0.pending.isEmpty } ?? false
        let summarized = openedNote?.summaryJSON != nil
        primaryButton.title = !unfinished ? (summarized ? "Summarize Again" : "Summarize") : (waiting ? "Retry Questions" : "Continue Interview")
        primaryButton.toolTip = waiting ? "Ask for questions again. Nothing was resent automatically."
            : (!unfinished && interview?.hasQuestions == true ? "Summarize again with these answers." : nil)
        primaryButton.isEnabled = !viewingDeletedNote && canSwitchNotes && !isRunningSummary && (unfinished || openedNote?.hasSource == true)
        window.defaultButtonCell = primaryButton.cell as? NSButtonCell
        noteActionButton.isHidden = !unfinished
        noteActionButton.title = interview?.hasAnswers == true ? "Summarize With These Answers" : "Skip Questions"
        noteActionButton.toolTip = interview?.hasAnswers == true ? "Summarize now with the answers so far." : "Summarize now with no answers."
        noteActionButton.isEnabled = !viewingDeletedNote && canSwitchNotes && !isRunningSummary
        formatButton.isHidden = true
        providerPicker.isHidden = false; providerPicker.isEnabled = false
        providerPicker.selectItem(withTag: SummaryProvider.allCases.firstIndex(of: selectedProvider) ?? 0)
        providerInfoButton.isHidden = true
        newButton.isHidden = false; newButton.isEnabled = canSwitchNotes
        refreshLibraryControls()
    }

    func questionsPrimaryAction() {
        guard flushNote() else { return }
        if let interview = openInterview, interview.isUnfinished { runFromQuestions(.continueInterview) }
        else if openInterview?.hasQuestions == true { summarizeAgain(withSavedAnswers: true) }
        else { summarizeAgain() }
    }

    /// Continue Interview, Retry Questions, Skip Questions and Summarize With These Answers all
    /// run from the source, so the source goes back in the editor first.
    func runFromQuestions(_ choice: ResumeChoice) {
        guard showingQuestions, canSwitchNotes, !viewingDeletedNote, flushNote() else { return }
        // Skip or answers is decided from the saved answers, after the edits above are saved.
        var choice = choice
        if choice == .skip || choice == .answers { choice = openInterview?.hasAnswers == true ? .answers : .skip }
        loadOpenNote(state: .source)
        guard mode == .input, !showingQuestions else { return }
        resumeChoice = choice
        summarizeInput()
        resumeChoice = nil
    }

    // MARK: Summarize Again (S13, S50)

    func refreshNoteActionButton() {
        if library != nil, mode != .processing, !viewingDeletedNote, let id = currentNoteID, heldSummaries[id] != nil {
            noteActionButton.isHidden = false
            noteActionButton.title = "Review Held Summary…"
            noteActionButton.toolTip = "A summary finished after this note changed. Use it or discard it."
            noteActionButton.isEnabled = canSwitchNotes
            return
        }
        guard library != nil, mode == .result, !viewingDeletedNote, let note = openedNote,
              note.kind == .summary, note.summaryJSON != nil else { noteActionButton.isHidden = true; return }
        noteActionButton.isHidden = false
        noteActionButton.title = note.hasSource ? "Summarize Again" : "Paste New Source"
        noteActionButton.toolTip = note.hasSource
            ? "Summarize this note’s source again. The new summary replaces this one."
            : "Source no longer kept. Paste a new source to summarize again."
        noteActionButton.isEnabled = canSwitchNotes && !isRunningSummary
    }

    @objc func noteAction() {
        if !showingQuestions, let id = currentNoteID, heldSummaries[id] != nil { reviewHeldSummary(); return }
        if showingQuestions { runFromQuestions(openInterview?.hasAnswers == true ? .answers : .skip) }
        else { summarizeAgain() }
    }

    /// Summarizes the note's kept source again into the same note. Edits made to the summary
    /// are only replaced after the warning (S50); Undo Summarize still brings them back.
    @objc func summarizeAgain() { summarizeAgain(withSavedAnswers: false) }

    /// With saved answers, from Context: the finished interview's answers, as edited there, go
    /// with the source instead of a new interview.
    func summarizeAgain(withSavedAnswers: Bool) {
        guard library != nil, let id = currentNoteID, canSwitchNotes, !isRunningSummary, !viewingDeletedNote, flushNote(),
              let note = openedNote else { return }
        guard note.hasSource else { pasteNewSource(); return }
        let run = { [weak self] in
            guard let self, self.currentNoteID == id, self.canSwitchNotes else { return }
            self.loadOpenNote(state: .source)
            guard self.mode == .input, !self.showingQuestions else { return }
            self.resumeChoice = withSavedAnswers ? .savedAnswers : nil
            self.summarizeInput()
            self.resumeChoice = nil
        }
        if note.isEditedSinceGenerated {
            confirmReplaceEdits(window) { if $0 { run() } }
        } else {
            run()
        }
    }

    /// The source was discarded or purged: an empty source editor for this note, ready to paste.
    func pasteNewSource() {
        loadOpenNote(state: .source, allowEmptySource: true)
        detail.stringValue = "Source no longer kept. Paste a new source, then summarize again."
        window.makeFirstResponder(preview)
    }

    static func confirmReplaceEdits(_ window: NSWindow, _ done: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Replace your edited summary?"
        alert.informativeText = "Summarize Again replaces this summary, including your changes to it. Edit > Undo Summarize brings them back."
        alert.addButton(withTitle: "Cancel")  // The default button, so Return never replaces edits.
        alert.addButton(withTitle: "Summarize Again").keyEquivalent = ""
        alert.buttons[0].keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { done($0 == .alertSecondButtonReturn) }
    }

    // MARK: Revert to Generated

    var canRevertToGenerated: Bool {
        guard library != nil, canSwitchNotes, !viewingDeletedNote, !showingQuestions, let note = openedNote else { return false }
        // An edit still waiting to autosave counts too.
        return note.isEditedSinceGenerated || (isEditingSummary && note.generatedMarkdown != nil && resultMarkdown != note.generatedMarkdown)
    }

    @objc func revertToGeneratedSummary() {
        guard let id = currentNoteID, let store = libraryStore, flushNote(), canRevertToGenerated else { return }
        guard confirmHistoryCommand("Revert to the generated summary?", "Your changes to this summary are replaced by the summary as it was generated.", "Revert") else { return }
        do {
            try store.revertToGenerated(id)
            loadOpenNote(state: .summary)
            detail.stringValue = "Reverted to the generated summary."
        } catch { showError(error) }
        library?.reload()
    }

    // MARK: State switch

    @objc func showNoteView(_ sender: NSSegmentedControl) {
        guard noteStates.indices.contains(sender.selectedSegment) else { refreshLibraryControls(); return }
        showNoteState(noteStates[sender.selectedSegment])
    }

    /// View > Show Source, Show Context and Show Summary (⌘1, ⌘2, ⌘3), in that order.
    static let menuNoteStates: [NoteState] = [.source, .questions, .summary]

    @objc func showNoteViewFromMenu(_ sender: NSMenuItem) {
        guard Self.menuNoteStates.indices.contains(sender.tag) else { return }
        showNoteState(Self.menuNoteStates[sender.tag])
    }

    /// Switches the open note's view, from the toolbar or the View menu. The note's pending
    /// edits are saved first; nothing changes when they can't be.
    func showNoteState(_ state: NoteState) {
        guard currentNoteID != nil, canSwitchNotes, noteStates.contains(state), flushNote() else {
            refreshLibraryControls(); return
        }
        loadOpenNote(state: state)
        // The caret shows the summary takes typing.
        if state == .summary, isEditingSummary {
            window.makeFirstResponder(summaryEditor.textView)
            summaryEditor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    /// Source, Questions and Summary, for the states the open note has. Hidden with only one.
    func refreshLibraryControls() {
        let note = openedNote
        var states: [NoteState] = []
        if let note {
            let editingSource = mode == .input && !showingQuestions
            if note.hasSource || !note.hasResult || editingSource { states.append(.source) }
            states.append(.questions)  // Context is always there, for the person's own context.
            if note.hasResult { states.append(.summary) }
        }
        noteStates = states
        noteViewPicker.segmentCount = states.count
        for (index, state) in states.enumerated() {
            let label: String
            switch state {
            case .source: label = "Source"
            case .questions: label = "Context"
            case .summary: label = note?.kind == .format ? "Formatted" : "Summary"
            }
            noteViewPicker.setLabel(label, forSegment: index)
            noteViewPicker.setWidth(0, forSegment: index)
        }
        noteViewPicker.isHidden = states.count < 2
        let current: NoteState = showingQuestions ? .questions : (mode == .result ? .summary : .source)
        noteViewPicker.selectedSegment = states.firstIndex(of: current) ?? -1
        noteViewPicker.isEnabled = canSwitchNotes
        detailsButton.isHidden = note == nil
        syncSummaryEditor()
        newButton.title = library == nil ? "Clear" : "New Note"
        newButton.toolTip = library == nil ? "Clear this window so you can paste new text." : "Start a new note (⌘N)."
        refreshLibraryCommandBar()
    }

    // MARK: Details (S11)

    func configureDetailsButton() {
        detailsButton.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        detailsButton.imagePosition = .imageLeading
        detailsButton.bezelStyle = .accessoryBarAction
        detailsButton.controlSize = .small
        detailsButton.target = self
        detailsButton.action = #selector(showDetails)
        detailsButton.toolTip = "Date, summarizer, tokens, time and Apple Notes export for this note."
        detailsButton.setAccessibilityLabel("Note details")
        detailsButton.isHidden = true
        detailsPopover.behavior = .transient
    }

    @objc func showDetails() {
        if library != nil { toggleNoteInspector(); return }
        if detailsPopover.isShown { detailsPopover.close(); return }
        guard let text = detailsText() else { return }
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.isSelectable = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setAccessibilityLabel("Note details")
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.widthAnchor.constraint(equalToConstant: 320),
            label.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 16),
            label.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor, constant: -16)
        ])
        detailsPopover.contentViewController = controller
        detailsPopover.show(relativeTo: detailsButton.bounds, of: detailsButton, preferredEdge: .maxY)
    }

    /// The open note's details: its date and where it came from, the summarizer, model, tokens
    /// and time, and its Apple Notes exports from this Mac.
    func detailsText() -> String? {
        guard let id = currentNoteID, let store = libraryStore, let note = try? store.note(id) else { return nil }
        var lines: [String] = []
        let dateOrigin: String
        switch note.meetingDateSource {
        case "summarized"?: dateOrigin = "set when it was first summarized"
        case nil: dateOrigin = "the day the note was created"
        case let other?: dateOrigin = "from \(other)"
        }
        lines.append("Date: \(note.date.formatted(date: .long, time: .omitted)), \(dateOrigin)")
        lines.append("Created: \(note.createdAt.formatted(date: .abbreviated, time: .shortened))")
        lines.append("Updated: \(note.updatedAt.formatted(date: .abbreviated, time: .shortened))")
        if let origin = note.importSource { lines.append("From: \(Self.importSourceName(origin))") }
        lines.append("")
        if note.kind == .format && !note.bodyMarkdown.isEmpty {
            lines.append("Formatted on this Mac. No AI was used.")
        } else if let providerID = note.providerID {
            let usage = note.usageJSON.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
            lines.append("Summarizer: \(Self.providerName(providerID))")
            if let model = note.model, !model.isEmpty { lines.append("Model: \(model)") }
            if let input = usage["input"] as? Int, let output = usage["output"] as? Int {
                lines.append("Tokens: \(input.formatted()) input / \(output.formatted()) output")
            } else {
                lines.append("Tokens: not reported")
            }
            if let seconds = usage["seconds"] as? Int {
                lines.append("Time: \(seconds / 60):\(String(format: "%02d", seconds % 60))")
            }
            if note.isEditedSinceGenerated { lines.append("Edited since it was generated.") }
        } else {
            lines.append("Not summarized yet.")
        }
        lines.append("")
        let exports = (try? store.exports(for: id)) ?? []
        if let latest = exports.first {
            lines.append("Apple Notes: exported to \(latest.folderName) in \(latest.account) from \(latest.macName), \(latest.exportedAt.formatted(date: .abbreviated, time: .shortened))")
            if exports.count > 1 { lines.append("Exported \(exports.count) times in all.") }
        } else {
            lines.append("Apple Notes: not exported yet")
        }
        return lines.joined(separator: "\n")
    }

    /// Where an imported note came from, by its source id.
    static func importSourceName(_ id: String) -> String {
        id == WisprFlowSource.sourceID ? "Wispr Flow" : id
    }

    static func providerName(_ id: String) -> String {
        switch id {
        case ProviderID.appleIntelligence: return SummaryProvider.apple.displayName
        case ProviderID.claude: return SummaryProvider.claude.displayName
        case ProviderID.openAI: return SummaryProvider.openAI.displayName
        default: return SummaryProvider.codex.displayName
        }
    }
}
