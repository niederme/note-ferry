import AppKit

/// An agent's edit to a note that wasn't in the editor. Opening the note replays it as an
/// undoable change, so Edit > Undo Agent Edit brings back the earlier text (S37).
struct PendingAgentEdit {
    let previousBody: String
    let revision: UUID?
}

/// The app's side of automation: starting the local server, the approval sheet, and applying
/// agent requests to the open window.
extension AppDelegate: AutomationHost {
    func configureAutomation() {
        let settings = AutomationSettings.shared
        settings.onChange = { [weak self] in
            self?.applyAutomationSetting()
            self?.automationWindow.refresh()
        }
        applyAutomationSetting()
    }

    /// Runs the server while Allow other apps to use Note Ferry is on, and stops it at once when it's off.
    func applyAutomationSetting() {
        let settings = AutomationSettings.shared
        if settings.isEnabled {
            if automationServer == nil { automationServer = AutomationServer(settings: settings, host: self) }
            do { try automationServer?.start() } catch {
                automationServer = nil
                automationWindow.showStatus("The automation connection couldn’t start: \(error.localizedDescription)")
            }
        } else {
            automationServer?.stop()
            automationServer = nil
        }
    }

    @objc func openAutomation() { automationWindow.show() }

    var automationStore: LibraryStore? { libraryStore }
    /// Opening a note with an unfinished interview switches to that interview's provider, so
    /// that's the provider a summary of it would use.
    func automationProvider(for noteID: UUID) -> SummaryProvider {
        guard let note = try? libraryStore?.note(noteID), !note.hasResult,
              let interview = InterviewProgress.decode(note.interviewJSON), interview.hasContent, interview.isUnfinished,
              let provider = interview.summaryProvider else { return selectedProvider }
        return provider
    }

    /// The approval sheet. Allow Once is the default button and covers this one request.
    func automationAsk(_ client: AutomationClient, _ request: AutomationRequest) -> AutomationAnswer {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "“\(client.reportedName)” wants to \(request.action)."
        let folders = request.folders.joined(separator: ", ")
        alert.informativeText = """
            Folder: \(folders)
            Permission: \(request.capability.title)

            The app’s name is what it reported when it paired on \(client.approvedAt.formatted(date: .abbreviated, time: .omitted)). Note Ferry can’t confirm it.
            """
        alert.addButton(withTitle: "Allow Once")
        if !request.capability.alwaysConfirms { alert.addButton(withTitle: "Always Allow") }
        let deny = alert.addButton(withTitle: "Don’t Allow")
        deny.keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .allowOnce
        case .alertSecondButtonReturn where !request.capability.alwaysConfirms: return .alwaysAllow
        default: return .deny
        }
    }

    func automationPrepare(noteID: UUID) throws {
        // Update Source is replacing this note's source: an agent's change waits for it.
        if noteID == sourceUpdateNoteID || noteID == sourceConfirm?.noteID {
            throw AutomationError.refused("Note Ferry is updating this note’s source from Wispr Flow. Try again in a moment. Nothing was changed.")
        }
        guard noteID == currentNoteID else { return }
        guard flushNote() else { throw AutomationError.refused("Note Ferry couldn’t save the person’s own changes to this note, so nothing was changed.") }
    }

    func automationEdited(noteID: UUID, previousBody: String, note: LibraryNote) {
        if isEditingSummary, editingSummaryNoteID == noteID {
            // The same change the person could have typed, so Undo takes it back.
            summaryEditor.replaceAllUndoably(with: note.bodyMarkdown, actionName: "Agent Edit")
            return
        }
        pendingAgentEdits[noteID] = PendingAgentEdit(previousBody: previousBody, revision: note.revisionID)
        if noteID == currentNoteID { reloadOpenNote() }
    }

    /// Called as the editor loads a note: an agent edit made while it was closed becomes undoable.
    func replayAgentEdit(for note: LibraryNote) {
        guard let edit = pendingAgentEdits.removeValue(forKey: note.id), edit.revision == note.revisionID else { return }
        summaryEditor.load(edit.previousBody)
        summaryEditor.replaceAllUndoably(with: note.bodyMarkdown, actionName: "Agent Edit")
    }

    func automationChanged() { library?.reload() }

    func automationSummarize(_ noteID: UUID, provider: SummaryProvider) throws -> String {
        guard library != nil else { throw AutomationError.refused("Note history is off in Note Ferry.") }
        guard canSwitchNotes, !isRunningSummary, !showingQuestions else {
            throw AutomationError.refused("Note Ferry is busy with another summary or questions. Try again when it’s done.")
        }
        // The person's pending edits save first, so a summary they just edited counts as edited.
        try automationPrepare(noteID: noteID)
        if let note = try? libraryStore?.note(noteID), note.isEditedSinceGenerated {
            throw AutomationError.refused("This note’s summary has the person’s edits. They can choose Summarize Again in Note Ferry to replace them.")
        }
        if noteID != currentNoteID { openNote(noteID) }
        guard currentNoteID == noteID else { throw AutomationError.refused("Note Ferry couldn’t open that note.") }
        loadOpenNote(state: .source)
        guard mode == .input, !showingQuestions else { throw AutomationError.refused("Note Ferry couldn’t start summarizing that note.") }
        // Only the provider that was approved may receive the source.
        guard selectedProvider == provider else {
            throw AutomationError.refused("This note would be summarized with \(selectedProvider.displayName), not \(provider.displayName), so nothing was sent. Try again.")
        }
        window.makeKeyAndOrderFront(nil)
        summarizeInput()
        if isRunningSummary || showingQuestions {
            return "Summarizing started in Note Ferry. If it has interview questions, they wait for the person there."
        }
        return "Summarizing didn’t start yet. The person may need to confirm it in Note Ferry."
    }
}

extension LiveMarkdownEditor {
    /// Replaces the whole text as one undoable change.
    func replaceAllUndoably(with markdown: String, actionName: String) {
        let range = NSRange(location: 0, length: (textView.string as NSString).length)
        guard textView.shouldChangeText(in: range, replacementString: markdown) else { return }
        textView.replaceCharacters(in: range, with: markdown)
        textView.didChangeText()
        textView.undoManager?.setActionName(actionName)
    }
}
