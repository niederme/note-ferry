import AppKit

/// The library window's toolbar and inspector (direction B). With history on, the window gets
/// a unified toolbar over its columns, the note's details move into an inspector on the right,
/// and the bottom bar keeps only the note's main action. With history off, none of this
/// shows and the window keeps the 2.1 layout.
extension NSToolbarItem.Identifier {
    static let newFolder = NSToolbarItem.Identifier("me.nieder.note-ferry.new-folder")
    static let searchNotes = NSToolbarItem.Identifier("me.nieder.note-ferry.search")
    static let newNote = NSToolbarItem.Identifier("me.nieder.note-ferry.new-note")
    static let listSeparator = NSToolbarItem.Identifier("me.nieder.note-ferry.list-separator")
    static let noteView = NSToolbarItem.Identifier("me.nieder.note-ferry.note-view")
    static let share = NSToolbarItem.Identifier("me.nieder.note-ferry.share")
    static let details = NSToolbarItem.Identifier("me.nieder.note-ferry.details")
}

extension AppDelegate: NSToolbarDelegate {
    func makeLibraryToolbar() -> NSToolbar {
        let toolbar = NSToolbar(identifier: "NoteFerryLibraryToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        toolbar.centeredItemIdentifiers = [.noteView]
        return toolbar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .newFolder, .sidebarTrackingSeparator, .searchNotes, .newNote, .listSeparator,
         .flexibleSpace, .noteView, .flexibleSpace, .share, .inspectorTrackingSeparator, .details]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        func button(_ label: String, _ symbol: String, _ tip: String, _ action: Selector) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = label; item.paletteLabel = label; item.toolTip = tip
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.target = self; item.action = action
            item.isBordered = true
            item.autovalidates = false
            return item
        }
        switch identifier {
        case .newFolder: return button("New Folder", "folder.badge.plus", "New Folder (⇧⌘N)", #selector(newFolder))
        case .newNote: return button("New Note", "square.and.pencil", "New Note (⌘N)", #selector(newNote))
        case .details: return button("Details", "info.circle", "Show or hide this note’s details (⌥⌘I)", #selector(toggleNoteInspector))
        case .searchNotes:
            let item = NSSearchToolbarItem(itemIdentifier: identifier)
            item.label = "Search"; item.paletteLabel = "Search"
            if let list = library?.list { item.searchField = list.searchField }
            return item
        case .listSeparator:
            return NSTrackingSeparatorToolbarItem(identifier: identifier, splitView: columns.splitView, dividerIndex: 1)
        case .noteView:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = "View"; item.paletteLabel = "Source, Context or Summary"
            noteViewPicker.removeFromSuperview()
            noteViewPicker.controlSize = .regular
            item.view = noteViewPicker
            return item
        case .share:
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            item.label = "Copy"; item.paletteLabel = "Copy"
            item.toolTip = "Copy the summary, ready to paste into Apple Notes (⌘Return)"
            item.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Copy")
            item.target = self; item.action = #selector(copySummary)
            item.showsIndicator = true
            item.autovalidates = false
            let menu = NSMenu()
            menu.addItem(withTitle: "Copy Summary", action: #selector(copySummary), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Copy Markdown", action: #selector(copyMarkdown), keyEquivalent: "").target = self
            item.menu = menu
            return item
        default: return nil
        }
    }

    @objc func toggleNoteInspector() {
        guard library != nil else { return }
        columns.setInspectorShown(!columns.isInspectorShown)
        refreshInspector()
    }

    /// Puts the window in its library or 2.1 layout. Called when history turns on or off.
    func applyLibraryChrome() {
        let on = library != nil
        let switcherItem = libraryToolbar.items.first { $0.itemIdentifier == .noteView }
        if on {
            // The switcher moves between the toolbar and the 2.1 header; the toolbar item takes
            // it back each time, or its constraints would reach into the header.
            if let switcherItem, switcherItem.view !== noteViewPicker || noteViewPicker.superview === labelRow {
                noteViewPicker.removeFromSuperview()
                noteViewPicker.controlSize = .regular
                switcherItem.view = noteViewPicker
            }
            if window.toolbar !== libraryToolbar { window.toolbar = libraryToolbar }
            window.toolbarStyle = .unified
            window.titleVisibility = .hidden
            noteHeader.isHidden = true
            if detail.superview !== commandBar {
                detailInHeaderWidth?.isActive = false
                detail.removeFromSuperview()
                commandBar.insertArrangedSubview(detail, at: 0)
            }
            detail.font = .systemFont(ofSize: 12)
            detail.maximumNumberOfLines = 2
            detail.lineBreakMode = .byTruncatingTail
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detail.setContentHuggingPriority(.defaultLow, for: .horizontal)
            // The note's source and summary read as one document surface.
            (preview.enclosingScrollView as? EditorScrollView)?.showsEditingBackground = false
        } else {
            window.toolbar = nil
            window.titleVisibility = .visible
            noteHeader.isHidden = false
            if detail.superview === commandBar {
                commandBar.removeArrangedSubview(detail); detail.removeFromSuperview()
                headerText.addArrangedSubview(detail)
                detailInHeaderWidth?.isActive = true
            }
            (preview.enclosingScrollView as? EditorScrollView)?.showsEditingBackground = mode == .input && !showingQuestions
            detail.font = .systemFont(ofSize: 13)
            detail.maximumNumberOfLines = 0
            detail.lineBreakMode = .byWordWrapping
            if noteViewPicker.superview !== labelRow {
                switcherItem?.view = nil
                noteViewPicker.removeFromSuperview()
                noteViewPicker.controlSize = .small
                labelRow.addArrangedSubview(noteViewPicker)
            }
        }
    }

    /// The bottom bar with history on: the note's main action (with Format Only beside
    /// Summarize), the status line and Summarized with. New Note, the provider and Copy live in
    /// the toolbar and inspector. Runs after every refresh of the bar.
    func refreshLibraryCommandBar() {
        guard library != nil else { formatMenuButton.isHidden = true; return }
        newButton.isHidden = true
        // The note's context lives in the Context view.
        contextSection.isHidden = true
        providerPicker.isHidden = true
        providerInfoButton.isHidden = true
        detailsButton.isHidden = true
        let editingSource = mode == .input && !showingQuestions
        formatMenuButton.isHidden = !editingSource || formatButton.isHidden
        formatMenuButton.isEnabled = formatButton.isEnabled
        formatButton.isHidden = true
        // Copy is in the toolbar; the bar keeps Summarize Again for a summarized note.
        // Copy is in the toolbar, and a run's only action is Cancel.
        primaryButton.isHidden = mode == .result || mode == .processing
        if (preview.enclosingScrollView as? EditorScrollView)?.showsEditingBackground == true {
            (preview.enclosingScrollView as? EditorScrollView)?.showsEditingBackground = false
        }
        // Only the read-only views say so.
        if viewingDeletedNote && !sourceLabel.stringValue.hasSuffix("Read only") {
            sourceLabel.stringValue += " · Read only"
        }
        refreshEditedLabel()
        refreshToolbar()
        refreshInspector()
    }

    func configureFormatMenuButton() {
        formatMenuButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "More ways to process")
        formatMenuButton.bezelStyle = .rounded
        formatMenuButton.imagePosition = .imageOnly
        formatMenuButton.target = self
        formatMenuButton.action = #selector(showFormatMenu(_:))
        formatMenuButton.toolTip = "Format Only (⇧⌘Return): keep the wording and format it on this Mac. No AI."
        formatMenuButton.setAccessibilityLabel("More ways to process: Format Only")
        formatMenuButton.isHidden = true
        if let index = commandBar.arrangedSubviews.firstIndex(of: primaryButton) {
            commandBar.insertArrangedSubview(formatMenuButton, at: index + 1)
            commandBar.setCustomSpacing(2, after: primaryButton)
        }
    }

    @objc func showFormatMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "Format Only", action: #selector(formatInput), keyEquivalent: "\r")
        item.keyEquivalentModifierMask = [.command, .shift]
        item.target = self
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    /// “Edited” after the first change to a summary, next to Summarized with.
    func refreshEditedLabel() {
        guard library != nil, mode == .result, !privacy.stringValue.isEmpty else { return }
        let base = privacy.stringValue.replacingOccurrences(of: " · Edited", with: "")
        let edited = (openedNote?.isEditedSinceGenerated ?? false)
            || (isEditingSummary && openedNote?.generatedMarkdown != nil && resultMarkdown != openedNote?.generatedMarkdown)
        privacy.stringValue = edited ? base + " · Edited" : base
    }

    func refreshToolbar() {
        guard window.toolbar === libraryToolbar else { return }
        for item in libraryToolbar.items {
            switch item.itemIdentifier {
            case .newNote: item.isEnabled = canSwitchNotes
            case .newFolder: item.isEnabled = library != nil
            case .share: item.isEnabled = mode == .result && resultMarkdown != nil
            case .details: item.isEnabled = library != nil
            default: break
            }
        }
    }

    func refreshInspector() {
        guard library != nil, columns.isInspectorShown else { return }
        inspector.show(groups: inspectorGroups(), provider: selectedProvider,
                       providerEnabled: mode == .input && !showingQuestions && !viewingDeletedNote)
    }

    /// The open note's details, in groups.
    func inspectorGroups() -> [(String, [(String, String)])] {
        guard let id = currentNoteID, let store = libraryStore, let note = try? store.note(id) else { return [] }
        let folders = (try? store.folders()) ?? []
        let words = { (text: String) in text.split(whereSeparator: \.isWhitespace).count }
        let source = (try? store.source(for: id)) ?? nil
        var noteRows: [(String, String)] = [
            ("Date", note.date.formatted(date: .long, time: .omitted) + {
                switch note.meetingDateSource {
                case "summarized"?: return ", set when it was first summarized"
                case nil: return ", the day the note was created"
                case let other?: return ", from \(other)"
                }
            }()),
            ("Created", note.createdAt.formatted(date: .abbreviated, time: .shortened)),
            ("Last edited", note.updatedAt.formatted(date: .abbreviated, time: .shortened)),
            ("Folder", note.folderID.flatMap { id in folders.first { $0.id == id }?.name } ?? "None"),
        ]
        if note.hasResult { noteRows.append(("Words", words(note.bodyMarkdown).formatted())) }
        let exports = (try? store.exports(for: id)) ?? []
        noteRows.append(("Apple Notes", exports.first.map { "Exported to \($0.folderName) in \($0.account) from \($0.macName), \($0.exportedAt.formatted(date: .abbreviated, time: .shortened))" + (exports.count > 1 ? ". \(exports.count) times in all." : "") } ?? "Not exported yet"))
        var summaryRows: [(String, String)] = []
        if note.kind == .format && note.hasResult {
            summaryRows.append(("Status", note.isEditedSinceGenerated ? "Formatted, then edited" : "Formatted on this Mac. No AI was used."))
        } else if let providerID = note.providerID {
            let usage = note.usageJSON.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
            summaryRows.append(("Summarizer", Self.providerName(providerID) + (note.model.map { $0.isEmpty ? "" : ", \($0)" } ?? "")))
            if let seconds = usage["seconds"] as? Int { summaryRows.append(("Time", "\(seconds / 60):\(String(format: "%02d", seconds % 60))")) }
            if let input = usage["input"] as? Int, let output = usage["output"] as? Int {
                summaryRows.append(("Tokens", "\(input.formatted()) in, \(output.formatted()) out"))
            } else {
                summaryRows.append(("Tokens", "Not reported"))
            }
            summaryRows.append(("Status", note.isEditedSinceGenerated ? "Edited" : "Summarized"))
        } else {
            summaryRows.append(("Status", "Not summarized yet"))
        }
        var sourceRows: [(String, String)] = source?.text.map { [("Kept", "On this Mac"), ("Length", "\(words($0).formatted()) words")] }
            ?? [("Kept", note.summaryJSON == nil ? "No source yet" : "Not kept")]
        if let origin = note.importSource { sourceRows.insert(("From", Self.importSourceName(origin)), at: 0) }
        return [("Note", noteRows), (note.kind == .format ? "Formatted text" : "Summary", summaryRows), ("Source", sourceRows)]
    }

    @objc func inspectorProviderChanged(_ sender: NSPopUpButton) {
        guard SummaryProvider.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        providerPicker.selectItem(at: sender.indexOfSelectedItem)
        providerPickerChanged()
        refreshInspector()
    }
}

/// The inspector on the right: the open note's details, and the summarizer for its next run.
final class NoteInspectorViewController: NSViewController {
    private let stack = NSStackView()
    let providerPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let empty = NSTextField(labelWithString: "No note open")

    override func loadView() {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        let document = InspectorDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -16),
        ])
        for provider in SummaryProvider.allCases { providerPicker.addItem(withTitle: provider.displayName) }
        providerPicker.action = #selector(AppDelegate.inspectorProviderChanged(_:))
        providerPicker.setAccessibilityLabel("Summarize with")
        empty.textColor = .secondaryLabelColor
        view = scroll
        view.setAccessibilityLabel("Note details")
    }

    func show(groups: [(String, [(String, String)])], provider: SummaryProvider, providerEnabled: Bool) {
        _ = view
        providerPicker.target = NSApp.delegate
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !groups.isEmpty else { stack.addArrangedSubview(empty); return }
        let run = NSTextField(labelWithString: "Summarize with")
        run.font = .systemFont(ofSize: 11, weight: .semibold); run.textColor = .secondaryLabelColor
        stack.addArrangedSubview(run)
        providerPicker.selectItem(at: SummaryProvider.allCases.firstIndex(of: provider) ?? 0)
        providerPicker.isEnabled = providerEnabled
        stack.addArrangedSubview(providerPicker)
        stack.setCustomSpacing(28, after: providerPicker)
        for (title, rows) in groups {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11, weight: .semibold); label.textColor = .secondaryLabelColor
            stack.addArrangedSubview(label)
            for (name, value) in rows {
                let row = NSTextField(wrappingLabelWithString: "\(name): \(value)")
                row.font = .systemFont(ofSize: 12)
                row.isSelectable = true
                stack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(28, after: last) }
        }
    }

    /// The inspector's text, for tests.
    var text: String {
        stack.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
    }
}

private final class InspectorDocumentView: NSView {
    override var isFlipped: Bool { true }
}
