import AppKit

/// What the source autosaver writes: the open note's text and context.
struct SourceDraft {
    var noteID: UUID
    var text: String
    var context: String
}

/// The library side of the main window: which note is open, saving it as you type, and
/// recording summaries. With history off none of this runs and the window works as in 2.1.
extension AppDelegate {
    var libraryStore: LibraryStore? { library?.store }

    /// Whether another note may be opened, created or deleted right now.
    /// With notes kept, a running summary doesn't hold the window: it finishes for its own note
    /// while another one is open (S14). An interview still does, because it asks in a sheet.
    var canSwitchNotes: Bool {
        guard interview == nil, sourceUpdateNoteID == nil, sourceConfirm == nil else { return false }
        return library != nil || (mode != .processing && !isRunningSummary)
    }

    // MARK: Turning history on and off

    func applyHistorySetting() {
        if history.isOn { openLibrary() }
        else if !closeLibrary() { history.choice = .keep }  // The open note couldn't be saved; history stays on.
        providerSettingsWindow.refreshHistory()
    }

    func openLibrary() {
        guard library == nil else { return }
        let store: LibraryStore
        do { store = try makeLibraryStore() } catch {
            let alert = NSAlert()
            alert.messageText = "Note history couldn’t open."
            alert.informativeText = "\(error.localizedDescription)\n\nNote Ferry will work without saving notes until it’s fixed."
            alert.runModal()
            return
        }
        _ = try? store.purgeExpired()
        let controller = LibraryController(store: store)
        controller.canSwitchNotes = { [weak self] in self?.canSwitchNotes ?? false }
        controller.runningNoteID = { [weak self] in self?.run?.noteID }
        controller.onOpen = { [weak self] id in self?.openNote(id) }
        controller.onOpenNoteChanged = { [weak self] in self?.reloadOpenNote() }
        controller.onError = { [weak self] error in self?.showError(error) }
        controller.saveOpenNote = { [weak self] in self?.flushNote() ?? true }
        library = controller
        sourceAutosaver = Autosaver<SourceDraft>(
            save: { draft in try store.saveSource(draft.noteID, text: draft.text, context: draft.context) },
            onSaved: { [weak self] in DispatchQueue.main.async { self?.autosaveSucceeded() } },
            onFailure: { [weak self] error in DispatchQueue.main.async { self?.autosaveFailed(error) } })
        bodyAutosaver = Autosaver<BodyDraft>(
            label: "me.nieder.note-ferry.body-autosave",
            save: { draft in try store.saveBody(draft.noteID, markdown: draft.markdown) },
            onSaved: { [weak self] in DispatchQueue.main.async { self?.autosaveSucceeded() } },
            onFailure: { [weak self] error in DispatchQueue.main.async { self?.autosaveFailed(error) } })
        contextAutosaver = Autosaver<ContextDraft>(
            label: "me.nieder.note-ferry.context-autosave",
            save: { draft in try store.saveContext(draft.noteID, draft.text) },
            onSaved: { [weak self] in DispatchQueue.main.async { self?.autosaveSucceeded() } },
            onFailure: { [weak self] error in DispatchQueue.main.async { self?.autosaveFailed(error) } })
        interviewAutosaver = Autosaver<InterviewDraft>(
            label: "me.nieder.note-ferry.interview-autosave",
            save: { draft in try store.saveInterview(draft.noteID, json: draft.json, markingSourceChanged: draft.marksSummaryStale) },
            onFailure: { [weak self] error in DispatchQueue.main.async { self?.autosaveFailed(error) } })
        columns.inspectorController = inspector
        columns.showLibrary(controller)
        applyLibraryChrome()
        applyWindowSizing()
        // Text already in the window becomes the first note.
        if mode == .input { noteTextChanged() }
        refreshLibraryControls()
        applyMeetingSources()
    }

    /// Returns false, leaving history on, when the open note couldn't be saved and the person
    /// didn't choose Discard Changes.
    @discardableResult
    func closeLibrary() -> Bool {
        guard library != nil else { return true }
        endSourceUpdate()  // Its result no longer applies to anything on screen.
        guard flushNote() else { return false }
        // Context only exists in the library: leave it for the plain editor first.
        let leavingContext = showingQuestions
        hideContextPane()
        showingQuestions = false
        editedInterview = nil
        leaveCurrentNote()
        hideSummaryEditor()
        if leavingContext { newTranscript() }
        sourceAutosaver = nil
        bodyAutosaver = nil
        interviewAutosaver = nil
        contextAutosaver = nil
        library = nil
        applyMeetingSources()
        currentNoteID = nil
        summaryUndo = nil; summaryTarget = nil
        columns.showLibrary(nil)
        applyLibraryChrome()
        applyWindowSizing()
        refreshLibraryControls()
        return true
    }

