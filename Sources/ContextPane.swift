import AppKit

/// What the context box saves: the note's own context, apart from its source.
struct ContextDraft {
    var noteID: UUID
    var text: String
}

/// The Context view (history on): the interview's questions and answers first, since that's
/// what the app asked, then the person's own context for the note in an editable box. The
/// whole view scrolls as one page; the box grows with its text up to half the pane, then
/// scrolls inside.
final class ContextPane: NSView, NSTextViewDelegate {
    static let placeholder = "Anything the summary should know: who was there, what matters, names to spell right…"

    let scrollView = EditorScrollView()
    private let stack = NSStackView()
    let interviewRecord = NSTextField(wrappingLabelWithString: "")
    private let divider = NSBox()
    let contextLabel = NSTextField(labelWithString: "Your context")
    let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private let labelRow = NSStackView()
    let box = EditorScrollView()
    let textView = TranscriptTextView(usingTextLayoutManager: false)
    private var boxHeight: NSLayoutConstraint!
    /// Called after each change to the context, by typing, Clear or undo.
    var onChange: ((String) -> Void)?
    private var loading = false

    static let minimumBoxHeight: CGFloat = 112

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsEditingBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)

        interviewRecord.isSelectable = true
        interviewRecord.setAccessibilityLabel("Interview questions and answers")
        divider.boxType = .separator
        contextLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        contextLabel.textColor = .secondaryLabelColor
        clearButton.isBordered = false
        clearButton.font = .systemFont(ofSize: 13)
        clearButton.contentTintColor = .linkColor
        clearButton.target = self; clearButton.action = #selector(clearContext)
        clearButton.setAccessibilityLabel("Clear your context")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        labelRow.orientation = .horizontal; labelRow.alignment = .firstBaseline
        for view in [contextLabel, spacer, clearButton] { labelRow.addArrangedSubview(view) }

        textView.isRichText = false; textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 15)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isVerticallyResizable = true; textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.placeholder = Self.placeholder
        textView.setAccessibilityLabel("Your context for this note")
        textView.delegate = self
        box.documentView = textView
        box.translatesAutoresizingMaskIntoConstraints = false

        for view in [interviewRecord, divider, labelRow, box] { stack.addArrangedSubview(view) }
        stack.setCustomSpacing(40, after: interviewRecord)
        stack.setCustomSpacing(32, after: divider)
        stack.setCustomSpacing(10, after: labelRow)

        boxHeight = box.heightAnchor.constraint(equalToConstant: Self.minimumBoxHeight)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 25),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -25),
            boxHeight,
        ])
        for view in [interviewRecord, divider, labelRow, box] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        setAccessibilityLabel("Context")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows a note's Context. With no interview, the context box is all there is.
    func show(record: NSAttributedString?, context: String, editable: Bool) {
        loading = true
        interviewRecord.attributedStringValue = record ?? NSAttributedString()
        interviewRecord.isHidden = record == nil
        divider.isHidden = record == nil
        textView.string = context
        textView.undoManager?.removeAllActions()
        textView.isEditable = editable
        loading = false
        refreshControls()
        scrollView.contentView.scroll(to: .zero)
    }

    var isEditable: Bool {
        get { textView.isEditable }
        set { textView.isEditable = newValue; refreshControls() }
    }

    /// Clear goes through the text system, so ⌘Z brings the text back.
    @objc func clearContext() {
        let all = NSRange(location: 0, length: (textView.string as NSString).length)
        guard all.length > 0, textView.isEditable else { return }
        window?.makeFirstResponder(textView)
        textView.insertText("", replacementRange: all)
        textView.undoManager?.setActionName("Clear Context")
    }

    func textDidChange(_ notification: Notification) {
        refreshControls()
        guard !loading else { return }
        onChange?(textView.string)
    }

    private func refreshControls() {
        clearButton.isHidden = textView.string.isEmpty || !textView.isEditable
        updateBoxHeight()
    }

    override func layout() {
        super.layout()
        updateBoxHeight()
    }

    /// From about four lines to half the pane; past that the box scrolls inside.
    private func updateBoxHeight() {
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return }
        layout.ensureLayout(for: container)
        let content = layout.usedRect(for: container).height + textView.textContainerInset.height * 2
        let limit = max(Self.minimumBoxHeight, bounds.height / 2)
        let height = min(max(content, Self.minimumBoxHeight), limit)
        if abs(boxHeight.constant - height) > 0.5 { boxHeight.constant = height }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
