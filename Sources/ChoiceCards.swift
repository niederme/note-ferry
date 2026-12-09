import AppKit

/// A suggested answer shown as a card. One card in a group is chosen at a time; clicking the
/// chosen card again leaves the question unanswered. VoiceOver reads the group as radio
/// buttons. Neutral colors only, so a chosen card never reads as a default button.
class ChoiceCardButton: NSButton {
    static let minimumHeight: CGFloat = 36
    static let spacing: CGFloat = 8
    static let padding: CGFloat = 12

    override class var cellClass: AnyClass? { get { ChoiceCardCell.self } set {} }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureCard()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configureCard() {
        setButtonType(.pushOnPushOff)
        isBordered = false
        font = .systemFont(ofSize: 14)
        alignment = .left
        cell?.wraps = true
        cell?.isScrollable = false
        cell?.lineBreakMode = .byWordWrapping
        state = .off
        setAccessibilityRole(.radioButton)
    }

    override var state: NSControl.StateValue { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let chosen = state == .on
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        (chosen ? NSColor.labelColor.withAlphaComponent(0.12) : NSColor.controlBackgroundColor).setFill()
        path.fill()
        (chosen ? NSColor.labelColor.withAlphaComponent(0.6) : NSColor.separatorColor).setStroke()
        path.lineWidth = chosen ? 1.5 : 1
        path.stroke()
        super.draw(dirtyRect)
        if window?.firstResponder === self && window?.isKeyWindow == true {
            NSGraphicsContext.saveGraphicsState()
            NSFocusRingPlacement.only.set()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// The card's height for its title at a width, so long answers wrap instead of clipping.
    static func height(for title: String, font: NSFont, width: CGFloat) -> CGFloat {
        let text = NSAttributedString(string: title, attributes: [.font: font])
        let bounds = text.boundingRect(with: NSSize(width: max(40, width - padding * 2), height: .greatestFiniteMagnitude),
                                       options: [.usesLineFragmentOrigin, .usesFontLeading])
        return max(minimumHeight, ceil(bounds.height) + 16)
    }

    override func accessibilityValue() -> Any? { state == .on ? 1 : 0 }
}

final class ChoiceCardCell: NSButtonCell {
    /// Card titles always wrap; long suggested answers grow the card instead of clipping.
    override var wraps: Bool { get { true } set {} }
    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        let inset = frame.insetBy(dx: ChoiceCardButton.padding, dy: 0)
        let text = NSMutableAttributedString(attributedString: title)
        let range = NSRange(location: 0, length: text.length)
        text.addAttribute(.foregroundColor, value: isEnabled ? NSColor.labelColor : NSColor.disabledControlTextColor, range: range)
        let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .left; paragraph.lineBreakMode = .byWordWrapping
        text.addAttribute(.paragraphStyle, value: paragraph, range: range)
        let size = text.boundingRect(with: NSSize(width: inset.width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        let rect = NSRect(x: inset.minX, y: inset.midY - ceil(size.height) / 2, width: inset.width, height: ceil(size.height))
        text.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        return rect
    }
}

/// A vertical group of choice cards, read by VoiceOver as a radio group.
final class ChoiceCardGroup: NSStackView {
    private(set) var cards: [ChoiceCardButton] = []
    private var heights: [NSLayoutConstraint] = []
    /// The chosen card's index, or nil. Set by clicks, which call `onChange` with the old value.
    private(set) var selection: Int?
    var onChange: ((_ old: Int?, _ new: Int?) -> Void)?

    init(titles: [String], label: String) {
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = ChoiceCardButton.spacing
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(label)
        for title in titles {
            let card = ChoiceCardButton(title: title, target: nil, action: nil)
            card.target = self; card.action = #selector(cardClicked(_:))
            addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            let height = card.heightAnchor.constraint(equalToConstant: ChoiceCardButton.minimumHeight)
            height.isActive = true
            cards.append(card); heights.append(height)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func select(_ index: Int?) {
        selection = index.flatMap { cards.indices.contains($0) ? $0 : nil }
        for (i, card) in cards.enumerated() { card.state = i == selection ? .on : .off }
    }

    @objc private func cardClicked(_ sender: ChoiceCardButton) {
        guard let index = cards.firstIndex(where: { $0 === sender }) else { return }
        let old = selection
        select(old == index ? nil : index)
        onChange?(old, selection)
    }

    var isEnabled: Bool {
        get { cards.first?.isEnabled ?? false }
        set { cards.forEach { $0.isEnabled = newValue } }
    }

    override func layout() {
        super.layout()
        for (card, height) in zip(cards, heights) {
            let wanted = ChoiceCardButton.height(for: card.title, font: card.font ?? .systemFont(ofSize: 14), width: bounds.width)
            if abs(height.constant - wanted) > 0.5 { height.constant = wanted }
        }
    }
}
