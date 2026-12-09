import AppKit

extension NSPasteboard.PasteboardType {
    /// A note dragged from the list onto a folder. Carries the note's id only.
    static let noteFerryNote = NSPasteboard.PasteboardType("me.nieder.note-ferry.note-id")
}

/// The library's sidebar and note list, and the commands they offer. The note itself is the
/// app delegate's view, shown in the third column. Everything here reads and writes through
/// `LibraryStore`; the app delegate owns which note is open and saves its edits.
final class LibraryController: NSObject {
    let store: LibraryStore
    let sidebar = SidebarViewController()
    let list = NoteListViewController()

    private(set) var section: LibraryStore.Section = .all
    private(set) var search = ""
    /// The note open in the third column, or nil for a new note that has no text yet.
    private(set) var openNoteID: UUID?

    /// Whether another note may be opened now. False while a summary or interview is running.
    var canSwitchNotes: () -> Bool = { true }
    /// The note being summarized, if any. Its row says so.
    var runningNoteID: () -> UUID? = { nil }
    /// The person picked a note in the list (or the open note left the list). Nil clears the note.
    var onOpen: (UUID?) -> Void = { _ in }
    /// Something changed that the open note should reload for: it was moved, deleted or recovered.
    var onOpenNoteChanged: () -> Void = {}
    var onError: (Error) -> Void = { _ in }
    /// Saves the open note's pending edits before a command changes the library. False when the
    /// save failed and the person didn't choose Discard Changes, so the command must not run.
    var saveOpenNote: () -> Bool = { true }

    init(store: LibraryStore) {
        self.store = store
        super.init()
        sidebar.controller = self
        list.controller = self
    }

    /// The folder new notes go into: the selected folder, otherwise none.
    var folderForNewNotes: UUID? {
        if case .folder(let id) = section { return id }
        return nil
    }

    var isShowingRecentlyDeleted: Bool { section == .recentlyDeleted }

    func reload() {
        sidebar.reload()
        list.reload()
    }

    /// Marks which note is open, without telling the app (it already knows).
    func setOpenNote(_ id: UUID?) {
        openNoteID = id
        list.reload()
    }

    func select(section newSection: LibraryStore.Section) {
        guard newSection != section else { return }
        section = newSection
        list.reload()
    }

    func setSearch(_ text: String) {
        search = text
        list.reload()
    }

    /// Called by the list when the person picks a row.
    func open(_ id: UUID?) {
        guard id != openNoteID else { return }
        onOpen(id)
    }

    /// Saves the open note, then runs a library change. Returns false when nothing was changed:
    /// the open note couldn't be saved, or the change itself failed.
    @discardableResult
    func perform(_ body: () throws -> Void) -> Bool {
        guard saveOpenNote() else { return false }
        defer { reload() }
        do { try body(); return true } catch { onError(error); return false }
    }

    // MARK: Commands

    func delete(_ id: UUID) {
        guard perform({ try store.deleteNote(id) }) else { return }
        if id == openNoteID { onOpen(nil) }
    }

    func recover(_ id: UUID) {
        guard perform({ _ = try store.recoverNote(id) }) else { return }
        if id == openNoteID { onOpenNoteChanged() }
    }

    func deleteNow(_ id: UUID) {
        guard confirm("Delete this note now?", "It will be removed from this Mac right away. This can’t be undone.", action: "Delete Now") else { return }
        guard perform({ try store.deleteNoteNow(id) }) else { return }
        if id == openNoteID { onOpen(nil) }
    }

    func move(_ id: UUID, to folderID: UUID?) {
        guard perform({ _ = try store.moveNote(id, to: folderID) }) else { return }
        if id == openNoteID { onOpenNoteChanged() }
    }

    func putBack(_ source: LibrarySource) {
        // The open note's pending edit is saved first, so it can't overwrite the source put back.
        guard perform({ _ = try store.recoverSource(source.sourceID) }) else { return }
        if source.noteID == openNoteID { onOpenNoteChanged() }
    }

