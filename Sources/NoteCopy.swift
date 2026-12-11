import AppKit

/// Copy for library notes, which keep their text as Markdown. Copy renders the Markdown through
/// MarkdownFormatter and writes 2.1's clipboard: RTF, plain text, and HTML when the note has a
/// table. Copy Markdown writes the raw Markdown as plain text. Spike 4 showed a summary's
/// Markdown renders like NoteRenderer's output, so one path serves summaries and edited notes.
enum NoteCopy {
    static func rich(_ markdown: String) throws -> NSAttributedString {
        try MarkdownFormatter.render(markdown)
    }

    /// Writes the rendered note. Returns false, leaving the clipboard alone, when it changed
    /// since `expectedChange` was read.
    @discardableResult
    static func copy(_ markdown: String, to board: NSPasteboard = .general, expectedChange: Int? = nil) throws -> Bool {
        try ClipboardOutput.write(rich(markdown), to: board, expectedChange: expectedChange)
    }

    /// ⌘C and ⌘X in the summary editor: the selected part of the note, formatted the way it
    /// looks in the whole note, so a bold word stays bold and a table row stays a table row.
    /// Returns nil when the selection can't be formatted on its own; the caller copies Markdown.
    static func selection(of markdown: String, range: NSRange) throws -> NSAttributedString? {
        let source = markdown as NSString
        guard range.length > 0, NSMaxRange(range) <= source.length else { return nil }
        // Marks put where the selection starts and ends, outside any Markdown syntax, are found
        // again in the formatted note. Private-use characters, so they never occur in a note.
        let open = "\u{F8F0}", close = "\u{F8F1}"
        guard !markdown.contains(open), !markdown.contains(close) else { return nil }
        let start = boundary(source, range.location, isStart: true)
        let end = max(start, boundary(source, NSMaxRange(range), isStart: false))
        let marked = source.substring(to: start) + open + source.substring(with: NSRange(location: start, length: end - start))
            + close + source.substring(from: end)
        let rendered = try rich(marked)
        let text = rendered.string as NSString
        let first = text.range(of: open), last = text.range(of: close)
        guard first.location != NSNotFound, last.location != NSNotFound, last.location > first.location else { return nil }
        // A selection from the start of a line takes what the line's marker renders as, such as
        // a checklist's ☐ or ☑, from the start of its paragraph.
        let fromLineStart = range.location <= linePrefixEnd(source, range.location)
        let from = fromLineStart ? text.paragraphRange(for: first).location : NSMaxRange(first)
        let result = NSMutableAttributedString(attributedString: rendered.attributedSubstring(
            from: NSRange(location: from, length: last.location - from)))
        result.mutableString.replaceOccurrences(of: open, with: "", options: [], range: NSRange(location: 0, length: result.length))
        guard result.length > 0, !result.string.contains(close) else { return nil }
        // Marks taken in only to keep emphasis whole are dropped when they showed as text,
        // as in one_foo__bar, so nothing outside the selection is copied.
        if NSMaxRange(range) < end {
            let added = source.substring(with: NSRange(location: NSMaxRange(range), length: end - NSMaxRange(range)))
            if result.string.hasSuffix(added) { result.deleteCharacters(in: NSRange(location: result.length - (added as NSString).length, length: (added as NSString).length)) }
        }
        if start < range.location {
            let added = source.substring(with: NSRange(location: start, length: range.location - start))
            if result.string.hasPrefix(added) { result.deleteCharacters(in: NSRange(location: 0, length: (added as NSString).length)) }
        }
        guard result.length > 0 else { return nil }
        renumberLists(result, before: text.paragraphRange(for: first).location, in: rendered)
        return result
    }

