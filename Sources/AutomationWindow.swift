import AppKit

/// Settings, Automation (S33 to S35): the switch, the helper's path, pairing, and what each
/// paired app may do.
final class AutomationWindow: NSObject, NSWindowDelegate {
    let settings: AutomationSettings
    private let folders: () -> [LibraryFolder]
    private var window: NSWindow?
    private let body = NSStackView()
    private let enableToggle = NSButton(checkboxWithTitle: "Allow other apps to use Note Ferry", target: nil, action: nil)
    private let pairButton = NSButton(title: "Pair an App…", target: nil, action: nil)
    private let copyConfigButton = NSButton(title: "Copy MCP Config", target: nil, action: nil)
    private let pairingLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let clientPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let clientDetail = NSTextField(wrappingLabelWithString: "")
    private let removeButton = NSButton(title: "Remove…", target: nil, action: nil)
    private let permissions = NSStackView()
    private var selectedClientID: UUID?
    private var expiryTimer: Timer?

    init(settings: AutomationSettings, folders: @escaping () -> [LibraryFolder]) {
        self.settings = settings
        self.folders = folders
        super.init()
    }

    /// The helper agents launch, inside this app.
    static var helperPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/note-ferry-mcp").path
    }

    func show() {
        if window == nil { makeWindow() }
        refresh()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showStatus(_ message: String) { statusLabel.stringValue = message; statusLabel.isHidden = message.isEmpty }

    private func label(_ text: String, secondary: Bool = false, bold: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = bold ? .systemFont(ofSize: 13, weight: .semibold) : .systemFont(ofSize: 13)
        field.textColor = secondary ? .secondaryLabelColor : .labelColor
        return field
    }

    private func add(_ view: NSView, to stack: NSStackView? = nil) {
        let stack = stack ?? body
        stack.addArrangedSubview(view)
        if view is NSTextField || view is NSBox || view is NSStackView { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    }

    private func makeWindow() {
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "Automation"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.minSize = NSSize(width: 480, height: 420)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        panel.contentView!.addSubview(scroll)
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 10
        body.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(body)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: panel.contentView!.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            body.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            body.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            body.topAnchor.constraint(equalTo: document.topAnchor, constant: 20),
            body.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -20),
        ])

        enableToggle.target = self; enableToggle.action = #selector(toggleEnabled)
        add(enableToggle)
        add(label("Lets agents such as Claude and Codex work with your notes through Note Ferry’s MCP server. Each app pairs once, and you choose what it may do.", secondary: true))

        add(label("MCP server", bold: true))
        let path = label(Self.helperPath, secondary: true)
        path.isSelectable = true
        path.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        add(path)
        let copyPath = NSButton(title: "Copy Path", target: self, action: #selector(copyPath))
        pairButton.target = self; pairButton.action = #selector(pair)
        copyConfigButton.target = self; copyConfigButton.action = #selector(copyConfig)
        let buttons = NSStackView(views: [copyPath, pairButton, copyConfigButton])
        buttons.spacing = 8
        body.addArrangedSubview(buttons)
        add(pairingLabel)
        statusLabel.textColor = .systemRed
        add(statusLabel)

        let separator = NSBox(); separator.boxType = .separator
        add(separator)
        add(label("Paired apps", bold: true))
        clientPicker.target = self; clientPicker.action = #selector(clientChosen)
        clientPicker.setAccessibilityLabel("Paired app")
        removeButton.target = self; removeButton.action = #selector(removeClient)
        let row = NSStackView(views: [clientPicker, removeButton])
        row.spacing = 8
        body.addArrangedSubview(row)
        add(clientDetail)
        permissions.orientation = .vertical; permissions.alignment = .leading; permissions.spacing = 6
        add(permissions)
        window = panel
    }

    func refresh() {
        guard window != nil else { return }
        enableToggle.state = settings.isEnabled ? .on : .off
        pairButton.isEnabled = settings.isEnabled
        refreshPairing()
        let clients = settings.clients
        if selectedClientID.flatMap(settings.client) == nil { selectedClientID = clients.first?.id }
        clientPicker.removeAllItems()
        for client in clients {
            clientPicker.addItem(withTitle: client.reportedName)
            clientPicker.lastItem?.representedObject = client.id
        }
        if clients.isEmpty { clientPicker.addItem(withTitle: "No apps paired yet") }
        clientPicker.isEnabled = !clients.isEmpty
        removeButton.isEnabled = !clients.isEmpty
        if let index = clients.firstIndex(where: { $0.id == selectedClientID }) { clientPicker.selectItem(at: index) }
        refreshPermissions()
    }

    private func refreshPairing() {
        let now = Date()
        copyConfigButton.isHidden = true
        if settings.pairing.isLocked(now: now) {
            pairingLabel.stringValue = "Pairing is locked for 15 minutes after five wrong codes."
        } else if let code = settings.pairing.code, let expires = settings.pairing.expiresAt, expires > now {
            pairingLabel.stringValue = "Pairing code: \(code)\nIt works once, until \(expires.formatted(date: .omitted, time: .shortened)). Copy MCP Config puts the server and this code in a config you can paste into the app, or set NOTE_FERRY_PAIRING_CODE in its MCP settings yourself."
            copyConfigButton.isHidden = false
        } else {
            pairingLabel.stringValue = settings.isEnabled ? "To connect an app, choose Pair an App." : "Turn on automation to pair an app."
        }
    }

    private func refreshPermissions() {
        permissions.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let id = selectedClientID, let client = settings.client(id) else { clientDetail.stringValue = ""; return }
        clientDetail.stringValue = "Approved \(client.approvedAt.formatted(date: .abbreviated, time: .omitted)). The name is what the app reported, so Note Ferry can’t confirm it."
        let grid = NSGridView()
        grid.rowSpacing = 6; grid.columnSpacing = 12
        for capability in AutomationCapability.allCases {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            for level in AutomationLevel.allCases {
                popup.addItem(withTitle: level.title)
                popup.lastItem?.representedObject = level.rawValue
            }
            popup.selectItem(at: AutomationLevel.allCases.firstIndex(of: client.level(capability)) ?? 0)
            popup.identifier = NSUserInterfaceItemIdentifier(capability.rawValue)
            popup.target = self; popup.action = #selector(levelChosen(_:))
            popup.setAccessibilityLabel(capability.title)
            grid.addRow(with: [NSTextField(labelWithString: capability.title), popup])
        }
        permissions.addArrangedSubview(grid)
        permissions.addArrangedSubview(label("Exports to Apple Notes always ask, even when allowed. There is no way for an app to delete a note.", secondary: true))

        let folderPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        folderPopup.addItems(withTitles: ["All folders", "Only chosen folders"])
        folderPopup.selectItem(at: client.folderIDs == nil ? 0 : 1)
        folderPopup.target = self; folderPopup.action = #selector(folderScopeChosen(_:))
        folderPopup.setAccessibilityLabel("Folders this app may use")
        let folderRow = NSStackView(views: [NSTextField(labelWithString: "Folders"), folderPopup])
        folderRow.spacing = 12
        permissions.addArrangedSubview(folderRow)
        if let chosen = client.folderIDs {
            let all = folders()
            if all.isEmpty { permissions.addArrangedSubview(label("No folders yet. This app can’t see any notes until you choose folders for it.", secondary: true)) }
            for folder in all {
                let box = NSButton(checkboxWithTitle: folder.name, target: self, action: #selector(folderToggled(_:)))
                box.state = chosen.contains(folder.id) ? .on : .off
                box.identifier = NSUserInterfaceItemIdentifier(folder.id.uuidString)
                permissions.addArrangedSubview(box)
            }
            permissions.addArrangedSubview(label("Notes in no folder stay hidden from this app.", secondary: true))
        }
    }

    private func editClient(_ change: (inout AutomationClient) -> Void) {
        guard let id = selectedClientID, var client = settings.client(id) else { return }
        change(&client)
        settings.update(client)
    }

    @objc private func toggleEnabled() {
        settings.isEnabled = enableToggle.state == .on
        showStatus("")
    }

    @objc private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.helperPath, forType: .string)
    }

    @objc private func pair() {
        guard settings.pairing.start() != nil else { refresh(); return }
        expiryTimer?.invalidate()
        expiryTimer = Timer.scheduledTimer(withTimeInterval: AutomationPairing.lifetime + 1, repeats: false) { [weak self] _ in self?.refreshPairing() }
        refreshPairing()
    }

    @objc private func copyConfig() {
        guard let code = settings.pairing.code else { return }
        let config: [String: Any] = ["mcpServers": ["note-ferry": ["command": Self.helperPath, "env": ["NOTE_FERRY_PAIRING_CODE": code]]]]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
    }

    @objc private func clientChosen() {
        selectedClientID = clientPicker.selectedItem?.representedObject as? UUID
        refreshPermissions()
    }

    @objc private func removeClient() {
        guard let id = selectedClientID, let client = settings.client(id), let window else { return }
        let alert = NSAlert()
        alert.messageText = "Remove “\(client.reportedName)”?"
        alert.informativeText = "It stops working with Note Ferry at once. To use it again, pair it with a new code."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.settings.remove(id)
        }
    }

    @objc private func levelChosen(_ sender: NSPopUpButton) {
        guard let capability = sender.identifier.flatMap({ AutomationCapability(rawValue: $0.rawValue) }),
              let level = (sender.selectedItem?.representedObject as? String).flatMap(AutomationLevel.init) else { return }
        editClient { $0.setLevel(level, for: capability) }
    }

    @objc private func folderScopeChosen(_ sender: NSPopUpButton) {
        editClient { $0.folderIDs = sender.indexOfSelectedItem == 0 ? nil : ($0.folderIDs ?? []) }
    }

    @objc private func folderToggled(_ sender: NSButton) {
        guard let id = sender.identifier.flatMap({ UUID(uuidString: $0.rawValue) }) else { return }
        editClient { client in
            var chosen = Set(client.folderIDs ?? [])
            if sender.state == .on { chosen.insert(id) } else { chosen.remove(id) }
            client.folderIDs = Array(chosen)
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