    func applyWindowSizing() {
        guard let window else { return }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        if library != nil {
            window.minSize = NSSize(width: min(900, visible.width), height: min(560, visible.height))
            if window.frame.width < min(1180, visible.width) {
                var frame = window.frame
                frame.size.width = min(1180, visible.width)
                window.setFrame(frame, display: true)
            }
        } else {
            window.minSize = NSSize(width: min(620, window.frame.width), height: min(560, window.frame.height))
        }
    }

    func showHistoryChoice(upgrading: Bool) {
        guard history.choice == nil else { return }
        historyChoiceWindow.onChoose = { [weak self] choice, keepSource in
            guard let self else { return }
            self.history.choice = choice
            self.history.keepSourceText = keepSource
            self.applyHistorySetting()
        }
        historyChoiceWindow.show(upgrading: upgrading)
    }

    // MARK: Saving

    /// Saves pending edits now. Returns false when saving failed and the person didn't choose
    /// Discard Changes: whatever was about to happen (switching, deleting, quitting, turning
    /// history off) must stop, and the edit stays pending. Copy Text keeps the edit too.
    @discardableResult
    func flushNote() -> Bool {
        // Answers edited in Context too: a run never goes ahead without them.
        if let saver = interviewAutosaver, !flush(saver, text: { self.editedInterview.map { Self.questionsRecord($0).string } ?? "" }) { return false }
        if let saver = sourceAutosaver, !flush(saver, text: { self.preview.string }) { return false }
        if let saver = contextAutosaver, !flush(saver, text: { self.contextPane.textView.string }) { return false }
        if let saver = bodyAutosaver, !flush(saver, text: { self.summaryEditor.textView.string }) { return false }
        return true
    }

    /// Saves one autosaver's pending edit, asking what to do when that fails.
    private func flush<Value>(_ saver: Autosaver<Value>, text: () -> String) -> Bool {
        while true {
            do { try saver.flush(); return true } catch {
                switch askAboutFailedSave(error) {
                case .tryAgain: continue
                case .copyText:
                    copyUnsavedText(text())
                    detail.stringValue = "Text copied. Your changes still aren’t saved, so nothing else was changed."
                    return false
                case .discardChanges:
                    saver.discard()
                    return true
                }
            }
        }
    }

    enum FailedSaveChoice { case tryAgain, copyText, discardChanges }