    /// A numbered list's selected items keep their numbers: each list in the selection starts
    /// at its first selected item, counted the way the note numbers it.
    private static func renumberLists(_ result: NSMutableAttributedString, before end: Int, in note: NSAttributedString) {
        var counts: [ObjectIdentifier: Int] = [:]
        let text = note.string as NSString
        var location = 0
        while location < end {
            let paragraph = text.paragraphRange(for: NSRange(location: location, length: 0))
            if let list = (note.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle)?.textLists.last {
                counts[ObjectIdentifier(list), default: 0] += 1
            }
            location = NSMaxRange(paragraph)
        }
        var replacements: [ObjectIdentifier: NSTextList] = [:]
        result.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: result.length)) { value, range, _ in
            guard let style = value as? NSParagraphStyle, !style.textLists.isEmpty,
                  style.textLists.contains(where: { counts[ObjectIdentifier($0)] != nil }) else { return }
            let lists = style.textLists.map { list -> NSTextList in
                guard let skipped = counts[ObjectIdentifier(list)] else { return list }
                if let done = replacements[ObjectIdentifier(list)] { return done }
                let copy = NSTextList(markerFormat: list.markerFormat, options: 0)
                copy.startingItemNumber = list.startingItemNumber + skipped
                replacements[ObjectIdentifier(list)] = copy
                return copy
            }
            let changed = style.mutableCopy() as! NSMutableParagraphStyle
            changed.textLists = lists
            result.addAttribute(.paragraphStyle, value: changed, range: range)
        }
    }

    /// Where the Markdown marker at the start of the line holding `location` ends.
    private static func linePrefixEnd(_ source: NSString, _ location: Int) -> Int {
        let line = source.lineRange(for: NSRange(location: min(location, max(source.length - 1, 0)), length: 0))
        let prefix = (source.substring(with: line) as NSString).range(of: linePrefix, options: .regularExpression)
        return line.location + (prefix.location == NSNotFound ? 0 : prefix.length)
    }

    private static let linePrefix = "^ {0,3}(?:>\\s?)*(?:#{1,6}[ \\t]+|[-*+][ \\t]+(?:\\[[ xX]\\][ \\t]+)?|\\d{1,9}[.)][ \\t]+(?:\\[[ xX]\\][ \\t]+)?|\\|[ \\t]*)?"

    /// Moves a selection edge out of Markdown syntax: past a line's heading, list, quote, task or
    /// table-cell marker, and out of a run of emphasis marks, so the mark doesn't break either.
    private static func boundary(_ source: NSString, _ location: Int, isStart: Bool) -> Int {
        var location = location
        let line = source.lineRange(for: NSRange(location: min(location, max(source.length - 1, 0)), length: 0))
        // An end at the very start of a line belongs to the line before.
        if !isStart, location == line.location, location > 0 { return boundary(source, location - 1, isStart: false) }
        let prefix = (source.substring(with: line) as NSString).range(
            of: "^ {0,3}(?:>\\s?)*(?:#{1,6}[ \\t]+|[-*+][ \\t]+(?:\\[[ xX]\\][ \\t]+)?|\\d{1,9}[.)][ \\t]+(?:\\[[ xX]\\][ \\t]+)?|\\|[ \\t]*)?",
            options: .regularExpression)
        if prefix.location != NSNotFound, location < line.location + prefix.length { location = line.location + prefix.length }
        // A table row's end stays inside its last cell.
        if !isStart, source.substring(with: line).hasPrefix("|") {
            while location > line.location + max(prefix.length, 0), "| \t".utf16.contains(source.character(at: location - 1)) { location -= 1 }
        }
        func isMark(_ index: Int) -> Bool {
            guard index >= 0, index < source.length else { return false }
            return "*_~".utf16.contains(source.character(at: index))
        }
        // Inside a run like ** or ~~: a start goes before the run, an end after it.
        if isMark(location - 1) && isMark(location) {
            if isStart { while isMark(location - 1) && location > line.location + max(prefix.length, 0) { location -= 1 } }
            else { while isMark(location) { location += 1 } }
        }
        return location
    }

    @discardableResult
    static func copyMarkdown(_ markdown: String, to board: NSPasteboard = .general, expectedChange: Int? = nil) throws -> Bool {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppError.message("There’s no Markdown to copy. Your clipboard is unchanged.")
        }
        return try ClipboardOutput.writePlainText(markdown, to: board, expectedChange: expectedChange ?? board.changeCount)
    }
}
