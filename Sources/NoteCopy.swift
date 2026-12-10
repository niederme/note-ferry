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

    /// ⌘C in the summary editor: the selection formatted, so Apple Notes pastes headings, bold
    /// and lists, with its Markdown as the plain text for plain-text apps and the editor itself.
    @discardableResult
    static func copySelection(_ markdown: String, to board: NSPasteboard = .general) throws -> Bool {
        try ClipboardOutput.write(rich(markdown), to: board, expectedChange: board.changeCount, plainText: markdown)
    }

    @discardableResult
    static func copyMarkdown(_ markdown: String, to board: NSPasteboard = .general, expectedChange: Int? = nil) throws -> Bool {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppError.message("There’s no Markdown to copy. Your clipboard is unchanged.")
        }
        return try ClipboardOutput.writePlainText(markdown, to: board, expectedChange: expectedChange ?? board.changeCount)
    }
}