    func deleteSourceNow(_ source: LibrarySource) {
        guard confirm("Delete this source now?", "The text is removed from this Mac right away. Its note is kept. This can’t be undone.", action: "Delete Now") else { return }
        perform { try store.purgeSource(source.sourceID) }
    }

    func emptyRecentlyDeleted() {
        guard confirm("Empty Recently Deleted?", "Notes and sources in Recently Deleted are removed from this Mac right away. This can’t be undone.", action: "Empty") else { return }
        let openWasDeleted = openNoteID.flatMap { try? store.note($0) }?.deletedAt != nil
        guard perform({ _ = try store.emptyRecentlyDeleted() }) else { return }
        if openWasDeleted { onOpen(nil) }
    }

    @objc func newFolder() {
        guard let name = askForName(title: "New Folder", message: "Name the folder.", initial: "", action: "Create") else { return }
        var created: LibraryFolder?
        perform { created = try store.createFolder(named: name) }
        if let created { sidebar.select(.folder(created.id)) }
    }

    func rename(_ folder: LibraryFolder) {
        guard let name = askForName(title: "Rename Folder", message: "Enter a new name for “\(folder.name)”.", initial: folder.name, action: "Rename") else { return }
        perform { try store.renameFolder(folder.id, to: name) }
    }

    func deleteFolder(_ folder: LibraryFolder) {
        let hasNotes = (try? store.folderHasNotes(folder.id)) ?? false
        var choice = LibraryStore.FolderDeletion.moveNotesToAllNotes
        let alert = NSAlert()
        alert.messageText = "Delete “\(folder.name)”?"
        if hasNotes {
            alert.informativeText = "Keep its notes in All Notes, or move them to Recently Deleted with the folder."
            alert.addButton(withTitle: "Keep Notes")
            alert.addButton(withTitle: "Delete Notes Too")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: choice = .moveNotesToAllNotes
            case .alertSecondButtonReturn: choice = .deleteNotesToo
            default: return
            }
        } else {
            alert.informativeText = "The folder is empty."
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        if section == .folder(folder.id) { section = .all }
        let openNote = openNoteID
        guard perform({ try store.deleteFolder(folder.id, notes: choice) }) else { return }
        if choice == .deleteNotesToo, let openNote, (try? store.note(openNote))?.deletedAt != nil { onOpen(nil) }
        else if openNote != nil { onOpenNoteChanged() }
    }

