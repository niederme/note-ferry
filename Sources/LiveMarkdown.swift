import AppKit

// The live Markdown editor for a note's summary (S15), from spike 3 (spikes/3-editor/RESULTS.md).
// A TextKit 1 NSTextView whose text storage only ever holds the Markdown source. Styling lives in
// attributes, and syntax is hidden at glyph generation time (NSLayoutManagerDelegate), except on
// the source lines (paragraphs) touched by the selection. What the editor shows is never used for
// Copy or export: those render the Markdown through MarkdownFormatter.

extension NSAttributedString.Key {
    static let mdHidden = NSAttributedString.Key("NFMDHidden")   // syntax glyph is generated as .null
    static let mdPipe = NSAttributedString.Key("NFMDPipe")       // table pipe laid out as a tab
    static let mdState = NSAttributedString.Key("NFMDState")     // fence state after this paragraph
    static let mdBlock = NSAttributedString.Key("NFMDBlock")     // block decoration: code, divider, thead, trow, fence
    static let mdQuote = NSAttributedString.Key("NFMDQuote")     // quote depth (bars)
    static let mdMarker = NSAttributedString.Key("NFMDMarker")   // drawn list bullet or task box
    static let mdKind = NSAttributedString.Key("NFMDKind")       // paragraph kind, for tests
    static let mdSyntax = NSAttributedString.Key("NFMDSyntax")   // Markdown syntax, revealed or not; VoiceOver skips it ("sep": a table pipe read as a tab)
}

final class MDMarker: NSObject {
    enum Kind: Int { case bullet, task, taskDone }
    let kind: Kind, x: CGFloat, level: Int
    init(_ kind: Kind, x: CGFloat, level: Int) { self.kind = kind; self.x = x; self.level = level }
    override func isEqual(_ object: Any?) -> Bool {
        guard let o = object as? MDMarker else { return false }
        return o.kind == kind && o.x == x && o.level == level
    }
    override var hash: Int { kind.rawValue &* 31 &+ Int(x) &* 7 &+ level }
}

// MARK: - Line scanning helpers (UTF-16, so offsets map straight onto NSString ranges)

@inline(__always) private func isWS(_ c: UInt16) -> Bool { c == 32 || c == 9 }
@inline(__always) private func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
@inline(__always) private func isASCIIPunct(_ c: UInt16) -> Bool {
    (c >= 33 && c <= 47) || (c >= 58 && c <= 64) || (c >= 91 && c <= 96) || (c >= 123 && c <= 126)
}

struct ListPrefix {
    var indentEnd: Int      // end of leading whitespace
    var indentSpaces: Int
    var markerEnd: Int      // end of marker + following spaces (and task box + space)
    var ordered: Bool
    var number: Int
    var delimiter: UInt16   // '.' or ')' or bullet char
    var task: Bool
    var checked: Bool
}

enum MDScan {
    /// Leading block quote markers: returns (end offset, depth).
    static func quote(_ u: [UInt16]) -> (Int, Int) {
        var i = 0, depth = 0, end = 0
        while true {
            var j = i, sp = 0
            while j < u.count, u[j] == 32, sp < 3 { j += 1; sp += 1 }
            guard j < u.count, u[j] == 62 else { break }
            j += 1
            if j < u.count, u[j] == 32 { j += 1 }
            depth += 1; i = j; end = j
        }
        return (end, depth)
    }

    /// Opening fence at `from`: returns state code (> 0) or 0.
    static func fenceOpen(_ u: [UInt16], from: Int) -> Int {
        var i = from, sp = 0
        while i < u.count, u[i] == 32, sp < 3 { i += 1; sp += 1 }
        guard i < u.count, u[i] == 96 || u[i] == 126 else { return 0 }
        let ch = u[i]; var n = 0
        while i < u.count, u[i] == ch { i += 1; n += 1 }
        guard n >= 3 else { return 0 }
        if ch == 96 { while i < u.count { if u[i] == 96 { return 0 }; i += 1 } }
        return (n << 1 | (ch == 126 ? 1 : 0)) + 1
    }

    static func fenceCloses(_ u: [UInt16], from: Int, state: Int) -> Bool {
        let code = state - 1, n = code >> 1, ch: UInt16 = (code & 1) == 1 ? 126 : 96
        var i = from, sp = 0
        while i < u.count, u[i] == 32, sp < 3 { i += 1; sp += 1 }
        var m = 0
        while i < u.count, u[i] == ch { i += 1; m += 1 }
        guard m >= n else { return false }
        while i < u.count { if !isWS(u[i]) { return false }; i += 1 }
        return true
    }

    /// ATX heading: (level, end of "#... ").
    static func heading(_ u: [UInt16], from: Int) -> (Int, Int)? {
        var i = from, sp = 0
        while i < u.count, u[i] == 32, sp < 3 { i += 1; sp += 1 }
        var level = 0
        while i < u.count, u[i] == 35 { i += 1; level += 1 }
        guard level >= 1, level <= 6 else { return nil }
        if i == u.count { return (level, i) }
        guard isWS(u[i]) else { return nil }
        while i < u.count, isWS(u[i]) { i += 1 }
        return (level, i)
    }

    static func divider(_ u: [UInt16], from: Int) -> Bool {
        var ch: UInt16 = 0, n = 0
        for i in from..<u.count {
            let c = u[i]
            if isWS(c) { continue }
            guard c == 42 || c == 45 || c == 95 else { return false }
            if ch == 0 { ch = c } else if c != ch { return false }
            n += 1
        }
        return n >= 3
    }

    /// Setext underline (=== or ---): returns level.
    static func setext(_ u: [UInt16], from: Int) -> Int? {
        var i = from, sp = 0
        while i < u.count, u[i] == 32, sp < 3 { i += 1; sp += 1 }
        guard i < u.count, u[i] == 61 || u[i] == 45 else { return nil }
        let ch = u[i]
        while i < u.count, u[i] == ch { i += 1 }
        while i < u.count { if !isWS(u[i]) { return nil }; i += 1 }
        return ch == 61 ? 1 : 2
    }

    static func list(_ u: [UInt16], from: Int) -> ListPrefix? {
        var i = from, spaces = 0
        while i < u.count, isWS(u[i]) { spaces += u[i] == 9 ? 4 : 1; i += 1 }
        let indentEnd = i
        guard i < u.count else { return nil }
        var ordered = false, number = 0, delim: UInt16 = u[i]
        if u[i] == 45 || u[i] == 42 || u[i] == 43 {
            i += 1
        } else if isDigit(u[i]) {
            var digits = 0
            while i < u.count, isDigit(u[i]), digits < 9 { number = number * 10 + Int(u[i] - 48); i += 1; digits += 1 }
            guard i < u.count, u[i] == 46 || u[i] == 41 else { return nil }
            delim = u[i]; ordered = true; i += 1
        } else { return nil }
        // Marker must be followed by a space (or end the line, for an empty item being typed).
        if i < u.count {
            guard isWS(u[i]) else { return nil }
            while i < u.count, isWS(u[i]) { i += 1 }
        }
        var p = ListPrefix(indentEnd: indentEnd, indentSpaces: spaces, markerEnd: i, ordered: ordered, number: number, delimiter: delim, task: false, checked: false)
        if !ordered, i + 2 < u.count, u[i] == 91, u[i + 2] == 93, (u[i + 1] == 32 || u[i + 1] == 120 || u[i + 1] == 88),
           i + 3 == u.count || isWS(u[i + 3]) {
            p.task = true; p.checked = u[i + 1] != 32
            var j = i + 3
            while j < u.count, isWS(u[j]) { j += 1 }
            p.markerEnd = j
        }
        return p
    }

    static func hasPipe(_ u: [UInt16]) -> Bool {
        var escaped = false
        for c in u { if escaped { escaped = false; continue }; if c == 92 { escaped = true } else if c == 124 { return true } }
        return false
    }

    /// Unescaped pipe offsets.
    static func pipes(_ u: [UInt16]) -> [Int] {
        var r: [Int] = [], escaped = false
        for (i, c) in u.enumerated() { if escaped { escaped = false; continue }; if c == 92 { escaped = true } else if c == 124 { r.append(i) } }
        return r
    }

    /// Cell content ranges (trimmed) for a table row.
    static func cells(_ u: [UInt16]) -> [Range<Int>] {
        let p = pipes(u)
        var bounds: [Int] = []
        var first = 0
        while first < u.count, isWS(u[first]) { first += 1 }
        var last = u.count
        while last > first, isWS(u[last - 1]) { last -= 1 }
        let leading = p.first == first
        let trailing = p.last == last - 1 && last - 1 > first
        bounds.append(leading ? first : first - 1)
        for x in p where !(leading && x == first) && !(trailing && x == last - 1) { bounds.append(x) }
        bounds.append(trailing ? last - 1 : last)
        var result: [Range<Int>] = []
        for k in 0..<(bounds.count - 1) {
            var a = bounds[k] + 1, b = bounds[k + 1]
            while a < b, isWS(u[a]) { a += 1 }
            while b > a, isWS(u[b - 1]) { b -= 1 }
            result.append(a..<b)
        }
        return result
    }

    static func isDelimiterRow(_ u: [UInt16]) -> Bool {
        guard hasPipe(u) || true else { return false }
        var dashes = 0
        for c in u {
            switch c {
            case 45: dashes += 1
            case 124, 58, 32, 9: continue
            default: return false
            }
        }
        return dashes >= 1 && hasPipe(u)
    }
}

// MARK: - Styler

final class MarkdownStyler {
    let size: CGFloat = 14
    let quoteStep: CGFloat = 18
    let listStep: CGFloat = 22
    /// Union of paragraph ranges touched by the selection. Those paragraphs show their syntax.
    var revealed = NSRange(location: NSNotFound, length: 0)
    var paragraphsStyled = 0
    /// Where a budgeted restyle stopped early (the rest is continued asynchronously by the controller).
    var lastStop: Int?
    /// Character range touched by the last restyle call.
    var lastStyledRange = NSRange(location: 0, length: 0)
    /// Usable line width. Table tab stops must stay inside it: a tab stop past the container width
    /// sends the TextKit 1 typesetter into an endless wrap loop (found by spike 3).
    var availableWidth: CGFloat = 600