    static func askAboutFailedSave(_ error: Error) -> FailedSaveChoice {
        let alert = NSAlert()
        alert.messageText = "This note couldn’t be saved."
        alert.informativeText = "\(error.localizedDescription)\n\nTry again, copy the text to keep it somewhere else, or discard the unsaved changes."
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Copy Text")
        alert.addButton(withTitle: "Discard Changes")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .tryAgain
        case .alertSecondButtonReturn: return .copyText
        default: return .discardChanges
        }
    }

    /// Removes notes and sources whose 30 days in Recently Deleted are up. Runs at launch and
    /// every few hours while the app is open, whether or not history is on, as long as a library
    /// exists on this Mac.
    func purgeExpiredHistory() {
        if let store = libraryStore { _ = try? store.purgeExpired(); library?.reload(); return }
        guard libraryExists(), let store = try? makeLibraryStore() else { return }
        _ = try? store.purgeExpired()
    }

    func autosaveSucceeded() {
        library?.reload()
        if autosaveFailing {
            autosaveFailing = false
            if mode == .input { detail.stringValue = "Saved." }
        }
    }

    func autosaveFailed(_ error: Error) {
        autosaveFailing = true
        detail.stringValue = "Couldn’t save this note: \(error.localizedDescription) Your text is still here."
    }

    /// The source or context changed in the editor. Creates the note on the first character.
    func noteTextChanged() {
        guard let library, mode == .input, !viewingDeletedNote else { return }
        let text = preview.string, context = contextEditor.string
        if currentNoteID == nil {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            do {
                let note = try library.store.createNote(folderID: library.folderForNewNotes)
                currentNoteID = note.id
            } catch { showError(error); return }
            // A new note isn't in Recently Deleted, so show where it went.
            if library.isShowingRecentlyDeleted { library.sidebar.select(.all) }
            library.setOpenNote(currentNoteID)
            refreshLibraryControls()
        }
        guard let id = currentNoteID else { return }
        sourceAutosaver?.update(SourceDraft(noteID: id, text: text, context: context))
    }

    /// Writes the editor's text straight to the store, for when a summary or format starts.
    /// Creates the note when there isn't one yet. Returns the note, or nil with history off.
    func saveSourceNow() throws -> UUID? {
        guard let library, !viewingDeletedNote else { return nil }
        guard flushNote() else { throw AppError.message("This note couldn’t be saved, so nothing was summarized.") }
        if currentNoteID == nil {
            currentNoteID = try library.store.createNote(folderID: library.folderForNewNotes).id
        }
        guard let id = currentNoteID else { return nil }
        try library.store.saveSource(id, text: raw ?? preview.string, context: contextEditor.string)
        library.setOpenNote(id)
        return id
    }

    // MARK: Opening notes

    /// Leaves the open note, removing it if it never got any text (as after ⌘N).
    func leaveCurrentNote() {
        if let id = currentNoteID, let store = libraryStore { _ = try? store.removeIfEmpty(id) }
    }

    func openNote(_ id: UUID?) {
        guard canSwitchNotes else { library?.setOpenNote(currentNoteID); return }
        guard flushNote() else { library?.setOpenNote(currentNoteID); return }
        // Undo Summarize lasts until the note is closed (S13).
        if id != currentNoteID { leaveCurrentNote(); summaryUndo = nil }
        currentNoteID = id
        library?.setOpenNote(id)
        if id == nil { clearNoteEditor() } else { loadOpenNote(preferSource: false) }
        library?.reload()
    }

    func reloadOpenNote() {
        guard currentNoteID != nil, canSwitchNotes, flushNote() else { return }
        loadOpenNote(state: showingQuestions ? .questions : (mode == .input ? .source : nil))
    }

    func clearNoteEditor() {
        updateSourceButton.isHidden = true
        detachRunView()
        viewingDeletedNote = false
        newTranscript()
        refreshLibraryControls()
    }

    func showLibraryResult(_ note: LibraryNote, source: LibrarySource?) {
        switch note.kind == .format ? nil : note.providerID {
        case nil: operation = .format
        case ProviderID.appleIntelligence: operation = .local
        case ProviderID.claude: operation = .claude
        case ProviderID.openAI: operation = .openAI
        default: operation = .codex
        }
        resultContext = operation == .format ? "" : note.contextText
        raw = source?.text
        let rendered = (try? MarkdownFormatter.render(note.bodyMarkdown)) ?? NSAttributedString(string: note.bodyMarkdown, attributes: inputAttributes)
        displayRich(rendered)
        resultMarkdown = note.bodyMarkdown
        savedResultNoteID = note.id  // This is the saved summary, so it can be edited.
        if viewingDeletedNote {
            preview.allowsTranscriptPaste = false
            detail.stringValue = "This note is in Recently Deleted. Recover it to edit or summarize it."
        } else if note.summaryMayBeOutOfDate {
            detail.stringValue = "The source or context changed after this summary. Summarize again to use it."
        } else {
            detail.stringValue = "Press ⌘Return or Copy in the toolbar, then paste into Apple Notes."
        }
    }

    // MARK: Summaries

    /// Called when a summary starts: saves the source, dates the note, and remembers the revision
    /// so a note that changed meanwhile isn't overwritten.
    /// Returns the date the summary's title uses: the note's meeting date when it has one (such
    /// as a date an agent gave it), so the title matches the date in the list.
    @discardableResult
    func prepareLibrarySummary(date: Date) -> Date {
        summaryTarget = nil
        guard library != nil else { return date }
        do {
            guard let id = try saveSourceNow(), let store = libraryStore else { return date }
            let note = try store.setMeetingDateIfAbsent(id, date: date, source: "summarized")
            summaryTarget = SummaryTarget(noteID: id, revision: note.revisionID, sourceRevision: note.sourceRevisionID, body: note.bodyMarkdown, interviewJSON: note.interviewJSON)
            return note.meetingDate ?? date
        } catch { detail.stringValue = "This summary won’t be saved to your library: \(error.localizedDescription)" }
        return date
    }

    /// Saves a finished summary on its note. A note that changed since the run began gets the
    /// summary held and offered instead (S14). `markdown` comes from a run that finished in the
    /// background, when the editor isn't showing it.
    @discardableResult
    func recordLibrarySummary(_ summary: Summary, usage: TokenUsage?, run: SummaryRun? = nil, markdown: String? = nil) -> SummarySaveOutcome {
        guard let target = summaryTarget, libraryStore != nil else { return .notKept }
        summaryTarget = nil
        let providerID: String
        let model: String?
        switch run?.operation ?? operation {
        case .local: providerID = ProviderID.appleIntelligence; model = nil
        case .claude: providerID = ProviderID.claude; model = ClaudeRunner.modelID
        case .openAI: providerID = ProviderID.openAI; model = OpenAIRunner.modelID
        default: providerID = ProviderID.codex; model = ProviderSettings.shared.codexModel
        }
        // Tokens when the provider reported them, and the time the summary took, for Details.
        var usageFields: [String: Int] = ["seconds": max(0, Int(Date().timeIntervalSince(run?.started ?? started)))]
        if let usage { usageFields["input"] = usage.input; usageFields["output"] = usage.output }
        let usageJSON = (try? JSONSerialization.data(withJSONObject: usageFields, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) }
        let outcome: SummarySaveOutcome
        do {
            let json = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
            let result = SummaryResult(summaryJSON: json, markdown: markdown ?? resultMarkdown ?? "", providerID: providerID, model: model,
                                       usageJSON: usageJSON, startedFromRevision: target.revision)
            if let undo = try applyOrHold(target, result) {
                summaryUndo = undo
                // The result on screen is now this note's saved summary, so the editor may take over.
                if markdown == nil, currentNoteID == target.noteID, mode == .result { savedResultNoteID = target.noteID }
                markInterviewFinished(target.noteID)
                if !history.keepSourceText { detail.stringValue += " The source moved to Recently Deleted." }
                outcome = .saved
            } else {
                detail.stringValue = "The summary finished after this note changed, so it wasn’t applied. Choose Review Held Summary to use it or discard it."
                outcome = .held
            }
        } catch {
            detail.stringValue = (markdown == nil ? "Copied, but not saved to your library: " : "A summary finished but couldn’t be saved: ") + error.localizedDescription
            outcome = .failed(error)
        }
        library?.reload()
        refreshLibraryControls()
        return outcome
    }

    /// Format only: the input becomes the note's body.
    func recordLibraryFormat() {
        guard library != nil else { return }
        do {
            guard let id = try saveSourceNow(), let store = libraryStore else { return }
            try store.applyFormat(id, keepSourceText: history.keepSourceText)
            summaryUndo = nil
            if mode == .result { savedResultNoteID = id }
        } catch { detail.stringValue = "Copied, but not saved to your library: \(error.localizedDescription)" }
        library?.reload()
        refreshLibraryControls()
    }

    /// Undo Summarize applies to the open note until its source changes after the summary.
    var canUndoSummary: Bool {
        guard let undo = summaryUndo, undo.previous.id == currentNoteID, canSwitchNotes,
              let note = try? libraryStore?.note(undo.previous.id) else { return false }
        return note.sourceRevisionID == undo.sourceRevisionAfter && note.deletedAt == nil
    }

    @objc func undoSummarize() {
        guard flushNote(), canUndoSummary, let undo = summaryUndo, let store = libraryStore else { return }
        // Edits made to the new summary go away with it, so ask first (S13 keeps the earlier edits).
        if let note = try? store.note(undo.previous.id), note.isEditedSinceGenerated,
           !confirmHistoryCommand("Undo Summarize?", "The summary goes back to how it was before, and your changes to the new summary are lost.", "Undo Summarize") {
            return
        }
        let after = try? store.note(undo.previous.id)
        do {
            try store.undoSummary(undo)
            summaryUndo = nil
            // Redo puts the summary back. Not when the undo brought back a source the summary
            // had let go: redoing would have to discard it again.
            if let after, undo.discardedSourceID == nil {
                summaryRedo = (SummaryUndo(previous: after, discardedSourceID: nil, sourceRevisionAfter: after.sourceRevisionID), undo)
            }
            loadOpenNote(preferSource: true)
            detail.stringValue = "Summary undone."
        } catch { showError(error) }
        library?.reload()
    }

    var canRedoSummary: Bool {
        guard let redo = summaryRedo?.redo, redo.previous.id == currentNoteID, canSwitchNotes,
              let note = try? libraryStore?.note(redo.previous.id) else { return false }
        return note.sourceRevisionID == redo.sourceRevisionAfter && note.deletedAt == nil
    }

    /// Edit > Redo Summarize: the summary comes back as it was, and Undo Summarize works again.
    @objc func redoSummarize() {
        guard flushNote(), canRedoSummary, let (redo, undo) = summaryRedo, let store = libraryStore else { return }
        if let note = try? store.note(redo.previous.id), note.isEditedSinceGenerated,
           !confirmHistoryCommand("Redo Summarize?", "The summary comes back, and your changes since Undo Summarize are lost.", "Redo Summarize") {
            return
        }
        do {
            try store.undoSummary(redo)
            redoingSummary = true
            summaryUndo = undo
            redoingSummary = false
            summaryRedo = nil
            loadOpenNote(state: .summary)
            detail.stringValue = "Summary redone."
        } catch { showError(error) }
        library?.reload()
    }

    // MARK: Commands

    @objc func newNote() {
        guard library != nil else { newTranscript(); return }
        guard canSwitchNotes, flushNote() else { return }
        leaveCurrentNote()
        currentNoteID = nil
        library?.setOpenNote(nil)
        clearNoteEditor()
        library?.reload()
    }

    @objc func newFolder() { library?.newFolder() }

    @objc func deleteCurrentNote() {
        guard let library, let id = currentNoteID, canSwitchNotes, flushNote() else { return }
        if viewingDeletedNote { library.deleteNow(id) } else { library.delete(id) }
    }

    // MARK: History & Privacy commands from Settings

    func runHistoryCommand(_ command: ProviderSettingsWindow.HistoryCommand) -> String? {
        let store: LibraryStore
        do { store = try libraryStore ?? makeLibraryStore() } catch { return error.localizedDescription }
        let confirmed: Bool
        switch command {
        case .emptyRecentlyDeleted:
            confirmed = confirmHistoryCommand("Empty Recently Deleted?", "Notes and sources in Recently Deleted are removed from this Mac right away. This can’t be undone.", "Empty")
        case .deleteDiscardedSources:
            confirmed = confirmHistoryCommand("Delete discarded sources now?", "Sources waiting in Recently Deleted are removed from this Mac right away. Their notes are kept. This can’t be undone.", "Delete Sources")
        case .deleteAllHistory:
            confirmed = confirmHistoryCommand("Delete all note history?", "Every note, folder and source on this Mac is removed, including Recently Deleted. This can’t be undone.", "Delete All History")
        }
        guard confirmed else { return nil }
        // The cleanups save the open note first, like the sidebar's commands, so the editor never
        // falls back to older stored text. Delete All History removes the note anyway, so it skips
        // the save and drops the pending edit only once the deletion has worked.
        if command != .deleteAllHistory, !flushNote() {
            return "Nothing was deleted, because the open note couldn’t be saved."
        }
        let message: String
        do {
            switch command {
            case .emptyRecentlyDeleted:
                let count = try store.emptyRecentlyDeleted()
                message = count == 1 ? "Removed 1 item from Recently Deleted." : "Removed \(count) items from Recently Deleted."
            case .deleteDiscardedSources:
                let count = try store.deleteDiscardedSourcesNow()
                message = count == 1 ? "Deleted 1 discarded source." : "Deleted \(count) discarded sources."
            case .deleteAllHistory:
                _ = try store.deleteAllHistory()
                endSourceUpdate()
                sourceAutosaver?.discard()
                bodyAutosaver?.discard()
                summaryUndo = nil
                message = "All note history on this Mac was deleted."
            }
        } catch { return error.localizedDescription }
        if library != nil {
            // Only a note that no longer exists changes the editor. A note that's still there was
            // just saved, so its text in the editor is already the newest.
            if let id = currentNoteID, (try? store.note(id)) == nil {
                currentNoteID = nil
                if canSwitchNotes { clearNoteEditor() }
            }
            library?.reload()
            refreshLibraryControls()
        }
        return message
    }

    static func confirmHistoryCommand(_ title: String, _ message: String, _ action: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