    private func confirm(_ title: String, _ message: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func askForName(title: String, message: String, initial: String, action: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        field.placeholderString = "Folder name"
        alert.accessoryView = field
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

// MARK: - Sidebar

final class SidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    enum Row: Equatable {
        case section(LibraryStore.Section, title: String, symbol: String)
        case header(String)
        case folder(LibraryFolder)

        var section: LibraryStore.Section? {
            switch self {
            case .section(let section, _, _): return section
            case .folder(let folder): return .folder(folder.id)
            case .header: return nil
            }
        }
    }

    weak var controller: LibraryController?
    let table = NSTableView()
    private(set) var rows: [Row] = []
    private var counts: [LibraryStore.Section: Int] = [:]
    private var reloading = false

    override func loadView() {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sidebar"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.rowHeight = 28
        table.dataSource = self; table.delegate = self
        table.backgroundColor = .clear
        table.registerForDraggedTypes([.noteFerryNote])
        table.setAccessibilityLabel("Library sections and folders")
        let menu = NSMenu(); menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        let view = NSVisualEffectView()
        view.material = .sidebar; view.blendingMode = .behindWindow
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // New Folder lives in the toolbar, over the sidebar.
        view.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if let button = view.subviews.compactMap({ $0 as? NSButton }).first { button.target = controller }
        reload()
    }

    func reload() {
        guard let controller else { return }
        let store = controller.store
        let folders = (try? store.folders()) ?? []
        rows = [.section(.all, title: "All Notes", symbol: "note.text"),
                .section(.readyToSummarize, title: "Ready to Summarize", symbol: "text.badge.star")]
        rows.append(.header("Folders"))
        rows += folders.map(Row.folder)
        rows.append(.section(.recentlyDeleted, title: "Recently Deleted", symbol: "trash"))
        counts = [:]
        for row in rows {
            guard let section = row.section else { continue }
            var count = (try? store.notes(in: section).count) ?? 0
            if section == .recentlyDeleted { count += (try? store.discardedSources().count) ?? 0 }
            counts[section] = count
        }
        reloading = true
        table.reloadData()
        if let index = rows.firstIndex(where: { $0.section == controller.section }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        reloading = false
    }

    func select(_ section: LibraryStore.Section) {
        guard let index = rows.firstIndex(where: { $0.section == section }) else { return }
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        controller?.select(section: section)
    }

    func count(for section: LibraryStore.Section) -> Int { counts[section] ?? 0 }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows[row].section != nil }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title):
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = .secondaryLabelColor
            return label
        case .section(let section, let title, let symbol):
            return cell(title: title, symbol: symbol, count: counts[section] ?? 0)
        case .folder(let folder):
            return cell(title: folder.name, symbol: "folder", count: counts[.folder(folder.id)] ?? 0)
        }
    }

    private func cell(title: String, symbol: String, count: Int) -> NSView {
        let cell = NSTableCellView()
        let image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        image.contentTintColor = .controlAccentColor
        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let badge = NSTextField(labelWithString: count > 0 ? count.formatted() : "")
        badge.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        badge.textColor = .secondaryLabelColor
        badge.setContentHuggingPriority(.required, for: .horizontal)
        let stack = NSStackView(views: [image, label, badge])
        stack.spacing = 6; stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        cell.textField = label; cell.imageView = image
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 18)
        ])
        cell.setAccessibilityLabel(count > 0 ? "\(title), \(count)" : title)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading, table.selectedRow >= 0, let section = rows[table.selectedRow].section else { return }
        controller?.select(section: section)
    }

    // Dropping a note on a folder moves it there; on All Notes it leaves its folder.
    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard dropOperation == .on, rows.indices.contains(row), droppedNoteID(info) != nil else { return [] }
        switch rows[row] {
        case .folder, .section(.all, _, _): return .move
        default: return []
        }
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        guard let id = droppedNoteID(info), rows.indices.contains(row) else { return false }
        switch rows[row] {
        case .folder(let folder): controller?.move(id, to: folder.id)
        case .section(.all, _, _): controller?.move(id, to: nil)
        default: return false
        }
        return true
    }

    private func droppedNoteID(_ info: NSDraggingInfo) -> UUID? {
        info.draggingPasteboard.string(forType: .noteFerryNote).flatMap(UUID.init(uuidString:))
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard rows.indices.contains(row) else {
            menu.addItem(item("New Folder…") { [weak self] in self?.controller?.newFolder() })
            return
        }
        switch rows[row] {
        case .folder(let folder):
            menu.addItem(item("Rename Folder…") { [weak self] in self?.controller?.rename(folder) })
            menu.addItem(item("Delete Folder…") { [weak self] in self?.controller?.deleteFolder(folder) })
        case .section(.recentlyDeleted, _, _):
            let empty = item("Empty Recently Deleted…") { [weak self] in self?.controller?.emptyRecentlyDeleted() }
            empty.isEnabled = count(for: .recentlyDeleted) > 0
            menu.addItem(empty)
        default:
            menu.addItem(item("New Folder…") { [weak self] in self?.controller?.newFolder() })
        }
    }
}

// MARK: - Note list

final class NoteListTableView: NSTableView {
    var onDelete: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if let key = event.charactersIgnoringModifiers?.unicodeScalars.first,
           key == UnicodeScalar(NSDeleteCharacter) || key == UnicodeScalar(NSDeleteFunctionKey) {
            onDelete?()
            return
        }
        super.keyDown(with: event)
    }
}