    private var fonts: [Int: NSFont] = [:]
    private var styles: [String: NSParagraphStyle] = [:]
    let syntaxColor = NSColor.tertiaryLabelColor
    let codeBackground = NSColor(calibratedWhite: 0.5, alpha: 0.14)

    private let linkRegex = try! NSRegularExpression(pattern: "!?\\[([^\\]\\x{01}]*)\\]\\(([^()\\s\\x{01}]*)\\)")
    private let boldRegex = try! NSRegularExpression(pattern: "(\\*\\*|__)(?=[^\\s\\x{01}])(.+?)(?<=[^\\s\\x{01}])\\1")
    private let strikeRegex = try! NSRegularExpression(pattern: "~~(?=[^\\s\\x{01}])(.+?)(?<=[^\\s\\x{01}])~~")
    private let starItalic = try! NSRegularExpression(pattern: "(?<![\\*\\w])\\*(?=[^\\s\\*\\x{01}])(.+?)(?<=[^\\s\\*\\x{01}])\\*(?![\\*\\w])")
    private let underItalic = try! NSRegularExpression(pattern: "(?<![_\\w])_(?=[^\\s_\\x{01}])(.+?)(?<=[^\\s_\\x{01}])_(?![_\\w])")

    func font(_ size: CGFloat, bold: Bool = false, italic: Bool = false, mono: Bool = false) -> NSFont {
        let key = Int(size * 10) << 3 | (bold ? 1 : 0) | (italic ? 2 : 0) | (mono ? 4 : 0)
        if let f = fonts[key] { return f }
        var f = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
                     : NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        if italic { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
        fonts[key] = f
        return f
    }

    func paragraphStyle(first: CGFloat = 0, head: CGFloat = 0, before: CGFloat = 0, maxLine: CGFloat = 0, tabs: [CGFloat]? = nil) -> NSParagraphStyle {
        let key = "\(first)|\(head)|\(before)|\(maxLine)|\(tabs ?? [])"
        if let s = styles[key] { return s }
        let p = NSMutableParagraphStyle()
        p.firstLineHeadIndent = max(0, first); p.headIndent = max(0, head)
        p.paragraphSpacingBefore = before; p.paragraphSpacing = 2
        if maxLine > 0 { p.maximumLineHeight = maxLine; p.minimumLineHeight = maxLine }
        if let tabs { p.tabStops = tabs.map { NSTextTab(textAlignment: .left, location: $0) }; p.defaultTabInterval = 24 }
        styles[key] = p
        return p
    }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: font(size), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraphStyle()]
    }

    private var widthCache: [String: CGFloat] = [:]
    private func width(_ s: String, _ f: NSFont) -> CGFloat {
        let key = "\(f.pointSize)|\(f.fontName)|" + s
        if let w = widthCache[key] { return w }
        let w = (s as NSString).size(withAttributes: [.font: f]).width
        if widthCache.count > 5000 { widthCache.removeAll() }
        widthCache[key] = w
        return w
    }

    // MARK: Restyle driver

    /// Restyles the paragraphs covering `range` (plus one neighbour each side when `expand`),
    /// then keeps going while the fence state at a paragraph end differs from what was stored,
    /// so opening or closing a code fence restyles to the next point where state re-converges.
    @discardableResult
    func restyle(_ ts: NSTextStorage, _ range: NSRange, expand: Bool = true, budget: Int = .max) -> Int {
        lastStop = nil
        let str = ts.mutableString
        let len = str.length
        guard len > 0 else { lastStyledRange = NSRange(location: 0, length: 0); return 0 }
        let a = min(range.location, len - 1)
        let b = min(max(NSMaxRange(range), a), len)
        // Two point lookups: paragraphRange(for:) over a long range scans all of it.
        var start = str.paragraphRange(for: NSRange(location: a, length: 0)).location
        var end = b > a ? NSMaxRange(str.paragraphRange(for: NSRange(location: b - 1, length: 0))) : NSMaxRange(str.paragraphRange(for: NSRange(location: a, length: 0)))
        if expand {
            if start > 0 { start = str.paragraphRange(for: NSRange(location: start - 1, length: 0)).location }
            if end < len { end = NSMaxRange(str.paragraphRange(for: NSRange(location: end, length: 0))) }
        }
        var state = start == 0 ? 0 : (ts.attribute(.mdState, at: start - 1, effectiveRange: nil) as? Int ?? 0)
        var loc = start, count = 0
        while loc < len {
            var ps = 0, pe = 0, ce = 0
            str.getParagraphStart(&ps, end: &pe, contentsEnd: &ce, for: NSRange(location: loc, length: 0))
            let old = ts.attribute(.mdState, at: ps, effectiveRange: nil) as? Int
            let (newState, next, n) = styleParagraph(ts, str, ps, pe, ce, state)
            count += n
            state = newState
            loc = next
            if loc >= end && old == newState { break }
            if count >= budget, loc < len { lastStop = loc; break }
        }
        paragraphsStyled += count
        lastStyledRange = NSRange(location: start, length: max(0, min(loc, len) - start))
        return count
    }

    func isRevealed(_ para: NSRange) -> Bool {
        guard revealed.location != NSNotFound else { return false }
        if NSIntersectionRange(para, revealed).length > 0 { return true }
        // Empty selection at the very end of a paragraph-less tail.
        return revealed.length == 0 && revealed.location >= para.location && revealed.location <= NSMaxRange(para)
    }

    private func line(_ str: NSMutableString, at loc: Int) -> (ps: Int, pe: Int, ce: Int, u: [UInt16])? {
        guard loc >= 0, loc < str.length else { return nil }
        var ps = 0, pe = 0, ce = 0
        str.getParagraphStart(&ps, end: &pe, contentsEnd: &ce, for: NSRange(location: loc, length: 0))
        return (ps, pe, ce, Array(str.substring(with: NSRange(location: ps, length: ce - ps)).utf16))
    }

    private func isPlainText(_ u: [UInt16]) -> Bool {
        guard u.contains(where: { !isWS($0) }) else { return false }
        let (q, _) = MDScan.quote(u)
        if q > 0 { return false }
        if MDScan.heading(u, from: 0) != nil || MDScan.list(u, from: 0) != nil || MDScan.fenceOpen(u, from: 0) != 0 { return false }
        if MDScan.divider(u, from: 0) || MDScan.setext(u, from: 0) != nil || MDScan.hasPipe(u) { return false }
        return true
    }

    // MARK: Paragraph styling

    /// Returns (state after, next location, paragraphs styled).
    private func styleParagraph(_ ts: NSTextStorage, _ str: NSMutableString, _ ps: Int, _ pe: Int, _ ce: Int, _ stateBefore: Int) -> (Int, Int, Int) {
        let para = NSRange(location: ps, length: pe - ps)
        let u = Array(str.substring(with: NSRange(location: ps, length: ce - ps)).utf16)
        let revealed = isRevealed(para)
        var attrs = baseAttributes
        func hide(_ a: Int, _ b: Int) {
            guard b > a else { return }
            let r = NSRange(location: ps + a, length: b - a)
            ts.addAttribute(.mdSyntax, value: true, range: r)
            if revealed { ts.addAttribute(.foregroundColor, value: syntaxColor, range: r) }
            else { ts.addAttribute(.mdHidden, value: true, range: r) }
        }
        func collapse(kind: String) {
            // A line that is pure syntax: hide it and shrink it to a hairline when not revealed.
            if !revealed {
                ts.addAttributes([.font: font(3), .paragraphStyle: paragraphStyle(maxLine: 4)], range: para)
            }
            hide(0, u.count)
        }

        // Inside a fenced code block.
        if stateBefore != 0 {
            let (q, depth) = MDScan.quote(u)
            attrs[.font] = font(size - 1, mono: true)
            attrs[.mdBlock] = "code"
            attrs[.mdKind] = "code"
            attrs[.paragraphStyle] = paragraphStyle(first: CGFloat(depth) * quoteStep + 8, head: CGFloat(depth) * quoteStep + 8)
            if depth > 0 { attrs[.mdQuote] = depth }
            if MDScan.fenceCloses(u, from: q, state: stateBefore) {
                attrs[.mdState] = 0; attrs[.mdKind] = "fence"
                ts.setAttributes(attrs, range: para)
                collapse(kind: "fence")
                return (0, pe, 1)
            }
            attrs[.mdState] = stateBefore
            ts.setAttributes(attrs, range: para)
            hide(0, q)
            return (stateBefore, pe, 1)
        }

        let (q, depth) = MDScan.quote(u)
        let quoteIndent = CGFloat(depth) * quoteStep
        if depth > 0 { attrs[.mdQuote] = depth }
        let quoteWidth = q > 0 ? width(String(utf16CodeUnits: Array(u[0..<q]), count: q), font(size)) : 0
        attrs[.paragraphStyle] = paragraphStyle(first: revealed ? quoteIndent - quoteWidth : quoteIndent, head: quoteIndent)
        attrs[.mdState] = 0

        // Opening fence.
        let open = MDScan.fenceOpen(u, from: q)
        if open != 0 {
            attrs[.mdState] = open; attrs[.mdBlock] = "code"; attrs[.mdKind] = "fence"
            attrs[.font] = font(size - 1, mono: true)
            ts.setAttributes(attrs, range: para)
            collapse(kind: "fence")
            return (open, pe, 1)
        }

        // Tables (top level only; MarkdownFormatter's quoted tables show as text here).
        if depth == 0, MDScan.hasPipe(u), let end = styleTable(ts, str, containing: ps) {
            return (0, end.next, end.rows)
        }

        // ATX heading.
        if let (level, hEnd) = MDScan.heading(u, from: q) {
            let sizes: [CGFloat] = [24, 17, 17, 17, 17, 17]  // as MarkdownFormatter renders them
            let hs = sizes[level - 1]
            attrs[.font] = font(hs, bold: true); attrs[.mdKind] = "h\(level)"
            attrs[.paragraphStyle] = paragraphStyle(first: revealed ? quoteIndent - quoteWidth : quoteIndent, head: quoteIndent, before: level <= 2 ? 10 : 6)
            ts.setAttributes(attrs, range: para)
            hide(0, hEnd)
            applyInline(ts, ps, u, from: hEnd, to: u.count, size: hs, bold: true, revealed: revealed)
            return (0, pe, 1)
        }

        // Setext underline belongs to the previous plain line.
        if let _ = MDScan.setext(u, from: q), q == 0, ps > 0, let prev = line(str, at: ps - 1), isPlainText(prev.u) {
            attrs[.mdKind] = "setext"
            ts.setAttributes(attrs, range: para)
            collapse(kind: "setext")
            return (0, pe, 1)
        }

        if MDScan.divider(u, from: q) {
            attrs[.mdBlock] = "divider"; attrs[.mdKind] = "divider"
            ts.setAttributes(attrs, range: para)
            hide(q, u.count); hide(0, q)
            return (0, pe, 1)
        }

        if let lp = MDScan.list(u, from: q) {
            let level = CGFloat(min(lp.indentSpaces / 2, 8))
            let textX = quoteIndent + (level + 1) * listStep
            if lp.ordered {
                // Numbers stay visible (they carry meaning); leading indentation is the hidden syntax.
                let numWidth = width(String(utf16CodeUnits: Array(u[lp.indentEnd..<lp.markerEnd]), count: lp.markerEnd - lp.indentEnd), font(size))
                let prefixWidth = width(String(utf16CodeUnits: Array(u[0..<lp.markerEnd]), count: lp.markerEnd), font(size))
                attrs[.paragraphStyle] = paragraphStyle(first: textX - (revealed ? prefixWidth : numWidth), head: textX)
                attrs[.mdKind] = "ol"
                ts.setAttributes(attrs, range: para)
                hide(0, lp.indentEnd)
                ts.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: ps + lp.indentEnd, length: lp.markerEnd - lp.indentEnd))
            } else {
                let prefixWidth = width(String(utf16CodeUnits: Array(u[0..<lp.markerEnd]), count: lp.markerEnd), font(size))
                attrs[.paragraphStyle] = paragraphStyle(first: revealed ? textX - prefixWidth : textX, head: textX)
                attrs[.mdKind] = lp.task ? (lp.checked ? "task-done" : "task") : "ul"
                ts.setAttributes(attrs, range: para)
                hide(0, lp.markerEnd)
                if !revealed {
                    let marker = MDMarker(lp.task ? (lp.checked ? .taskDone : .task) : .bullet, x: textX, level: Int(level))
                    ts.addAttribute(.mdMarker, value: marker, range: NSRange(location: ps, length: 1))
                }
            }
            applyInline(ts, ps, u, from: lp.markerEnd, to: u.count, size: size, bold: false, revealed: revealed,
                        color: lp.checked ? NSColor.secondaryLabelColor : nil)
            hide(0, q)
            return (0, pe, 1)
        }

        // Plain paragraph, or setext heading text when the next line is an underline.
        if q == 0, pe < str.length, let next = line(str, at: pe), let level = MDScan.setext(next.u, from: 0), isPlainText(u) {
            let hs: CGFloat = level == 1 ? 24 : 17
            attrs[.font] = font(hs, bold: true); attrs[.mdKind] = "h\(level)"
            attrs[.paragraphStyle] = paragraphStyle(before: 10)
            ts.setAttributes(attrs, range: para)
            applyInline(ts, ps, u, from: 0, to: u.count, size: hs, bold: true, revealed: revealed)
            return (0, pe, 1)
        }

        attrs[.mdKind] = u.isEmpty ? "blank" : "p"
        ts.setAttributes(attrs, range: para)
        hide(0, q)
        applyInline(ts, ps, u, from: q, to: u.count, size: size, bold: false, revealed: revealed)
        return (0, pe, 1)
    }

    // MARK: Tables

    /// Styles the whole table containing the paragraph at `loc`, if it is one. Column widths are
    /// measured from every row, and pipes become tabs that snap to per-table tab stops.
    private func styleTable(_ ts: NSTextStorage, _ str: NSMutableString, containing loc: Int) -> (next: Int, rows: Int)? {
        // Walk up through contiguous pipe lines to find the header.
        var top = loc, guardCount = 0
        while top > 0, guardCount < 2000, let prev = line(str, at: top - 1), MDScan.hasPipe(prev.u),
              (ts.attribute(.mdState, at: prev.ps, effectiveRange: nil) as? Int ?? 0) == 0 || prev.ps == 0 {
            if prev.ps > 0, (ts.attribute(.mdState, at: prev.ps - 1, effectiveRange: nil) as? Int ?? 0) != 0 { break }
            top = prev.ps; guardCount += 1
        }
        guard let header = line(str, at: top), let delim = line(str, at: header.pe), MDScan.isDelimiterRow(delim.u),
              MDScan.cells(header.u).count == MDScan.cells(delim.u).count else { return nil }
        // Rows continue down while lines have pipes.
        var rows = [header, delim]
        var loc = delim.pe
        while rows.count < 4000, let r = line(str, at: loc), MDScan.hasPipe(r.u), MDScan.fenceOpen(r.u, from: 0) == 0 {
            rows.append(r); loc = r.pe
        }
        guard rows.contains(where: { $0.ps <= max(loc - 1, 0) }) else { return nil }
        // Column widths from cell text (header bold).
        let cols = MDScan.cells(header.u).count
        var widths = [CGFloat](repeating: 24, count: cols)
        for (i, r) in rows.enumerated() where i != 1 {
            let f = font(size, bold: i == 0)
            for (c, range) in MDScan.cells(r.u).enumerated() where c < cols {
                let s = String(utf16CodeUnits: Array(r.u[range]), count: range.count)
                widths[c] = max(widths[c], width(s, f))
            }
        }
        let pad: CGFloat = 18
        let limit = max(120, availableWidth - 8)
        let natural = widths.reduce(0, +) + pad * CGFloat(cols)
        if natural > limit {
            // Shrink the widest columns first so every stop stays inside the line; long cells wrap.
            let share = (limit - pad * CGFloat(cols)) / CGFloat(cols)
            let small = widths.filter { $0 <= share }.reduce(0, +)
            let bigCount = CGFloat(widths.filter { $0 > share }.count)
            let bigWidth = max(24, (limit - pad * CGFloat(cols) - small) / max(1, bigCount))
            widths = widths.map { $0 > share ? min($0, bigWidth) : $0 }
        }
        var stops: [CGFloat] = []
        var x: CGFloat = 0
        for c in 0..<cols { if c > 0 { stops.append(x) }; x += widths[c] + pad }
        let style = paragraphStyle(tabs: stops)
        for (i, r) in rows.enumerated() {
            let para = NSRange(location: r.ps, length: r.pe - r.ps)
            let revealed = isRevealed(para)
            var attrs = baseAttributes
            attrs[.paragraphStyle] = style
            attrs[.mdState] = 0
            attrs[.mdKind] = i == 0 ? "thead" : (i == 1 ? "tdelim" : "trow")
            attrs[.mdBlock] = i == 0 ? "thead" : (i == 1 ? "tdelim" : "trow")
            if i == 1 {
                if !revealed { attrs[.font] = font(3); attrs[.paragraphStyle] = paragraphStyle(maxLine: 4, tabs: stops) }
                ts.setAttributes(attrs, range: para)
                if r.ce > r.ps { ts.addAttribute(.mdSyntax, value: true, range: NSRange(location: r.ps, length: r.ce - r.ps)) }
                if revealed { ts.addAttribute(.foregroundColor, value: syntaxColor, range: para) }
                else if r.ce > r.ps { ts.addAttribute(.mdHidden, value: true, range: NSRange(location: r.ps, length: r.ce - r.ps)) }
                continue
            }
            ts.setAttributes(attrs, range: para)
            let cells = MDScan.cells(r.u)
            if revealed {
                for p in MDScan.pipes(r.u) { ts.addAttribute(.foregroundColor, value: syntaxColor, range: NSRange(location: r.ps + p, length: 1)) }
            } else {
                // Hide everything that is not cell content, then turn the pipes between cells into tabs.
                var cursor = 0
                for (c, cell) in cells.enumerated() {
                    if cell.lowerBound > cursor {
                        let gap = NSRange(location: r.ps + cursor, length: cell.lowerBound - cursor)
                        ts.addAttribute(.mdHidden, value: true, range: gap)
                        if c > 0, c < cols {
                            // The separating pipe in this gap becomes a tab instead of a hidden glyph.
                            for k in cursor..<cell.lowerBound where r.u[k] == 124 {
                                ts.removeAttribute(.mdHidden, range: NSRange(location: r.ps + k, length: 1))
                                ts.addAttribute(.mdPipe, value: true, range: NSRange(location: r.ps + k, length: 1))
                                break
                            }
                        }
                    }
                    cursor = max(cursor, cell.upperBound)
                }
                if r.u.count > cursor { ts.addAttribute(.mdHidden, value: true, range: NSRange(location: r.ps + cursor, length: r.u.count - cursor)) }
            }
            for cell in cells {
                applyInline(ts, r.ps, r.u, from: cell.lowerBound, to: cell.upperBound, size: size, bold: i == 0, revealed: revealed)
            }
        }
        return (rows.last!.pe, rows.count)
    }

    // MARK: Inline

    private func applyInline(_ ts: NSTextStorage, _ ps: Int, _ u: [UInt16], from: Int, to: Int, size: CGFloat, bold: Bool, revealed: Bool, color: NSColor? = nil) {
        let n = to - from
        guard n > 0 else { return }
        var traits = [UInt8](repeating: 0, count: n)      // 1 bold, 2 italic, 4 code, 8 strike, 16 link
        var syntax = [Bool](repeating: false, count: n)
        var mask = Array(u[from..<to])
        var i = 0
        while i < n {
            let c = mask[i]
            if c == 92, i + 1 < n, isASCIIPunct(mask[i + 1]) {           // backslash escape
                syntax[i] = true; mask[i] = 1; mask[i + 1] = 1; i += 2; continue
            }
            if c == 96 {                                                  // code span
                var k = i; while k < n, mask[k] == 96 { k += 1 }
                let run = k - i
                var j = k, found = -1
                while j < n {
                    if mask[j] == 96 {
                        var e = j; while e < n, mask[e] == 96 { e += 1 }
                        if e - j == run { found = j; break }
                        j = e
                    } else { j += 1 }
                }
                if found >= 0 {
                    for t in i..<k { syntax[t] = true }
                    for t in found..<(found + run) { syntax[t] = true }
                    for t in k..<found { traits[t] |= 4 }
                    for t in i..<(found + run) { mask[t] = 1 }
                    i = found + run; continue
                }
                i = k; continue
            }
            if c == 60, i + 8 < n {                                       // autolink <https://...>
                var j = i + 1
                while j < n, mask[j] != 62, mask[j] != 32 { j += 1 }
                if j < n, mask[j] == 62 {
                    let inner = String(utf16CodeUnits: Array(mask[(i + 1)..<j]), count: j - i - 1)
                    if inner.hasPrefix("http://") || inner.hasPrefix("https://") || inner.hasPrefix("mailto:") {
                        syntax[i] = true; syntax[j] = true
                        for t in (i + 1)..<j { traits[t] |= 16 }
                        for t in i...j { mask[t] = 1 }
                        i = j + 1; continue
                    }
                }
            }
            i += 1
        }
        func matches(_ re: NSRegularExpression) -> [NSTextCheckingResult] {
            let s = NSString(characters: mask, length: n)
            return re.matches(in: s as String, range: NSRange(location: 0, length: n))
        }
        for m in matches(linkRegex) {
            let whole = m.range, text = m.range(at: 1)
            for t in whole.location..<text.location { syntax[t] = true; mask[t] = 1 }
            for t in NSMaxRange(text)..<NSMaxRange(whole) { syntax[t] = true; mask[t] = 1 }
            for t in text.location..<NSMaxRange(text) { traits[t] |= 16 }
        }
        func emphasis(_ re: NSRegularExpression, delimiter: Int, trait: UInt8) {
            for m in matches(re) {
                let whole = m.range
                let inner = NSRange(location: whole.location + delimiter, length: whole.length - 2 * delimiter)
                for t in whole.location..<inner.location { syntax[t] = true; mask[t] = 1 }
                for t in NSMaxRange(inner)..<NSMaxRange(whole) { syntax[t] = true; mask[t] = 1 }
                for t in inner.location..<NSMaxRange(inner) { traits[t] |= trait }
            }
        }
        emphasis(boldRegex, delimiter: 2, trait: 1)
        emphasis(strikeRegex, delimiter: 2, trait: 8)
        emphasis(starItalic, delimiter: 1, trait: 2)
        emphasis(underItalic, delimiter: 1, trait: 2)

        var runStart = 0
        for idx in 1...n {
            if idx < n, traits[idx] == traits[runStart], syntax[idx] == syntax[runStart] { continue }
            let r = NSRange(location: ps + from + runStart, length: idx - runStart)
            let t = traits[runStart]
            if syntax[runStart] {
                ts.addAttribute(.mdSyntax, value: true, range: r)
                if revealed { ts.addAttribute(.foregroundColor, value: syntaxColor, range: r) }
                else { ts.addAttribute(.mdHidden, value: true, range: r) }
            } else if t != 0 || bold || color != nil {
                let mono = t & 4 != 0
                var a: [NSAttributedString.Key: Any] = [.font: font(mono ? size - 1 : size, bold: bold || t & 1 != 0, italic: t & 2 != 0, mono: mono)]
                if mono { a[.backgroundColor] = codeBackground }
                if t & 8 != 0 { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if t & 16 != 0 { a[.foregroundColor] = NSColor.linkColor; a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                else if let color { a[.foregroundColor] = color }
                ts.addAttributes(a, range: r)
            }
            runStart = idx
        }
    }
}

// MARK: - Layout manager: draws bullets, task boxes, quote bars, code backgrounds, rules

final class MDLayoutManager: NSLayoutManager {
    /// Leading hidden (.null) glyphs of a paragraph are attached to the previous line fragment by the
    /// typesetter, so decorations only use fragments that hold a visible glyph from the run.
    private func visibleFragments(_ glyphs: NSRange, _ body: (NSRect) -> Void) {
        var g = glyphs.location
        while g < NSMaxRange(glyphs) {
            var fr = NSRange()
            let rect = lineFragmentRect(forGlyphAt: g, effectiveRange: &fr)
            let end = max(min(NSMaxRange(fr), NSMaxRange(glyphs)), g + 1)
            var k = g
            while k < end, propertyForGlyph(at: k) == .null { k += 1 }
            if k < end { body(rect) }
            g = end
        }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let ts = textStorage, let tc = textContainers.first, glyphsToShow.length > 0 else { return }
        let chars = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let pad = tc.lineFragmentPadding
        ts.enumerateAttribute(.mdBlock, in: chars) { value, range, _ in
            guard let kind = value as? String else { return }
            visibleFragments(glyphRange(forCharacterRange: range, actualCharacterRange: nil)) { rect in
                let r = rect.offsetBy(dx: origin.x, dy: origin.y)
                switch kind {
                case "code":
                    NSColor(calibratedWhite: 0.5, alpha: 0.10).setFill()
                    NSBezierPath(rect: NSRect(x: r.minX + pad, y: r.minY, width: r.width - 2 * pad, height: r.height)).fill()
                case "divider":
                    NSColor.separatorColor.setFill()
                    NSBezierPath(rect: NSRect(x: r.minX + pad, y: r.midY, width: r.width - 2 * pad, height: 1)).fill()
                case "thead", "trow":
                    (kind == "thead" ? NSColor.secondaryLabelColor : NSColor.separatorColor).setFill()
                    NSBezierPath(rect: NSRect(x: r.minX + pad, y: r.maxY - 1, width: min(r.width - 2 * pad, 620), height: kind == "thead" ? 1 : 0.5)).fill()
                default: break
                }
            }
        }
        ts.enumerateAttribute(.mdQuote, in: chars) { value, range, _ in
            guard let depth = value as? Int, depth > 0 else { return }
            visibleFragments(glyphRange(forCharacterRange: range, actualCharacterRange: nil)) { rect in
                let r = rect.offsetBy(dx: origin.x, dy: origin.y)
                NSColor.tertiaryLabelColor.setFill()
                for d in 0..<depth {
                    NSBezierPath(rect: NSRect(x: r.minX + pad + CGFloat(d) * 18 + 2, y: r.minY, width: 3, height: r.height)).fill()
                }
            }
        }
        ts.enumerateAttribute(.mdMarker, in: chars) { value, range, _ in
            guard let m = value as? MDMarker else { return }
            var g = glyphIndexForCharacter(at: range.location)
            let limit = min(g + 64, numberOfGlyphs)
            while g < limit - 1, propertyForGlyph(at: g) == .null { g += 1 }
            let frag = lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
            let ci = characterIndexForGlyph(at: g)
            guard ts.length > 0, let font = ts.attribute(.font, at: min(ci, ts.length - 1), effectiveRange: nil) as? NSFont else { return }
            let baseline = origin.y + frag.minY + location(forGlyphAt: g).y
            let x = origin.x + frag.minX + pad + m.x
            switch m.kind {
            case .bullet:
                let d: CGFloat = 5
                let rect = NSRect(x: x - 13, y: baseline - font.xHeight / 2 - d / 2, width: d, height: d)
                NSColor.labelColor.setFill(); NSColor.labelColor.setStroke()
                let p = NSBezierPath(ovalIn: rect)
                if m.level % 2 == 0 { p.fill() } else { p.lineWidth = 1; p.stroke() }
            case .task, .taskDone:
                let s: CGFloat = 12
                let rect = NSRect(x: x - 18, y: baseline - font.xHeight / 2 - s / 2, width: s, height: s)
                let p = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
                if m.kind == .taskDone {
                    NSColor.controlAccentColor.setFill(); p.fill()
                    let check = NSBezierPath()
                    check.move(to: NSPoint(x: rect.minX + 3, y: rect.midY))
                    check.line(to: NSPoint(x: rect.minX + 5.5, y: rect.maxY - 3))
                    check.line(to: NSPoint(x: rect.maxX - 2.5, y: rect.minY + 3))
                    check.lineWidth = 1.6; NSColor.white.setStroke(); check.stroke()
                } else {
                    NSColor.secondaryLabelColor.setStroke(); p.lineWidth = 1; p.stroke()
                }
            }
        }
    }
}

// MARK: - Controller (text storage, layout manager and text view delegate)

final class LiveMarkdownController: NSObject, NSTextStorageDelegate, NSLayoutManagerDelegate, NSTextViewDelegate {
    let styler = MarkdownStyler()
    weak var textView: MarkdownTextView?
    private var isStyling = false
    private var pendingReveal = false
    var lastRestyleMS: Double = 0
    var lastRestyleParagraphs = 0
    var totalRestyleMS: Double = 0
    var onRestyle: ((Double, Int) -> Void)?
    /// Called after each edit by the person (typing, paste, undo, list and wrap commands), not after load(_:).
    var onTextChange: (() -> Void)?
    var isLoading = false
    func textDidChange(_ notification: Notification) { if !isLoading { onTextChange?() } }

    /// Keeps table tab stops inside the line when the view width changes.
    @objc func textViewFrameChanged(_ note: Notification) {
        guard let tv = textView, let tc = tv.textContainer, let ts = tv.textStorage else { return }
        let width = tc.size.width - 2 * tc.lineFragmentPadding
        guard abs(width - styler.availableWidth) > 0.5 else { return }
        styler.availableWidth = width
        var heads: [NSRange] = []
        ts.enumerateAttribute(.mdBlock, in: NSRange(location: 0, length: ts.length)) { v, r, _ in
            if (v as? String) == "thead" { heads.append(r) }
        }
        guard !heads.isEmpty else { return }
        isStyling = true
        ts.beginEditing()
        for r in heads { styler.restyle(ts, NSRange(location: r.location, length: 0), expand: false) }
        ts.endEditing()
        isStyling = false
    }

    static func nowMS() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }

    // Text storage: restyle the edited paragraphs (and fence fallout) after every character edit.
    // Attributes set here come after the storage invalidated its edited range for lazy fixing, so the
    // restyled range must be invalidated again, or CJK, Arabic and emoji lose their fallback fonts
    // and render as null glyphs (found by spike 3). Doing the work in willProcessEditing instead
    // triggers nested processEditing passes and breaks layout.
    func textStorage(_ ts: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions, range edited: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters), !isStyling else { return }
        shiftRevealed(edited: edited, delta: delta, length: ts.length)
        pending = pending.compactMap { Self.shift($0, edited: edited, delta: delta, length: ts.length) }
        isStyling = true; defer { isStyling = false }
        let t0 = Self.nowMS()
        let n = styler.restyle(ts, edited, budget: budget)
        // Deleting everything leaves nothing to invalidate (and an out-of-range one would throw).
        let styled = styler.lastStyledRange
        if styled.length > 0, NSMaxRange(styled) <= ts.length { ts.invalidateAttributes(in: styled) }
        continueLater(from: styler.lastStop, to: NSMaxRange(edited))
        record(Self.nowMS() - t0, n)
    }

    // MARK: Budgeted restyling
    // A keystroke restyles at most `budget` paragraphs synchronously (the edit, its neighbours and more
    // than a full screen of them). Fence fallout, Select All and the initial load continue in main-thread chunks of
    // the same size, so no single frame pays for the whole note.

    let budget = 120
    let chunkBudget = 120
    private(set) var pending: [NSRange] = []
    private var chunkScheduled = false
    var chunksRun = 0
    var maxChunkMS: Double = 0

    private func continueLater(from stop: Int?, to end: Int) {
        guard let stop else { return }
        pending.insert(NSRange(location: stop, length: max(0, end - stop)), at: 0)
        scheduleChunk()
    }

    private func scheduleChunk() {
        guard !chunkScheduled else { return }
        chunkScheduled = true
        DispatchQueue.main.async { [weak self] in self?.runChunk() }
    }

    func runChunk() {
        chunkScheduled = false
        guard let ts = textView?.textStorage, !pending.isEmpty else { return }
        if ts.editedMask.rawValue != 0 || isStyling { scheduleChunk(); return }
        let r = pending.removeFirst()
        guard r.location < ts.length else { if !pending.isEmpty { scheduleChunk() }; return }
        let t0 = Self.nowMS()
        isStyling = true
        ts.beginEditing()
        styler.restyle(ts, NSRange(location: r.location, length: min(r.length, ts.length - r.location)), expand: false, budget: chunkBudget)
        ts.endEditing()
        isStyling = false
        maxChunkMS = max(maxChunkMS, Self.nowMS() - t0); chunksRun += 1
        if let stop = styler.lastStop { pending.insert(NSRange(location: stop, length: max(0, NSMaxRange(r) - stop)), at: 0) }
        if !pending.isEmpty { scheduleChunk() }
    }

    static func shift(_ range: NSRange, edited: NSRange, delta: Int, length: Int) -> NSRange? {
        var r = range
        let oldEnd = NSMaxRange(edited) - delta
        if oldEnd <= r.location { r.location += delta }
        else if edited.location <= NSMaxRange(r) { r.length = max(0, max(NSMaxRange(r) + delta, NSMaxRange(edited)) - min(r.location, edited.location)); r.location = min(r.location, edited.location) }
        r.location = max(0, min(r.location, length))
        r.length = max(0, min(r.length, length - r.location))
        return r
    }

    private func visibleCharacters(margin: Int) -> NSRange? {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer, let ts = tv.textStorage else { return nil }
        var rect = tv.visibleRect
        rect.origin.x -= tv.textContainerOrigin.x; rect.origin.y -= tv.textContainerOrigin.y
        let g = lm.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: tc)
        let c = lm.characterRange(forGlyphRange: g, actualGlyphRange: nil)
        let a = max(0, c.location - margin), b = min(ts.length, NSMaxRange(c) + margin)
        return NSRange(location: a, length: b - a)
    }

    private func record(_ ms: Double, _ n: Int) {
        lastRestyleMS = ms; lastRestyleParagraphs = n; totalRestyleMS += ms
        onRestyle?(ms, n)
    }

    private func shiftRevealed(edited: NSRange, delta: Int, length: Int) {
        var r = styler.revealed
        guard r.location != NSNotFound else { return }
        let oldEnd = NSMaxRange(edited) - delta
        if oldEnd <= r.location, edited.location < r.location {
            r.location += delta
        } else if edited.location > NSMaxRange(r) {
            // after: unchanged
        } else {
            let start = min(r.location, edited.location)
            let end = max(NSMaxRange(r) + delta, NSMaxRange(edited))
            r = NSRange(location: start, length: max(0, end - start))
        }
        r.location = max(0, min(r.location, length))
        r.length = max(0, min(r.length, length - r.location))
        styler.revealed = r
    }

    // Selection: reveal syntax on every paragraph touched by the selection, hide it on the ones left.
    func textViewDidChangeSelection(_ notification: Notification) { updateReveal() }

    func flushPendingReveal() { if pendingReveal { pendingReveal = false; updateReveal() } }

    func revealRange(for ranges: [NSValue], in str: NSString) -> NSRange {
        var u: NSRange?
        for v in ranges {
            let r = v.rangeValue
            let loc = min(r.location, str.length)
            let pr = loc == str.length && r.length == 0
                ? (loc > 0 && str.character(at: loc - 1) != 10 ? str.paragraphRange(for: NSRange(location: loc - 1, length: 0)) : NSRange(location: loc, length: 0))
                : str.paragraphRange(for: NSRange(location: loc, length: min(r.length, str.length - loc)))
            u = u.map { NSUnionRange($0, pr) } ?? pr
        }
        return u ?? NSRange(location: 0, length: 0)
    }

    func updateReveal() {
        guard let tv = textView, let ts = tv.textStorage else { return }
        if ts.editedMask.rawValue != 0 || isStyling { pendingReveal = true; return }
        let new = revealRange(for: tv.selectedRanges, in: ts.mutableString)
        let old = styler.revealed
        if old.location != NSNotFound, NSEqualRanges(new, old) { return }
        styler.revealed = new
        var pieces: [NSRange] = []
        if old.location == NSNotFound || NSIntersectionRange(old, new).length == 0 {
            if old.location != NSNotFound, old.length > 0 { pieces.append(old) }
            pieces.append(new)
        } else {
            // Only the paragraphs whose revealed state changed.
            if old.location < new.location { pieces.append(NSRange(location: old.location, length: new.location - old.location)) }
            if new.location < old.location { pieces.append(NSRange(location: new.location, length: old.location - new.location)) }
            if NSMaxRange(old) > NSMaxRange(new) { pieces.append(NSRange(location: NSMaxRange(new), length: NSMaxRange(old) - NSMaxRange(new))) }
            if NSMaxRange(new) > NSMaxRange(old) { pieces.append(NSRange(location: NSMaxRange(old), length: NSMaxRange(new) - NSMaxRange(old))) }
            // Paragraph boundaries may sit inside a piece; restyle includes whole paragraphs anyway.
        }
        let t0 = Self.nowMS()
        isStyling = true
        ts.beginEditing()
        var n = 0
        for p in pieces where p.location < ts.length || ts.length == 0 {
            if p.length > 20_000, let vis = visibleCharacters(margin: 0) {
                // Huge selection (Select All): restyle what is on screen now, the rest in chunks.
                let now = NSIntersectionRange(p, vis)
                if now.length > 0 { n += styler.restyle(ts, now, expand: false) }
                if now.location > p.location { pending.append(NSRange(location: p.location, length: now.location - p.location)) }
                if NSMaxRange(p) > NSMaxRange(now) {
                    let a = max(NSMaxRange(now), p.location)
                    pending.append(NSRange(location: a, length: NSMaxRange(p) - a))
                }
                scheduleChunk()
            } else {
                n += styler.restyle(ts, p, expand: false)
            }
        }
        ts.endEditing()
        isStyling = false
        record(Self.nowMS() - t0, n)
    }

    // Layout manager: hidden syntax becomes .null glyphs; table pipes become tab-like control glyphs.
    func layoutManager(_ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes charIndexes: UnsafePointer<Int>,
                       font aFont: NSFont, forGlyphRange glyphRange: NSRange) -> Int {
        guard let ts = layoutManager.textStorage, glyphRange.length > 0 else { return 0 }
        let n = glyphRange.length
        let first = charIndexes[0], last = charIndexes[n - 1]
        let chars = NSRange(location: first, length: last - first + 1)
        var hr = NSRange(), pr = NSRange()
        let h0 = ts.attribute(.mdHidden, at: first, longestEffectiveRange: &hr, in: chars)
        let p0 = ts.attribute(.mdPipe, at: first, longestEffectiveRange: &pr, in: chars)
        if h0 == nil, p0 == nil, NSMaxRange(hr) >= NSMaxRange(chars), NSMaxRange(pr) >= NSMaxRange(chars) { return 0 }
        var newProps = Array(UnsafeBufferPointer(start: props, count: n))
        var hRange = NSRange(location: 0, length: 0), hVal = false
        var pRange = NSRange(location: 0, length: 0), pVal = false
        for i in 0..<n {
            let ci = charIndexes[i]
            if !NSLocationInRange(ci, hRange) { hVal = ts.attribute(.mdHidden, at: ci, effectiveRange: &hRange) != nil }
            if hVal { newProps[i] = .null; continue }
            if !NSLocationInRange(ci, pRange) { pVal = ts.attribute(.mdPipe, at: ci, effectiveRange: &pRange) != nil }
            if pVal { newProps[i] = .controlCharacter }
        }
        newProps.withUnsafeBufferPointer { buf in
            layoutManager.setGlyphs(glyphs, properties: buf.baseAddress!, characterIndexes: charIndexes, font: aFont, forGlyphRange: glyphRange)
        }
        return n
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
                       forControlCharacterAt charIndex: Int) -> NSLayoutManager.ControlCharacterAction {
        if layoutManager.textStorage?.attribute(.mdPipe, at: charIndex, effectiveRange: nil) != nil { return .horizontalTab }
        return action
    }
}

