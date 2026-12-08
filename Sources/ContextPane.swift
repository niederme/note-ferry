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
    let answers = InterviewAnswersView()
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

        for view in [answers, divider, labelRow, box] { stack.addArrangedSubview(view) }
        stack.setCustomSpacing(40, after: answers)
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
        for view in [answers, divider, labelRow, box] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        setAccessibilityLabel("Context")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows a note's Context. With no interview, the context box is all there is.
    func show(interview: InterviewProgress?, context: String, editable: Bool) {
        loading = true
        answers.show(interview, editable: editable)
        answers.isHidden = interview == nil
        divider.isHidden = interview == nil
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

/// A one-line answer field with an in-field clear button (ⓧ) while it has text. Clearing
/// can be undone.
final class AnswerField: NSView, NSTextFieldDelegate {
    let field = NSTextField(string: "")
    let clearButton = NSButton()
    var onChange: ((String) -> Void)?

    init(label: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        field.translatesAutoresizingMaskIntoConstraints = false
        field.font = .systemFont(ofSize: 15)
        field.placeholderString = "Your answer"
        field.bezelStyle = .roundedBezel
        field.lineBreakMode = .byTruncatingTail
        field.delegate = self
        field.setAccessibilityLabel(label)
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear answer")
        clearButton.isBordered = false
        clearButton.contentTintColor = .tertiaryLabelColor
        clearButton.target = self; clearButton.action = #selector(clear)
        clearButton.setAccessibilityLabel("Clear answer")
        addSubview(field); addSubview(clearButton)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            field.leadingAnchor.constraint(equalTo: leadingAnchor),
            field.trailingAnchor.constraint(equalTo: trailingAnchor),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.heightAnchor.constraint(equalToConstant: 34),
            clearButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            clearButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            clearButton.widthAnchor.constraint(equalToConstant: 16),
            clearButton.heightAnchor.constraint(equalToConstant: 16),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var text: String {
        get { field.stringValue }
        set { field.stringValue = newValue; refresh() }
    }
    var isEditable: Bool {
        get { field.isEditable }
        set { field.isEditable = newValue; field.isSelectable = true; refresh() }
    }

    func controlTextDidChange(_ obj: Notification) {
        refresh()
        onChange?(field.stringValue)
    }

    private func refresh() { clearButton.isHidden = field.stringValue.isEmpty || !field.isEditable }

    /// Clears the answer. ⌘Z puts it back, and ⇧⌘Z clears it again.
    @objc func clear() { set("", actionName: "Clear Answer") }

    private func set(_ value: String, actionName: String) {
        let old = field.stringValue
        guard old != value else { return }
        window?.makeFirstResponder(nil)
        if let undo = window?.undoManager {
            undo.registerUndo(withTarget: self) { $0.set(old, actionName: actionName) }
            undo.setActionName(actionName)
        }
        text = value
        onChange?(value)
    }
}

/// The interview in Context: each question with its answer, editable. Suggested answers are
/// cards; Other… and questions without suggestions take typed text.
final class InterviewAnswersView: NSStackView {
    private(set) var progress: InterviewProgress?
    private(set) var groups: [ChoiceCardGroup?] = []
    private(set) var fields: [AnswerField] = []
    /// Called with the interview as changed by the person.
    var onChange: ((InterviewProgress) -> Void)?

    init() {
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 10
        setAccessibilityLabel("Interview questions and answers")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Each question as (question, current answer, chosen option).
    private var items: [(Clarification, String, Int?)] {
        guard let progress else { return [] }
        let done = progress.history.map { item -> (Clarification, String, Int?) in
            let options = item.question.options
            let chosen = options.firstIndex(of: item.answer) ?? (item.answer.isEmpty || options.isEmpty ? nil : options.count)
            return (item, item.answer, chosen)
        }
        let pending = progress.pending.enumerated().map { index, item -> (Clarification, String, Int?) in
            let draft = progress.drafts.indices.contains(index) ? progress.drafts[index] : ""
            let chosen = progress.selectedOptions.indices.contains(index) ? progress.selectedOptions[index] : nil
            return (item, draft, chosen)
        }
        return done + pending
    }

    func show(_ interview: InterviewProgress?, editable: Bool) {
        progress = interview
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        groups = []; fields = []
        for (number, (item, answer, chosen)) in items.enumerated() {
            let question = NSTextField(wrappingLabelWithString: "\(number + 1). \(item.question.question)")
            question.font = .systemFont(ofSize: 15, weight: .semibold)
            add(question)
            if !item.question.excerpt.isEmpty {
                let excerpt = NSTextField(wrappingLabelWithString: "“\(item.question.excerpt)”")
                excerpt.font = .systemFont(ofSize: 13); excerpt.textColor = .secondaryLabelColor
                add(excerpt)
            }
            let options = item.question.options
            let field = AnswerField(label: "Your answer to question \(number + 1): \(item.question.question)")
            field.text = options.isEmpty || chosen == options.count ? answer : ""
            field.isEditable = editable
            field.onChange = { [weak self] text in self?.typed(text, at: number) }
            if options.isEmpty {
                groups.append(nil)
            } else {
                let group = ChoiceCardGroup(titles: options + ["Other…"], label: "Suggested answers for question \(number + 1)")
                group.select(chosen)
                group.isEnabled = editable
                group.onChange = { [weak self] old, new in self?.chose(new, was: old, at: number) }
                add(group)
                groups.append(group)
                field.isHidden = chosen != options.count
            }
            add(field)
            fields.append(field)
            if let last = arrangedSubviews.last { setCustomSpacing(28, after: last) }
        }
    }

    private func add(_ view: NSView) {
        addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    private func typed(_ text: String, at index: Int) { update(index) }

    private func chose(_ new: Int?, was old: Int?, at index: Int) {
        let count = groups[index]?.cards.count ?? 0
        fields[index].isHidden = new != count - 1
        if new == count - 1 { window?.makeFirstResponder(fields[index].field) }
        update(index)
        // Choosing a card can be undone, and redone.
        if let undo = window?.undoManager {
            undo.registerUndo(withTarget: self) { view in
                view.groups[index]?.select(old)
                view.chose(old, was: new, at: index)
            }
            undo.setActionName("Change Answer")
        }
    }

    /// Writes one answer back into the interview from what the row shows: a submitted answer
    /// into its history, a pending one into its draft and chosen option.
    private func update(_ index: Int) {
        guard var progress else { return }
        let chosen = groups[index]?.selection
        let text = fields[index].text
        if index < progress.history.count {
            let options = progress.history[index].question.options
            let answer: String
            if options.isEmpty { answer = text }
            else if let chosen, chosen < options.count { answer = options[chosen] }
            else if chosen == nil { answer = "" }
            else { answer = text }
            progress.history[index].answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            let pendingIndex = index - progress.history.count
            while progress.drafts.count < progress.pending.count { progress.drafts.append("") }
            while progress.selectedOptions.count < progress.pending.count { progress.selectedOptions.append(nil) }
            progress.drafts[pendingIndex] = text
            progress.selectedOptions[pendingIndex] = chosen
        }
        self.progress = progress
        onChange?(progress)
    }
}
