import AppKit

/// "Keep your notes in Note Ferry?" Shown once after setup for new installs, and at first launch
/// after upgrading from 2.1. Nothing is preselected and nothing is saved until a choice is made.
final class HistoryChoiceWindow: NSObject, NSWindowDelegate {
    var onChoose: ((HistorySettings.Choice, _ keepSourceText: Bool) -> Void)?
    private(set) var window: NSWindow?
    let keepButton = NSButton(radioButtonWithTitle: "Keep my notes", target: nil, action: nil)
    let dontKeepButton = NSButton(radioButtonWithTitle: "Don’t keep notes", target: nil, action: nil)
    let keepSourceToggle = NSButton(checkboxWithTitle: "Keep source text", target: nil, action: nil)
    let continueButton = NSButton(title: "Continue", target: nil, action: nil)
    private let intro = NSTextField(wrappingLabelWithString: "")

    var choice: HistorySettings.Choice? {
        if keepButton.state == .on { return .keep }
        if dontKeepButton.state == .on { return .dontKeep }
        return nil
    }

    func show(upgrading: Bool) {
        if window == nil { makeWindow() }
        keepButton.state = .off; dontKeepButton.state = .off
        keepSourceToggle.state = .on
        intro.stringValue = upgrading
            ? "New in Note Ferry 3.0: a library of your notes, on this Mac. Nothing has been saved yet."
            : "Note Ferry can keep each note on this Mac, so you can find it, edit it and copy it again later."
        refresh()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() { window?.orderOut(nil) }

    private func makeWindow() {
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Note History"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let heading = NSTextField(labelWithString: "Keep your notes in Note Ferry?")
        heading.font = .systemFont(ofSize: 22, weight: .semibold)
        intro.font = .systemFont(ofSize: 13); intro.textColor = .secondaryLabelColor
        let keepDetail = detail("Notes save as you work, on this Mac only. Deleted notes stay in Recently Deleted for 30 days.")
        let dontKeepDetail = detail("Works like before: text leaves when you clear the window or quit.")
        let sourceDetail = detail("The transcript or text a note came from. When off, it moves to Recently Deleted after a summary and is removed after 30 days.")
        let footer = detail("You can change this anytime in Settings.")
        for button in [keepButton, dontKeepButton] { button.target = self; button.action = #selector(choiceChanged(_:)) }
        keepSourceToggle.target = self; keepSourceToggle.action = #selector(choiceChanged(_:))
        continueButton.bezelStyle = .rounded; continueButton.keyEquivalent = "\r"
        continueButton.target = self; continueButton.action = #selector(confirm)
        let sourceGroup = NSStackView(views: [keepSourceToggle, sourceDetail])
        sourceGroup.orientation = .vertical; sourceGroup.alignment = .leading; sourceGroup.spacing = 4
        sourceGroup.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        let keepGroup = indented(keepDetail), dontKeepGroup = indented(dontKeepDetail)
        let stack = NSStackView(views: [heading, intro, keepButton, keepGroup, sourceGroup, dontKeepButton, dontKeepGroup, footer])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        stack.setCustomSpacing(18, after: intro)
        stack.setCustomSpacing(12, after: keepGroup)
        stack.setCustomSpacing(16, after: sourceGroup)
        stack.setCustomSpacing(20, after: dontKeepGroup)
        stack.setCustomSpacing(4, after: heading)
        stack.translatesAutoresizingMaskIntoConstraints = false
        continueButton.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView!.addSubview(stack)
        panel.contentView!.addSubview(continueButton)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor, constant: 26),
            stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor, constant: 30),
            stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor, constant: -30),
            intro.widthAnchor.constraint(equalTo: stack.widthAnchor),
            keepDetail.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20),
            dontKeepDetail.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20),
            sourceDetail.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            continueButton.topAnchor.constraint(greaterThanOrEqualTo: stack.bottomAnchor, constant: 20),
            continueButton.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor, constant: -30),
            continueButton.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor, constant: -20)
        ])
        keepButton.setAccessibilityHelp(keepDetail.stringValue)
        dontKeepButton.setAccessibilityHelp(dontKeepDetail.stringValue)
        keepSourceToggle.setAccessibilityHelp(sourceDetail.stringValue)
        window = panel
    }

    private func indented(_ view: NSView) -> NSStackView {
        let group = NSStackView(views: [view])
        group.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        return group
    }

    private func detail(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 12); label.textColor = .secondaryLabelColor
        return label
    }

    private func refresh() {
        keepSourceToggle.isEnabled = keepButton.state == .on
        continueButton.isEnabled = choice != nil
        guard let window else { return }
        window.contentView!.layoutSubtreeIfNeeded()
        let height = window.contentView!.fittingSize.height
        if height > 0 { window.setContentSize(NSSize(width: 520, height: height)) }
    }

    @objc func choiceChanged(_ sender: NSButton) {
        // Radio buttons share an action, so AppKit keeps only one on.
        refresh()
    }

    @objc func confirm() {
        guard let choice else { return }
        let keepSource = keepSourceToggle.state == .on
        window?.orderOut(nil)
        onChoose?(choice, keepSource)
    }
}