// MARK: - Text view: editing behaviours

final class MarkdownTextView: NSTextView {
    weak var md: LiveMarkdownController?
    static var drawCount = 0

    static var drawMS: Double = 0
    static var lastDirty = NSRect.zero
    override func draw(_ dirtyRect: NSRect) {
        let t = LiveMarkdownController.nowMS()
        MarkdownTextView.drawCount += 1; MarkdownTextView.lastDirty = dirtyRect
        super.draw(dirtyRect)
        MarkdownTextView.drawMS += LiveMarkdownController.nowMS() - t
    }
    override func didChangeText() { super.didChangeText(); md?.flushPendingReveal() }

    /// Copies the selected source range. The app sets it to copy the selection formatted for
    /// Apple Notes, with its Markdown as plain text; it returns false when nothing was copied.
    /// Without it, Copy and Cut are the text view's own.
    var copySelection: ((NSRange) -> Bool)?

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        guard let copySelection, range.length > 0 else { return super.copy(sender) }
        if !copySelection(range) { NSSound.beep() }
    }
    /// Cut deletes only after the copy succeeded, so a failed copy never loses the selection.
    override func cut(_ sender: Any?) {
        let range = selectedRange()
        guard let copySelection, isEditable, range.length > 0 else { return super.cut(sender) }
        guard copySelection(range) else { NSSound.beep(); return }
        insertText("", replacementRange: range)
    }

    // MARK: Accessibility
    // VoiceOver gets the note as it reads, not as Markdown: every index it sees is in "rendered" space,
    // which is the source with every .mdSyntax character removed (revealed or not) and table pipes between
    // cells read as tabs. Editing, undo and the pasteboard stay on the Markdown source.

    private struct AXMap {
        var hidden: [NSRange] = []      // source ranges skipped, sorted, merged
        var before: [Int] = []          // hidden characters before hidden[k]
        var seps: [Int] = []            // source indices of table pipes read as a tab
        var renderedLength = 0
        var rendered: String? = nil
    }
    private var axMap: AXMap? = nil
    private var axObserver: NSObjectProtocol? = nil

    private func map() -> AXMap {
        if let m = axMap { return m }
        if axObserver == nil, let ts = textStorage {
            axObserver = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: ts, queue: nil) { [weak self] _ in self?.axMap = nil }
        }
        var m = AXMap()
        guard let ts = textStorage else { return m }
        var count = 0
        // Table pipes are classified here rather than in the styler, so typing in a table pays nothing for it:
        // edge pipes are skipped, pipes between cells are read as a tab.
        var raw: [NSRange] = []
        let str = ts.string as NSString
        ts.enumerateAttribute(.mdSyntax, in: NSRange(location: 0, length: ts.length)) { v, r, _ in if v != nil { raw.append(r) } }
        ts.enumerateAttribute(.mdKind, in: NSRange(location: 0, length: ts.length)) { v, r, _ in
            guard let k = v as? String, k == "thead" || k == "trow" else { return }
            var ps = r.location
            while ps < NSMaxRange(r) {
                let para = str.paragraphRange(for: NSRange(location: ps, length: 0))
                var ce = 0, pe = 0, s0 = 0
                str.getParagraphStart(&s0, end: &pe, contentsEnd: &ce, for: NSRange(location: ps, length: 0))
                let u = Array(str.substring(with: NSRange(location: para.location, length: ce - para.location)).utf16)
                let cells = MDScan.cells(u)
                let firstCell = cells.first?.lowerBound ?? Int.max, lastCell = cells.last?.upperBound ?? -1
                for p in MDScan.pipes(u) {
                    if p >= firstCell && p < lastCell { m.seps.append(para.location + p) }
                    else { raw.append(NSRange(location: para.location + p, length: 1)) }
                }
                ps = NSMaxRange(para)
            }
        }
        raw.sort { $0.location < $1.location }
        for r in raw {
            if let last = m.hidden.last, NSMaxRange(last) >= r.location {
                let end = max(NSMaxRange(last), NSMaxRange(r))
                count += end - NSMaxRange(last)
                m.hidden[m.hidden.count - 1].length = end - last.location
                continue
            }
            m.hidden.append(r); m.before.append(count)
            count += r.length
        }
        m.seps.sort()
        m.renderedLength = ts.length - count
        axMap = m
        return m
    }

    /// Hidden characters before source index i (binary search over the merged ranges).
    private func hiddenBefore(_ i: Int, _ m: AXMap) -> Int {
        var lo = 0, hi = m.hidden.count
        while lo < hi { let mid = (lo + hi) / 2; if m.hidden[mid].location < i { lo = mid + 1 } else { hi = mid } }
        guard lo > 0 else { return 0 }
        let r = m.hidden[lo - 1]
        return m.before[lo - 1] + min(r.length, i - r.location)
    }
    func axRendered(_ i: Int) -> Int { i - hiddenBefore(i, map()) }
    /// Source index of rendered character j (the j-th visible character), or the source length.
    func axSource(_ j: Int) -> Int {
        let m = map()
        // Find the first hidden range whose start, in rendered space, is past j.
        var lo = 0, hi = m.hidden.count
        while lo < hi { let mid = (lo + hi) / 2; if m.hidden[mid].location - m.before[mid] <= j { lo = mid + 1 } else { hi = mid } }
        let skipped = lo > 0 ? m.before[lo - 1] + m.hidden[lo - 1].length : 0
        return min(j + skipped, textStorage?.length ?? 0)
    }
    func axRendered(_ r: NSRange) -> NSRange {
        let a = axRendered(r.location), b = axRendered(NSMaxRange(r))
        return NSRange(location: a, length: b - a)
    }
    func axSource(_ r: NSRange) -> NSRange {
        let a = axSource(r.location)
        let b = r.length == 0 ? a : axSource(NSMaxRange(r) - 1) + 1
        return NSRange(location: a, length: max(0, b - a))
    }
    private func renderedText(source r: NSRange) -> String {
        let m = map()
        let src = (textStorage!.string as NSString)
        var out = ""
        var i = r.location
        var k = { () -> Int in var lo = 0, hi = m.hidden.count; while lo < hi { let mid = (lo + hi) / 2; if NSMaxRange(m.hidden[mid]) <= r.location { lo = mid + 1 } else { hi = mid } }; return lo }()
        let end = NSMaxRange(r)
        while i < end {
            if k < m.hidden.count, m.hidden[k].location <= i {
                i = max(i, NSMaxRange(m.hidden[k])); k += 1; continue
            }
            let stop = k < m.hidden.count ? min(end, m.hidden[k].location) : end
            if stop > i { out += src.substring(with: NSRange(location: i, length: stop - i)) }
            i = stop
        }
        if !m.seps.isEmpty, out.contains("|") {
            // Rebuild with pipes between cells as tabs; only rows hold them, so this path is rare.
            var chars = Array(out.utf16), j = 0
            var pos = r.location
            var kk = 0
            while pos < end && j < chars.count {
                while kk < m.hidden.count, NSMaxRange(m.hidden[kk]) <= pos { kk += 1 }
                if kk < m.hidden.count, NSLocationInRange(pos, m.hidden[kk]) { pos = NSMaxRange(m.hidden[kk]); continue }
                if chars[j] == 124, m.seps.contains(pos) { chars[j] = 9 }
                j += 1; pos += 1
            }
            out = String(utf16CodeUnits: chars, count: chars.count)
        }
        return out
    }
    var axFullText: String {
        var m = map()
        if let s = m.rendered { return s }
        let s = renderedText(source: NSRange(location: 0, length: textStorage?.length ?? 0))
        m.rendered = s; axMap = m
        return s
    }

    /// A line in source space. Hidden leading syntax belongs to the previous line fragment in TextKit,
    /// so a line that ends in a newline followed only by hidden characters gives them back to the next line.
    // NSTextView's own line answers, in source space. Its accessibilityLine(for:) and friends call back into
    // accessibilityAttributeValue(_:forParameter:), which is overridden below, so ask the superclass directly.
    private func superRange(forLine line: Int) -> NSRange {
        (super.accessibilityAttributeValue(.rangeForLine, forParameter: NSNumber(value: line)) as? NSValue)?.rangeValue ?? NSRange()
    }
    private func superLine(for i: Int) -> Int {
        (super.accessibilityAttributeValue(.lineForIndex, forParameter: NSNumber(value: i)) as? NSNumber)?.intValue ?? 0
    }
    private func sourceLineRange(_ line: Int) -> NSRange {
        let r = superRange(forLine: line)
        var start = r.location, end = NSMaxRange(r)
        if let nl = strayTailNewline(r) { end = nl + 1 }
        if line > 0, let nl = strayTailNewline(superRange(forLine: line - 1)) { start = nl + 1 }
        return NSRange(location: start, length: max(0, end - start))
    }
    private func strayTailNewline(_ r: NSRange) -> Int? {
        guard r.length > 1, let ts = textStorage else { return nil }
        let s = ts.string as NSString
        var p = NSMaxRange(r) - 2
        while p >= r.location {
            if s.character(at: p) == 10 { return p }
            p -= 1
        }
        return nil
    }
    private func sourceLine(for i: Int) -> Int {
        let line = superLine(for: i)
        if let nl = strayTailNewline(superRange(forLine: line)), i > nl { return line + 1 }
        return line
    }

    override func accessibilityValue() -> String? { axFullText }
    override func accessibilityNumberOfCharacters() -> Int { map().renderedLength }
    override func accessibilitySelectedText() -> String? { renderedText(source: selectedRange()) }
    override func accessibilitySelectedTextRange() -> NSRange { axRendered(selectedRange()) }
    override func setAccessibilitySelectedTextRange(_ r: NSRange) { setSelectedRange(axSource(r)) }
    override func accessibilitySelectedTextRanges() -> [NSValue]? { selectedRanges.map { NSValue(range: axRendered($0.rangeValue)) } }
    override func setAccessibilitySelectedTextRanges(_ rs: [NSValue]?) { if let rs = rs, !rs.isEmpty { selectedRanges = rs.map { NSValue(range: axSource($0.rangeValue)) } } }
    override func accessibilityVisibleCharacterRange() -> NSRange {
        guard let lm = layoutManager, let tc = textContainer else { return NSRange() }
        let g = lm.glyphRange(forBoundingRect: visibleRect, in: tc)
        return axRendered(lm.characterRange(forGlyphRange: g, actualGlyphRange: nil))
    }
    override func accessibilityInsertionPointLineNumber() -> Int { sourceLine(for: selectedRange().location) }
    override func accessibilityLine(for index: Int) -> Int { sourceLine(for: axSource(index)) }
    override func accessibilityRange(forLine line: Int) -> NSRange { axRendered(sourceLineRange(line)) }
    override func accessibilityString(for range: NSRange) -> String? { renderedText(source: axSource(range)) }
    override func accessibilityRange(for index: Int) -> NSRange {
        guard let ts = textStorage, ts.length > 0 else { return NSRange(location: 0, length: 0) }
        return axRendered((ts.string as NSString).rangeOfComposedCharacterSequence(at: min(axSource(index), ts.length - 1)))
    }
    override func accessibilityStyleRange(for index: Int) -> NSRange { accessibilityRange(for: index) }
    override func accessibilityRange(for point: NSPoint) -> NSRange {
        guard let lm = layoutManager, let tc = textContainer, let w = window else { return NSRange() }
        let p = convert(w.convertPoint(fromScreen: point), from: nil)
        let ci = lm.characterIndex(for: NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y), in: tc, fractionOfDistanceBetweenInsertionPoints: nil)
        return NSRange(location: axRendered(ci), length: 1)
    }
    override func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let lm = layoutManager, let tc = textContainer, let w = window else { return .zero }
        let src = axSource(range)
        let g = lm.glyphRange(forCharacterRange: src, actualCharacterRange: nil)
        var rect = lm.boundingRect(forGlyphRange: g, in: tc)
        rect.origin.x += textContainerOrigin.x; rect.origin.y += textContainerOrigin.y
        return w.convertToScreen(convert(rect, to: nil))
    }
    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        let src = axSource(range)
        guard let ts = textStorage, src.length > 0 else { return NSAttributedString(string: "") }
        let out = NSMutableAttributedString(string: renderedText(source: src))
        // Rebuild the attributes VoiceOver uses, run by run in rendered space.
        var j = 0
        ts.enumerateAttributes(in: src) { a, r, _ in
            let n = axRendered(r).length
            guard n > 0 else { return }
            let rr = NSRange(location: j, length: n); j += n
            if let f = a[.font] as? NSFont {
                out.addAttribute(.accessibilityFont, value: [NSAccessibility.FontAttributeKey.fontName.rawValue: f.fontName, NSAccessibility.FontAttributeKey.fontSize.rawValue: f.pointSize, NSAccessibility.FontAttributeKey.visibleName.rawValue: f.displayName ?? f.fontName], range: rr)
                let traits = f.fontDescriptor.symbolicTraits
                if #available(macOS 26.0, *) {
                    if traits.contains(.bold) { out.addAttribute(NSAttributedString.Key("AXFontBold"), value: true, range: rr) }
                    if traits.contains(.italic) { out.addAttribute(NSAttributedString.Key("AXFontItalic"), value: true, range: rr) }
                }
            }
            if let kind = a[.mdKind] as? String {
                if kind.count == 2, kind.hasPrefix("h"), let level = Int(kind.dropFirst()) {
                    out.addAttribute(.accessibilityCustomText, value: ["heading level \(level)"], range: rr)
                } else if kind == "ul" || kind == "task" || kind == "task-done" {
                    out.addAttribute(.accessibilityListItemPrefix, value: NSAttributedString(string: kind == "ul" ? "•" : (kind == "task" ? "☐" : "☑")), range: rr)
                }
            }
        }
        return out
    }

    // VoiceOver's requests arrive through the older attribute API, which NSTextView answers itself
    // without calling the methods above, so route the text attributes here too.
    override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
        switch attribute {
        case .value: return accessibilityValue()
        case .numberOfCharacters: return accessibilityNumberOfCharacters()
        case .selectedText: return accessibilitySelectedText()
        case .selectedTextRange: return NSValue(range: accessibilitySelectedTextRange())
        case .selectedTextRanges: return accessibilitySelectedTextRanges()
        case .visibleCharacterRange: return NSValue(range: accessibilityVisibleCharacterRange())
        case .insertionPointLineNumber: return accessibilityInsertionPointLineNumber()
        default: return super.accessibilityAttributeValue(attribute)
        }
    }
    override func accessibilityAttributeValue(_ attribute: NSAccessibility.ParameterizedAttribute, forParameter parameter: Any?) -> Any? {
        let range = (parameter as? NSValue)?.rangeValue ?? NSRange()
        let number = (parameter as? NSNumber)?.intValue ?? 0
        switch attribute {
        case .lineForIndex: return accessibilityLine(for: number)
        case .rangeForLine: return NSValue(range: accessibilityRange(forLine: number))
        case .stringForRange: return accessibilityString(for: range)
        case .attributedStringForRange: return accessibilityAttributedString(for: range)
        case .rangeForIndex: return NSValue(range: accessibilityRange(for: number))
        case .styleRangeForIndex: return NSValue(range: accessibilityStyleRange(for: number))
        case .boundsForRange: return NSValue(rect: accessibilityFrame(for: range))
        case .rangeForPosition: return NSValue(range: accessibilityRange(for: (parameter as? NSValue)?.pointValue ?? .zero))
        case .rtfForRange: return accessibilityAttributedString(for: range).flatMap { $0.rtf(from: NSRange(location: 0, length: $0.length)) }
        default: return super.accessibilityAttributeValue(attribute, forParameter: parameter)
        }
    }
    override func accessibilitySetValue(_ value: Any?, forAttribute attribute: NSAccessibility.Attribute) {
        switch attribute {
        case .selectedTextRange: if let r = (value as? NSValue)?.rangeValue { setAccessibilitySelectedTextRange(r) }
        case .selectedTextRanges: setAccessibilitySelectedTextRanges(value as? [NSValue])
        default: super.accessibilitySetValue(value, forAttribute: attribute)
        }
    }

    // Headings rotor: VO-U lists the note's headings and jumps to them.
    override func accessibilityCustomRotors() -> [NSAccessibilityCustomRotor] {
        [NSAccessibilityCustomRotor(rotorType: .heading, itemSearchDelegate: self)]
    }
    func headingRanges() -> [NSRange] {
        guard let ts = textStorage else { return [] }
        var out: [NSRange] = []
        ts.enumerateAttribute(.mdKind, in: NSRange(location: 0, length: ts.length)) { v, r, _ in
            if let k = v as? String, k.count == 2, k.hasPrefix("h") {
                let para = (ts.string as NSString).paragraphRange(for: r)
                if out.last != para { out.append(para) }
            }
        }
        return out
    }

    private var source: NSMutableString { textStorage!.mutableString }

    /// The hidden syntax at the start of a line is attached to the end of the previous line fragment,
    /// so End-of-line can land after it, one source line too far. Snap that back after the move.
    private func snapLineEnd(from before: Int, extending: Bool) {
        // A visual line never spans two source lines, so End-of-line must not leave the caret's paragraph.
        guard let ts = textStorage, before < ts.length else { return }
        var s0 = 0, e0 = 0, ce = 0
        source.getParagraphStart(&s0, end: &e0, contentsEnd: &ce, for: NSRange(location: before, length: 0))
        let sel = selectedRange()
        let caret = extending ? (sel.location < before ? sel.location : NSMaxRange(sel)) : sel.location
        guard caret > ce else { return }
        if extending {
            let anchor = sel.location < before ? NSMaxRange(sel) : sel.location
            setSelectedRange(NSRange(location: min(anchor, ce), length: abs(ce - anchor)))
        } else {
            setSelectedRange(NSRange(location: ce, length: 0))
        }
    }
    private var caretForMove: Int { let s = selectedRange(); return s.length == 0 ? s.location : NSMaxRange(s) }
    override func moveToEndOfLine(_ sender: Any?) { let b = caretForMove; super.moveToEndOfLine(sender); snapLineEnd(from: b, extending: false) }
    override func moveToRightEndOfLine(_ sender: Any?) { let b = caretForMove; super.moveToRightEndOfLine(sender); snapLineEnd(from: b, extending: false) }
    override func moveToEndOfLineAndModifySelection(_ sender: Any?) { let b = caretForMove; super.moveToEndOfLineAndModifySelection(sender); snapLineEnd(from: b, extending: true) }
    override func moveToRightEndOfLineAndModifySelection(_ sender: Any?) { let b = caretForMove; super.moveToRightEndOfLineAndModifySelection(sender); snapLineEnd(from: b, extending: true) }

    private func paragraph(at loc: Int) -> (ps: Int, pe: Int, ce: Int, text: String) {
        var ps = 0, pe = 0, ce = 0
        source.getParagraphStart(&ps, end: &pe, contentsEnd: &ce, for: NSRange(location: min(loc, source.length), length: 0))
        return (ps, pe, ce, source.substring(with: NSRange(location: ps, length: ce - ps)))
    }

    /// One undoable replacement, with the selection placed afterwards.
    func replace(_ range: NSRange, with text: String, select: NSRange, action: String) {
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: text) else { return }
        textStorage!.replaceCharacters(in: range, with: text)
        didChangeText()
        setSelectedRange(select)
        undoManager?.setActionName(action)
    }

    // Return continues lists, tasks and quotes; Return on an empty item ends the list.
    override func insertNewline(_ sender: Any?) {
        let sel = selectedRange()
        guard sel.length == 0, !hasMarkedText() else { return super.insertNewline(sender) }
        let p = paragraph(at: sel.location)
        if textStorage!.length > 0, let state = textStorage!.attribute(.mdState, at: max(0, min(p.ps, textStorage!.length - 1)), effectiveRange: nil) as? Int,
           p.ps > 0, (textStorage!.attribute(.mdState, at: p.ps - 1, effectiveRange: nil) as? Int ?? 0) != 0, state != 0 {
            return super.insertNewline(sender)  // inside a code fence
        }
        let u = Array(p.text.utf16)
        let (q, _) = MDScan.quote(u)
        let quote = String(utf16CodeUnits: Array(u[0..<q]), count: q)
        let caret = sel.location - p.ps
        if let lp = MDScan.list(u, from: q), caret >= lp.markerEnd {
            let empty = lp.markerEnd >= u.count
            if empty {
                // End the list: drop the marker, keep any quote prefix.
                replace(NSRange(location: p.ps, length: p.ce - p.ps), with: quote, select: NSRange(location: p.ps + (quote as NSString).length, length: 0), action: "End List")
                return
            }
            let indent = String(utf16CodeUnits: Array(u[q..<lp.indentEnd]), count: lp.indentEnd - q)
            var marker: String
            if lp.ordered { marker = "\(lp.number + 1)" + String(utf16CodeUnits: [lp.delimiter], count: 1) }
            else { marker = String(utf16CodeUnits: [lp.delimiter], count: 1) }
            if lp.task { marker += " [ ]" }
            let insert = "\n" + quote + indent + marker + " "
            replace(sel, with: insert, select: NSRange(location: sel.location + (insert as NSString).length, length: 0), action: "New List Item")
            return
        }
        if q > 0, caret >= q {
            if q >= u.count {
                replace(NSRange(location: p.ps, length: p.ce - p.ps), with: "", select: NSRange(location: p.ps, length: 0), action: "End Quote")
                return
            }
            let insert = "\n" + quote
            replace(sel, with: insert, select: NSRange(location: sel.location + (insert as NSString).length, length: 0), action: "New Quote Line")
            return
        }
        super.insertNewline(sender)
    }

    /// Paragraphs touched by the selection, if every one of them is a list or task item.
    private func selectedListParagraphs() -> [(ps: Int, pe: Int, ce: Int, text: String, lp: ListPrefix, q: Int)]? {
        let sel = selectedRange()
        var result: [(ps: Int, pe: Int, ce: Int, text: String, lp: ListPrefix, q: Int)] = []
        var loc = paragraph(at: sel.location).ps
        let end = max(NSMaxRange(sel), sel.location)
        repeat {
            let p = paragraph(at: loc)
            let u = Array(p.text.utf16)
            let (q, _) = MDScan.quote(u)
            guard let lp = MDScan.list(u, from: q) else { return nil }
            result.append((p.ps, p.pe, p.ce, p.text, lp, q))
            if p.pe <= loc { break }
            loc = p.pe
        } while loc < end && loc < source.length
        return result.isEmpty ? nil : result
    }

    override func insertTab(_ sender: Any?) {
        guard !hasMarkedText(), let items = selectedListParagraphs() else { return super.insertTab(sender) }
        indent(items, outdent: false)
    }

    override func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText(), let items = selectedListParagraphs() else { return super.insertBacktab(sender) }
        indent(items, outdent: true)
    }

    private func indent(_ items: [(ps: Int, pe: Int, ce: Int, text: String, lp: ListPrefix, q: Int)], outdent: Bool) {
        let first = items.first!.ps, last = items.last!.ce
        let sel = selectedRange()
        var out = "", firstDelta = 0, totalDelta = 0
        for (i, it) in items.enumerated() {
            var text = it.text as NSString
            let unit = it.lp.ordered ? 3 : 2
            var delta = 0
            if outdent {
                var remove = 0
                let u = Array(it.text.utf16)
                while remove < unit, it.q + remove < it.lp.indentEnd, u[it.q + remove] == 32 { remove += 1 }
                if remove == 0, it.q < it.lp.indentEnd, u[it.q] == 9 { remove = 1 }
                text = text.replacingCharacters(in: NSRange(location: it.q, length: remove), with: "") as NSString
                delta = -remove
            } else {
                text = text.replacingCharacters(in: NSRange(location: it.q, length: 0), with: String(repeating: " ", count: unit)) as NSString
                delta = unit
            }
            if i == 0 { firstDelta = delta }
            totalDelta += delta
            out += text as String
            if i < items.count - 1 { out += source.substring(with: NSRange(location: it.ce, length: it.pe - it.ce)) }
        }
        let newSel = sel.length == 0
            ? NSRange(location: max(first, sel.location + firstDelta), length: 0)
            : NSRange(location: first, length: (out as NSString).length)
        replace(NSRange(location: first, length: last - first), with: out, select: newSel, action: outdent ? "Outdent" : "Indent")
    }

    // ⌘B, ⌘I, ⌘K
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, window?.firstResponder === self, let c = event.charactersIgnoringModifiers?.lowercased() {
            switch c {
            case "b": toggleBold(nil); return true
            case "i": toggleItalic(nil); return true
            case "k": insertLink(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func toggleBold(_ sender: Any?) { wrap("**", action: "Bold") }
    @objc func toggleItalic(_ sender: Any?) { wrap("*", action: "Italic") }

    private func wrap(_ marker: String, action: String) {
        let sel = selectedRange(), m = (marker as NSString).length, s = source
        let text = s.substring(with: sel)
        if sel.location >= m, NSMaxRange(sel) + m <= s.length,
           s.substring(with: NSRange(location: sel.location - m, length: m)) == marker,
           s.substring(with: NSRange(location: NSMaxRange(sel), length: m)) == marker,
           !(marker == "*" && sel.location >= 2 && s.substring(with: NSRange(location: sel.location - 2, length: 2)) == "**" && !(sel.location >= 3 && s.substring(with: NSRange(location: sel.location - 3, length: 3)) == "***")) {
            replace(NSRange(location: sel.location - m, length: sel.length + 2 * m), with: text, select: NSRange(location: sel.location - m, length: sel.length), action: "Remove " + action)
            return
        }
        replace(sel, with: marker + text + marker, select: NSRange(location: sel.location + m, length: sel.length), action: action)
    }

    @objc func insertLink(_ sender: Any?) {
        let sel = selectedRange()
        let text = source.substring(with: sel)
        let placeholder = "https://"
        let out = "[\(text)](\(placeholder))"
        let select = text.isEmpty
            ? NSRange(location: sel.location + 1, length: 0)
            : NSRange(location: sel.location + (text as NSString).length + 3, length: (placeholder as NSString).length)
        replace(sel, with: out, select: select, action: "Link")
    }
}

// MARK: - Factory

struct LiveMarkdownEditor {
    let scrollView: NSScrollView
    let textView: MarkdownTextView
    let controller: LiveMarkdownController
    let layoutManager: MDLayoutManager

    static func make(frame: NSRect, scrollView: NSScrollView? = nil) -> LiveMarkdownEditor {
        let controller = LiveMarkdownController()
        let storage = NSTextStorage()
        let lm = MDLayoutManager()
        lm.allowsNonContiguousLayout = true
        lm.delegate = controller
        storage.addLayoutManager(lm)
        storage.delegate = controller
        let container = NSTextContainer(containerSize: NSSize(width: frame.width, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = true
        lm.addTextContainer(container)

        let scroll = scrollView ?? NSScrollView(frame: frame)
        scroll.frame = frame
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        let size = scroll.contentSize
        let tv = MarkdownTextView(frame: NSRect(origin: .zero, size: size), textContainer: container)
        tv.minSize = NSSize(width: 0, height: size.height)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = true  // S16: spelling works in every state
        tv.smartInsertDeleteEnabled = false
        tv.textContainerInset = NSSize(width: 24, height: 20)
        tv.font = controller.styler.font(14)
        tv.typingAttributes = controller.styler.baseAttributes
        tv.delegate = controller
        tv.md = controller
        controller.textView = tv
        scroll.documentView = tv
        controller.styler.availableWidth = container.size.width - 2 * container.lineFragmentPadding
        tv.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(controller, selector: #selector(LiveMarkdownController.textViewFrameChanged(_:)),
                                               name: NSView.frameDidChangeNotification, object: tv)
        return LiveMarkdownEditor(scrollView: scroll, textView: tv, controller: controller, layoutManager: lm)
    }

    func load(_ markdown: String) {
        controller.isLoading = true; defer { controller.isLoading = false }
        controller.styler.revealed = NSRange(location: NSNotFound, length: 0)
        textView.string = markdown
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.undoManager?.removeAllActions()
    }
}

extension MarkdownTextView: NSAccessibilityCustomRotorItemSearchDelegate {
    func rotor(_ rotor: NSAccessibilityCustomRotor, resultFor search: NSAccessibilityCustomRotor.SearchParameters) -> NSAccessibilityCustomRotor.ItemResult? {
        let headings = headingRanges().map { axRendered($0) }
        guard !headings.isEmpty else { return nil }
        let current = search.currentItem?.targetRange.location
        let pick: NSRange?
        switch search.searchDirection {
        case .next: pick = current.map { c in headings.first { $0.location > c } } ?? headings.first
        case .previous: pick = current.map { c in headings.last { $0.location < c } } ?? headings.last
        @unknown default: pick = nil
        }
        guard let r = pick else { return nil }
        let item = NSAccessibilityCustomRotor.ItemResult(targetElement: self)
        item.targetRange = r
        item.customLabel = accessibilityString(for: r)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return item
    }
}
