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
    var canSwitchNotes: Bool {
        mode != .processing && interview == nil && runner == nil && claudeRunner == nil && localTask == nil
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
        controller.onOpen = { [weak self] id in self?.openNote(id) }
        controller.onOpenNoteChanged = { [weak self] in self?.reloadOpenNote() }
        controller.onError = { [weak self] error in self?.showError(error) }
        controller.saveOpenNote = { [weak self] in self?.flushNote() ?? true }
        library = controller
        sourceAutosaver = Autosaver<SourceDraft>(
            save: { draft in try store.saveSource(draft.noteID, text: draft.text, context: draft.context) },
            onSaved: { [weak self] in DispatchQueue.main.async { self?.autosaveSucceeded() } },
            onFailure: { [weak self] error in DispatchQueue.main.async { self?.autosaveFailed(error) } })
        columns.showLibrary(controller)
        applyWindowSizing()
        // Text already in the window becomes the first note.
        if mode == .input { noteTextChanged() }
        refreshLibraryControls()
    }

    /// Returns false, leaving history on, when the open note couldn't be saved and the person
    /// didn't choose Discard Changes.
    @discardableResult
    func closeLibrary() -> Bool {
        guard library != nil else { return true }
        guard flushNote() else { return false }
        leaveCurrentNote()
        sourceAutosaver = nil
        library = nil
        currentNoteID = nil
        summaryUndo = nil; summaryTarget = nil
        columns.showLibrary(nil)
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
        guard let saver = sourceAutosaver else { return true }
        while true {
            do { try saver.flush(); return true } catch {
                switch askAboutFailedSave(error) {
                case .tryAgain: continue
                case .copyText:
                    copyUnsavedText(preview.string)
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
        if id != currentNoteID { leaveCurrentNote() }
        currentNoteID = id
        library?.setOpenNote(id)
        if id == nil { clearNoteEditor() } else { loadOpenNote(preferSource: false) }
        library?.reload()
    }

    func reloadOpenNote() {
        guard currentNoteID != nil, canSwitchNotes, flushNote() else { return }
        loadOpenNote(preferSource: mode == .input)
    }

    func clearNoteEditor() {
        viewingDeletedNote = false
        newTranscript()
        refreshLibraryControls()
    }

    /// Shows the open note: its summary or formatted text when it has one, else its source.
    func loadOpenNote(preferSource: Bool) {
        guard let store = libraryStore, let id = currentNoteID, let note = try? store.note(id) else {
            currentNoteID = nil; clearNoteEditor(); return
        }
        let source = (try? store.source(for: id)) ?? nil
        viewingDeletedNote = note.deletedAt != nil
        snapshot = nil; lastWrite = nil; rich = nil; resultMarkdown = nil
        clarificationRetry = nil
        if !note.bodyMarkdown.isEmpty && !(preferSource && source != nil) {
            showLibraryResult(note, source: source)
        } else {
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
        refreshLibraryControls()
    }

    func showLibraryResult(_ note: LibraryNote, source: LibrarySource?) {
        switch note.kind == .format ? nil : note.providerID {
        case nil: operation = .format
        case ProviderID.appleIntelligence: operation = .local
        case ProviderID.claude: operation = .claude
        default: operation = .codex
        }
        resultContext = operation == .format ? "" : note.contextText
        raw = source?.text
        let rendered = (try? MarkdownFormatter.render(note.bodyMarkdown)) ?? NSAttributedString(string: note.bodyMarkdown, attributes: inputAttributes)
        displayRich(rendered)
        resultMarkdown = note.bodyMarkdown
        if viewingDeletedNote {
            preview.allowsTranscriptPaste = false
            detail.stringValue = "This note is in Recently Deleted. Recover it to edit or summarize it."
        } else if note.summaryMayBeOutOfDate {
            detail.stringValue = "The source changed after this summary. Summarize again to update it."
        } else {
            detail.stringValue = "Choose \(copyButton.title) to copy it, then paste into Apple Notes."
        }
    }

    // MARK: Summaries

    /// Called when a summary starts: saves the source, dates the note, and remembers the revision
    /// so a note that changed meanwhile isn't overwritten.
    func prepareLibrarySummary(date: Date) {
        summaryTarget = nil
        guard library != nil else { return }
        do {
            guard let id = try saveSourceNow(), let store = libraryStore else { return }
            let note = try store.setMeetingDateIfAbsent(id, date: date, source: "summarized")
            summaryTarget = (id, note.revisionID)
        } catch { detail.stringValue = "This summary won’t be saved to your library: \(error.localizedDescription)" }
    }

    func recordLibrarySummary(_ summary: Summary, usage: TokenUsage?) {
        guard let target = summaryTarget, let store = libraryStore else { return }
        summaryTarget = nil
        let providerID: String
        let model: String?
        switch operation {
        case .local: providerID = ProviderID.appleIntelligence; model = nil
        case .claude: providerID = ProviderID.claude; model = ClaudeRunner.modelID
        default: providerID = ProviderID.codex; model = ProviderSettings.shared.codexModel
        }
        let usageJSON = usage.flatMap { try? JSONSerialization.data(withJSONObject: ["input": $0.input, "output": $0.output]) }
            .map { String(decoding: $0, as: UTF8.self) }
        do {
            let json = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
            let result = SummaryResult(summaryJSON: json, markdown: resultMarkdown ?? "", providerID: providerID, model: model,
                                       usageJSON: usageJSON, startedFromRevision: target.revision)
            summaryUndo = try store.applySummary(target.noteID, result, keepSourceText: history.keepSourceText)
            if !history.keepSourceText { detail.stringValue += " The source moved to Recently Deleted." }
        } catch {
            detail.stringValue = "Copied, but not saved to your library: \(error.localizedDescription)"
        }
        library?.reload()
        refreshLibraryControls()
    }

    /// Format only: the input becomes the note's body.
    func recordLibraryFormat() {
        guard library != nil else { return }
        do {
            guard let id = try saveSourceNow(), let store = libraryStore else { return }
            try store.applyFormat(id, keepSourceText: history.keepSourceText)
            summaryUndo = nil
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
        guard canUndoSummary, let undo = summaryUndo, let store = libraryStore else { return }
        do {
            try store.undoSummary(undo)
            summaryUndo = nil
            loadOpenNote(preferSource: true)
            detail.stringValue = "Summary undone."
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

    @objc func showNoteView(_ sender: NSSegmentedControl) {
        guard currentNoteID != nil, canSwitchNotes, flushNote() else { refreshLibraryControls(); return }
        loadOpenNote(preferSource: sender.selectedSegment == 1)
    }

    /// The Summary/Source switch shows when the open note has both.
    func refreshLibraryControls() {
        let note = currentNoteID.flatMap { try? libraryStore?.note($0) }
        let hasBoth = note.map { !$0.bodyMarkdown.isEmpty && $0.hasSource } ?? false
        noteViewPicker.isHidden = !hasBoth
        noteViewPicker.setLabel(note?.kind == .format ? "Formatted" : "Summary", forSegment: 0)
        noteViewPicker.selectedSegment = mode == .result ? 0 : 1
        noteViewPicker.isEnabled = canSwitchNotes
        newButton.title = library == nil ? "Clear" : "New Note"
        newButton.toolTip = library == nil ? "Clear this window so you can paste new text." : "Start a new note (⌘N)."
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
                sourceAutosaver?.discard()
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
