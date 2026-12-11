import AppKit

/// The latest text of a note's summary, waiting to autosave.
struct BodyDraft {
    let noteID: UUID
    let markdown: String
}

/// Editing a saved note's summary in place (S15). With history on, a note's Summary state is the
/// live Markdown editor; it saves as you type, like the source. With history off, or for a note
/// in Recently Deleted, the summary stays the read-only preview it was in 2.1.
///
/// The editor only ever holds Markdown. Copy summary, Copy Markdown and export always start from
/// that Markdown (rendered by MarkdownFormatter), never from what the editor displays.
extension AppDelegate {
    func configureSummaryEditor(in root: NSStackView, after previewScroll: NSScrollView) {
        let scroll = summaryEditor.scrollView
        (scroll as? EditorScrollView)?.showsEditingBackground = false
        scroll.autoresizingMask = []
        let view = summaryEditor.textView
        view.textContainerInset = NSSize(width: 24, height: 25)
        view.drawsBackground = false
        view.setAccessibilityLabel("Summary")
        view.setAccessibilityHelp("Edit the summary. Markdown marks show on the line you're editing. Changes save as you type.")
        summaryEditor.controller.onTextChange = { [weak self] in self?.summaryEdited() }
        root.insertArrangedSubview(scroll, at: (root.arrangedSubviews.firstIndex(of: previewScroll) ?? root.arrangedSubviews.count - 1) + 1)
        scroll.widthAnchor.constraint(equalTo: previewScroll.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        let preferredHeight = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 250)
        preferredHeight.priority = .defaultHigh; preferredHeight.isActive = true
        scroll.isHidden = true
    }

    /// The open note's summary is in the live editor.
    var isEditingSummary: Bool { editingSummaryNoteID != nil && editingSummaryNoteID == currentNoteID }

    /// Shows the editor when the open note's Summary state is showing and can be edited, and the
    /// read-only preview otherwise. The editor reloads only when it isn't already editing this
    /// note, so refreshing the window never disturbs typing.
    func syncSummaryEditor() {
        let editable = library != nil && mode == .result && !showingQuestions && !viewingDeletedNote && resultMarkdown != nil
        guard editable, let id = currentNoteID, savedResultNoteID == id else { hideSummaryEditor(); return }
        if editingSummaryNoteID == id { return }
        guard let note = openedNote, note.hasResult else { hideSummaryEditor(); return }
        editingSummaryNoteID = id
        resultMarkdown = note.bodyMarkdown
        rich = nil  // Rendered from the Markdown when copied.
        summaryEditor.load(note.bodyMarkdown)
        replayAgentEdit(for: note)
        summaryEditor.textView.setAccessibilityLabel(note.kind == .format ? "Formatted text" : "Summary")
        // Asked before the preview hides: hiding it hands focus to the next view in the window.
        let noteHadFocus = window.firstResponder === preview || window.firstResponder === window
        preview.enclosingScrollView?.isHidden = true
        summaryEditor.scrollView.isHidden = false
        summaryEditor.textView.scrollToBeginningOfDocument(nil)
        if noteHadFocus { window.makeFirstResponder(summaryEditor.textView) }
    }

    /// Back to the preview. A pending edit keeps saving on its own; every command that leaves the
    /// note saves it first.
    /// A result that isn't the saved summary is about to show (or none): the editor stays away
    /// until the result is saved and `savedResultNoteID` names its note again.
    func leaveSavedResult() {
        savedResultNoteID = nil
        hideSummaryEditor()
    }

    func hideSummaryEditor() {
        let wasShowing = !summaryEditor.scrollView.isHidden
        editingSummaryNoteID = nil
        summaryEditor.scrollView.isHidden = true
        preview.enclosingScrollView?.isHidden = !contextPane.isHidden
        if wasShowing, window.firstResponder === summaryEditor.textView { window.makeFirstResponder(preview) }
    }

    /// The person changed the summary. The Markdown is what Copy and export use from now on.
    func summaryEdited() {
        guard let id = editingSummaryNoteID, id == currentNoteID else { return }
        let markdown = summaryEditor.textView.string
        resultMarkdown = markdown
        rich = nil
        bodyAutosaver?.update(BodyDraft(noteID: id, markdown: markdown))
        refreshEditedLabel()
    }

    /// The rich text Copy summary puts on the clipboard. An edited summary is rendered from its
    /// Markdown by MarkdownFormatter, so it looks like 2.1's output (spike 4).
    func richForCopy() throws -> NSAttributedString? {
        if let rich { return rich }
        guard let markdown = resultMarkdown else { return nil }
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppError.message("This \(resultName) is empty, so there’s nothing to copy. Your clipboard is unchanged.")
        }
        let rendered = try MarkdownFormatter.render(markdown)
        rich = rendered
        return rendered
    }
}
