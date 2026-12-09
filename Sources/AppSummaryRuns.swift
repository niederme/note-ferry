import AppKit

/// The summary in flight, kept apart from the editor so it can finish for its note while
/// another note is open (S14).
struct SummaryRun {
    var token: UUID
    var noteID: UUID?
    var operation: AppDelegate.Operation
    var date: Date
    var text: String
    var context: String
    var snapshot: ClipboardSnapshot
    var started: Date
}

/// The note a summary is for, as it was when the run began.
struct SummaryTarget {
    var noteID: UUID
    var revision: UUID?
    var sourceRevision: UUID?
    var body: String
    /// The answers the run was given. Answers changed in Context meanwhile hold the result.
    var interviewJSON: String?
}

/// A summary that finished after its note changed. It's offered, never applied over the edits.
struct HeldSummary {
    var result: SummaryResult
    var madeFromSourceRevision: UUID?
    /// The answers the run was given, so answers changed since show the summary as out of date.
    var madeFromInterviewJSON: String?
}

enum HeldSummaryChoice { case use, discard, cancel }

/// What happened to a finished summary: saved on its note, held because the note changed,
/// not saved because of an error, or not kept because there's no note to keep it on.
enum SummarySaveOutcome {
    case saved, held, failed(Error), notKept
}

struct FailedRun {
    var error: Error
    var operation: AppDelegate.Operation
}

extension AppDelegate {
    var isRunningSummary: Bool { runner != nil || claudeRunner != nil || localTask != nil }

    // MARK: Showing the run

    /// Leaves the progress view of a running summary without stopping it.
    func detachRunView() {
        guard mode == .processing, interview == nil else { return }
        timer?.invalidate(); timer = nil
        spinner.stopAnimation(nil); spinner.isHidden = true
        progress.isHidden = true
        cancelButton.isHidden = true
        mode = .input
    }

    /// Shows the note being summarized: its source, read-only, with progress and Cancel.
    func showRunningState(_ note: LibraryNote, source: LibrarySource?) {
        guard let run else { showSourceState(note, source: source); return }
        showSourceState(note, source: source)
        operation = run.operation; raw = run.text; summaryDate = run.date; snapshot = run.snapshot
        mode = .processing
        preview.isEditable = false; preview.allowsTranscriptPaste = false
        contextEditor.isEditable = false
        showProcessing(run.operation, text: run.text, since: run.started)
        resultContext = run.context
    }

    // MARK: Finishing in the background

    /// A run finished while another note or state was showing. The result is saved on its note
    /// (or held, if the note changed), and the editor is left alone. Nothing is copied, because
    /// the clipboard is for the note in front of you.
    func finishInBackground(_ run: SummaryRun, result: Result<Summary, Error>, usage: TokenUsage?) {
        let title = run.noteID.flatMap { try? libraryStore?.note($0) }.map(\.listTitle)
        let name = title.map { "“\($0)”" } ?? "A note"
        switch result {
        case .success(let summary):
            let markdown = SummaryMarkdown.markdown(summary, date: run.date)
            let total = interviewUsage.including(usage)
            switch recordLibrarySummary(summary, usage: total, run: run, markdown: markdown) {
            case .saved:
                detail.stringValue = "\(name) is summarized. Open it to copy the summary."
                if currentNoteID == run.noteID, mode == .result { loadOpenNote(state: .summary) }
            case .held:
                detail.stringValue = "\(name) changed while it was being summarized, so the summary is held. Open the note to review it."
            case .failed(let error):
                detail.stringValue = "A summary finished but couldn’t be saved: \(error.localizedDescription)"
            case .notKept:
                detail.stringValue = "A summary finished, but there was no saved note to keep it on."
            }
            NSSound(named: "Glass")?.play(); NSApp.requestUserAttention(.informationalRequest)
        case .failure(let error):
            summaryTarget = nil
            if error is CancellationError { break }
            if let id = run.noteID { failedRuns[id] = FailedRun(error: error, operation: run.operation) }
            detail.stringValue = "\(name) couldn’t be summarized: \(error.localizedDescription)"
        }
        library?.reload()
        refreshCommandBar()
    }