final class NoteListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSSearchFieldDelegate {
    enum Row: Equatable {
        case note(LibraryNote, preview: String)
        case source(LibrarySource, noteTitle: String)

        var noteID: UUID {
            switch self {
            case .note(let note, _): return note.id
            case .source(let source, _): return source.noteID
            }
        }
    }

    weak var controller: LibraryController?
    let searchField = NSSearchField()
    let table = NoteListTableView()
    let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private(set) var rows: [Row] = []
    private var reloading = false

    override func loadView() {
        let view = NSView()
        searchField.placeholderString = "Search"
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.target = self; searchField.action = #selector(searchChanged)
        searchField.setAccessibilityLabel("Search notes")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("notes"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 52
        table.usesAutomaticRowHeights = false
        table.dataSource = self; table.delegate = self
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setAccessibilityLabel("Notes")
        table.onDelete = { [weak self] in self?.deleteSelected() }
        let menu = NSMenu(); menu.delegate = self
        table.menu = menu
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.documentView = table
        scroll.drawsBackground = false
        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 13)
        // The search field sits in the window's toolbar, over this column.
        for subview in [scroll, emptyLabel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            emptyLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20)
        ])
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        reload()
    }

    @objc func searchChanged() { controller?.setSearch(searchField.stringValue) }

    func reload() {
        guard let controller else { return }
        let store = controller.store
        let notes = (try? store.notes(in: controller.section, matching: controller.search, includeSource: true)) ?? []
        rows = notes.map { .note($0, preview: Self.preview(for: $0, store: store)) }
        if controller.section == .recentlyDeleted {
            let query = controller.search.trimmingCharacters(in: .whitespacesAndNewlines)
            let sources = ((try? store.discardedSources()) ?? []).filter { query.isEmpty || ($0.text ?? "").localizedCaseInsensitiveContains(query) }
            rows += sources.map { source in
                let title = (try? store.note(source.noteID)).map(\.listTitle) ?? "Note"
                return .source(source, noteTitle: title)
            }
        }
        reloading = true
        table.reloadData()
        if let open = controller.openNoteID, let index = rows.firstIndex(where: {
            if case .note(let note, _) = $0 { return note.id == open }
            return false
        }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        reloading = false
        emptyLabel.isHidden = !rows.isEmpty
        if !controller.search.trimmingCharacters(in: .whitespaces).isEmpty {
            emptyLabel.stringValue = "No notes match “\(controller.search)”."
        } else {
            switch controller.section {
            case .all: emptyLabel.stringValue = "No notes yet. Paste text to start one."
            case .readyToSummarize: emptyLabel.stringValue = "Notes with text waiting for a summary appear here."
            case .folder: emptyLabel.stringValue = "This folder is empty. Drag notes here or press ⌘N."
            case .recentlyDeleted: emptyLabel.stringValue = "Deleted notes and sources stay here for 30 days."
            }
        }
    }

    /// A short line under the title: the body's first text after its heading, or the source's
    /// first line for a note that hasn't been summarized.
    static func preview(for note: LibraryNote, store: LibraryStore) -> String {
        let text: String
        if note.bodyMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = (try? store.source(for: note.id))?.text ?? ""
        } else {
            text = note.bodyMarkdown
        }
        var lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !note.bodyMarkdown.isEmpty, let first = lines.first, first.hasPrefix("#") { lines.removeFirst() }
        guard let line = lines.first else { return note.hasSource ? "" : "No text" }
        let stripped = line.replacingOccurrences(of: "^(#+|[-*+]|\\d+[.)]|>)\\s+", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\\\([\\\\`*_{}\\[\\]()#+\\-.!|<>~&])", with: "$1", options: .regularExpression)
        return String(stripped.prefix(140))
    }

    static func dateText(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .numeric, time: .omitted)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let title: String, subtitle: String
        switch rows[row] {
        case .note(let note, let preview):
            title = note.listTitle
            let date = Self.dateText(note.date)
            subtitle = preview.isEmpty ? date : "\(date)  \(preview)"
        case .source(let source, let noteTitle):
            title = "Source: \(noteTitle)"
            let preview = (source.text ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            subtitle = "\(Self.dateText(source.discardedAt ?? source.createdAt))  \(preview)"
        }
        let cell = NSTableCellView()
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        var running = false
        if case .note(let note, _) = rows[row], note.deletedAt == nil, controller?.runningNoteID() == note.id { running = true }
        let detail = NSTextField(labelWithString: running ? "Summarizing…" : subtitle)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        for label in [titleLabel, detail] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        var detailRow: NSView = detail
        if running {
            // A small gray spinner, with room in the row so it isn't clipped.
            let spinner = NSProgressIndicator()
            spinner.style = .spinning; spinner.controlSize = .small; spinner.isIndeterminate = true
            spinner.widthAnchor.constraint(equalToConstant: 12).isActive = true
            spinner.heightAnchor.constraint(equalToConstant: 12).isActive = true
            spinner.startAnimation(nil)
            spinner.setAccessibilityLabel("Summarizing")
            let row = NSStackView(views: [spinner, detail])
            row.spacing = 5; row.alignment = .centerY
            detailRow = row
        }
        let stack = NSStackView(views: [titleLabel, detailRow])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        cell.textField = titleLabel
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        cell.setAccessibilityLabel(running ? "\(title), summarizing" : "\(title), \(subtitle)")
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        reloading || (controller?.canSwitchNotes() ?? false)
    }

    func selectionShouldChange(in tableView: NSTableView) -> Bool {
        reloading || (controller?.canSwitchNotes() ?? false)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading, table.selectedRow >= 0, rows.indices.contains(table.selectedRow) else { return }
        switch rows[table.selectedRow] {
        case .note(let note, _): controller?.open(note.id)
        case .source: break
        }
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard case .note(let note, _) = rows[row], note.deletedAt == nil else { return nil }
        let item = NSPasteboardItem()
        item.setString(note.id.uuidString, forType: .noteFerryNote)
        return item
    }

    /// Swipe left on a note to delete it, as in Mail and Notes.
    func tableView(_ tableView: NSTableView, rowActionsForRow row: Int, edge: NSTableView.RowActionEdge) -> [NSTableViewRowAction] {
        guard edge == .trailing, let controller, rows.indices.contains(row) else { return [] }
        let title: String, run: () -> Void
        switch rows[row] {
        case .note(let note, _) where note.deletedAt == nil: title = "Delete"; run = { controller.delete(note.id) }
        case .note(let note, _): title = "Delete Now"; run = { controller.deleteNow(note.id) }
        case .source(let source, _): title = "Delete Now"; run = { controller.deleteSourceNow(source) }
        }
        let action = NSTableViewRowAction(style: .destructive, title: title) { _, _ in run() }
        return [action]
    }

    func deleteSelected() {
        guard let controller, table.selectedRow >= 0, rows.indices.contains(table.selectedRow) else { return }
        switch rows[table.selectedRow] {
        case .note(let note, _):
            if note.deletedAt == nil { controller.delete(note.id) } else { controller.deleteNow(note.id) }
        case .source(let source, _): controller.deleteSourceNow(source)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let index = table.clickedRow
        guard let controller, rows.indices.contains(index) else { return }
        switch rows[index] {
        case .note(let note, _) where note.deletedAt != nil:
            menu.addItem(item("Recover") { controller.recover(note.id) })
            menu.addItem(item("Delete Now…") { controller.deleteNow(note.id) })
        case .note(let note, _):
            let move = NSMenuItem(title: "Move to", action: nil, keyEquivalent: "")
            let folders = NSMenu()
            let allNotes = item("All Notes") { controller.move(note.id, to: nil) }
            allNotes.state = note.folderID == nil ? .on : .off
            folders.addItem(allNotes)
            let available = (try? controller.store.folders()) ?? []
            if !available.isEmpty { folders.addItem(.separator()) }
            for folder in available {
                let entry = item(folder.name) { controller.move(note.id, to: folder.id) }
                entry.state = note.folderID == folder.id ? .on : .off
                folders.addItem(entry)
            }
            move.submenu = folders
            menu.addItem(move)
            menu.addItem(.separator())
            menu.addItem(item("Delete") { controller.delete(note.id) })
        case .source(let source, _):
            menu.addItem(item("Put Back in Note") { controller.putBack(source) })
            menu.addItem(item("Delete Now…") { controller.deleteSourceNow(source) })
        }
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }
    @objc private func run() { handler() }
}

private func item(_ title: String, _ handler: @escaping () -> Void) -> NSMenuItem { ClosureMenuItem(title, handler: handler) }

// MARK: - Window columns

/// Sidebar, list and note. With history off the first two columns are removed, so the window
/// is the single note view of 2.1.
final class LibrarySplitViewController: NSSplitViewController {
    let noteController: NSViewController
    private(set) var sidebarItem: NSSplitViewItem?
    private(set) var listItem: NSSplitViewItem?
    private let noteItem: NSSplitViewItem
    /// Details for the open note, on the right. Shown with the library only.
    var inspectorController: NSViewController?
    private(set) var inspectorItem: NSSplitViewItem?
    static let inspectorShownKey = "noteInspectorShown"

    init(noteView: NSView) {
        noteController = NSViewController()
        noteController.view = noteView
        noteItem = NSSplitViewItem(viewController: noteController)
        noteItem.minimumThickness = 460
        noteItem.canCollapse = false
        super.init(nibName: nil, bundle: nil)
        addSplitViewItem(noteItem)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.autosaveName = "NoteFerryLibraryColumns"
    }

    var isShowingLibrary: Bool { sidebarItem != nil }

    func showLibrary(_ library: LibraryController?) {
        if let sidebarItem { removeSplitViewItem(sidebarItem); self.sidebarItem = nil }
        if let listItem { removeSplitViewItem(listItem); self.listItem = nil }
        if let inspectorItem { removeSplitViewItem(inspectorItem); self.inspectorItem = nil }
        guard let library else { return }
        let sidebar = NSSplitViewItem(sidebarWithViewController: library.sidebar)
        sidebar.minimumThickness = 200; sidebar.maximumThickness = 300
        sidebar.canCollapse = true
        let list = NSSplitViewItem(contentListWithViewController: library.list)
        list.minimumThickness = 220; list.maximumThickness = 420
        list.canCollapse = false
        insertSplitViewItem(sidebar, at: 0)
        insertSplitViewItem(list, at: 1)
        sidebarItem = sidebar; listItem = list
        if let inspectorController {
            let inspector = NSSplitViewItem(inspectorWithViewController: inspectorController)
            inspector.minimumThickness = 240; inspector.maximumThickness = 320
            inspector.preferredThicknessFraction = 0.2
            inspector.canCollapse = true
            // On a narrow window the inspector gives way first, before the note list.
            inspector.canCollapseFromWindowResize = true
            list.canCollapseFromWindowResize = false
            inspector.isCollapsed = !UserDefaults.standard.bool(forKey: Self.inspectorShownKey)
            addSplitViewItem(inspector)
            inspectorItem = inspector
        }
    }

    var isInspectorShown: Bool { inspectorItem.map { !$0.isCollapsed } ?? false }

    /// Stays open or closed across notes and launches.
    func setInspectorShown(_ shown: Bool) {
        guard let inspectorItem else { return }
        inspectorItem.isCollapsed = !shown
        UserDefaults.standard.set(shown, forKey: Self.inspectorShownKey)
    }
}