    /// Applies a summary to its note, unless the note changed since the run began. A change
    /// that only touched its folder or interview record is not a reason to hold it.
    func applyOrHold(_ target: SummaryTarget, _ result: SummaryResult) throws -> SummaryUndo? {
        guard let store = libraryStore else { return nil }
        // An edit still waiting to autosave counts as a change: save it first, so the check below
        // sees it. If it can't be saved, hold the result rather than apply it over the edit.
        // The source, the summary, the context box and the answers in Context all count.
        if currentNoteID == target.noteID {
            let unsaved: [() -> Bool] = [
                { self.flushIfPending(self.sourceAutosaver) }, { self.flushIfPending(self.bodyAutosaver) },
                { self.flushIfPending(self.contextAutosaver) }, { self.flushIfPending(self.interviewAutosaver) },
            ]
            if unsaved.map({ $0() }).contains(true) {
                heldSummaries[target.noteID] = HeldSummary(result: result, madeFromSourceRevision: target.sourceRevision, madeFromInterviewJSON: target.interviewJSON)
                return nil
            }
        }
        do {
            return try store.applySummary(target.noteID, result, keepSourceText: history.keepSourceText)
        } catch LibraryError.staleRevision(_) {
            let note = try store.note(target.noteID)
            if note.sourceRevisionID == target.sourceRevision && note.bodyMarkdown == target.body && note.deletedAt == nil
                && note.interviewJSON == target.interviewJSON {
                var again = result
                again.startedFromRevision = note.revisionID
                return try store.applySummary(target.noteID, again, keepSourceText: history.keepSourceText)
            }
            heldSummaries[target.noteID] = HeldSummary(result: result, madeFromSourceRevision: target.sourceRevision, madeFromInterviewJSON: target.interviewJSON)
            return nil
        }
    }

    /// Saves an autosaver's pending edit. True when an edit is still unsaved afterwards.
    private func flushIfPending<Value>(_ saver: Autosaver<Value>?) -> Bool {
        guard let saver, saver.hasUnsavedChanges else { return false }
        try? saver.flush()
        return saver.hasUnsavedChanges
    }

    // MARK: Held summaries

    func reviewHeldSummary() {
        guard let id = currentNoteID, let held = heldSummaries[id], let store = libraryStore,
              canSwitchNotes, !viewingDeletedNote, flushNote() else { return }
        switch askAboutHeldSummary() {
        case .use:
            do {
                var result = held.result
                let note = try store.note(id)
                result.startedFromRevision = note.revisionID
                result.madeFromSourceRevision = held.madeFromSourceRevision
                // Answers changed since the run: no revision of this note matches the summary, so it
                // shows as possibly out of date, and the newer answers aren't recorded as its own.
                let answersChanged = note.interviewJSON != held.madeFromInterviewJSON
                if answersChanged { result.madeFromSourceRevision = UUID() }
                // The source was edited after this summary began, so it's always kept.
                summaryUndo = try store.applySummary(id, result, keepSourceText: true)
                if !answersChanged { markInterviewFinished(id) }
                heldSummaries[id] = nil
                loadOpenNote(state: .summary)
                detail.stringValue = try store.note(id).summaryMayBeOutOfDate
                    ? "Summary applied. It was made from an earlier version of the source, so it may be out of date."
                    : "Summary applied."
            } catch { showError(error) }
        case .discard:
            heldSummaries[id] = nil
            detail.stringValue = "The held summary was discarded."
            refreshCommandBar()
        case .cancel:
            break
        }
        library?.reload()
    }

    static func askAboutHeldSummary() -> HeldSummaryChoice {
        let alert = NSAlert()
        alert.messageText = "Use the summary that finished after your changes?"
        alert.informativeText = "It was made from this note as it was before you changed it. Using it replaces the current summary and keeps your source. Edit > Undo Summarize brings the current summary back."
        alert.addButton(withTitle: "Use Summary")
        alert.addButton(withTitle: "Discard Summary")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .use
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }

    // MARK: An unavailable provider

    /// Choose Another Provider, after a provider couldn't be reached: opens the summarizer menu.
    @objc func chooseAnotherProvider() {
        guard mode == .input, !showingQuestions else { return }
        otherProviderButton.isHidden = true
        providerPicker.performClick(nil)
    }
}
