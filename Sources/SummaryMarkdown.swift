import Foundation

/// Turns a model summary into the editable Markdown a library note keeps as its body.
/// Mirrors NoteRenderer's order and rules: the title as #, the subtitle on the line right under it,
/// then Key takeaways, Action items, each topic, Open questions and Transcription notes as ##,
/// with `**Label:** text` bullets. Empty sections are left out. Model text is cleaned the way
/// NoteRenderer cleans it and escaped, so it can't turn into Markdown syntax.
/// Rendered through MarkdownFormatter, the result looks like NoteRenderer's output (spike 4).
enum SummaryMarkdown {
    static func markdown(_ note: Summary, date: Date? = nil, timeZone: TimeZone = .current) -> String {
        var blocks: [String] = []
        let title = date.map { NoteTitle.prefixed(clean(note.title), date: $0, timeZone: timeZone) } ?? clean(note.title)
        var heading = "# " + escape(title, lineStart: false)
        // A paragraph on the line right under the title renders with no gap, as NoteRenderer does.
        if !clean(note.subtitle).isEmpty { heading += "\n" + escape(clean(note.subtitle), lineStart: true) }
        blocks.append(heading)
        // Action items are unchecked tasks, so Notes shows them as a checklist.
        func section(_ title: String, _ items: [NoteItem], checklist: Bool = false) {
            guard !items.isEmpty else { return }
            blocks.append("## " + escape(clean(title), lineStart: false))
            blocks.append(items.map { item in
                let label = clean(item.label)
                let text = escape(clean(item.text), lineStart: label.isEmpty)
                return (checklist ? "- [ ] " : "- ") + (label.isEmpty ? text : "**" + escape(label, lineStart: false) + ":** " + text)
            }.joined(separator: "\n"))
        }
        section("Key takeaways", note.takeaways)
        section("Action items", note.actions, checklist: true)
        for topic in note.sections { section(topic.heading, topic.items) }
        section("Open questions", note.openQuestions)
        section("Transcription notes", note.uncertainties)
        return blocks.joined(separator: "\n\n") + "\n"
    }

    static func clean(_ text: String) -> String {
        text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// Escapes only what would change meaning, so the Markdown stays readable in the editor.
    /// Always: \ ` * _ [ ] < > |. An & only where it starts an entity, such as &copy; or &#169;,
    /// so AT&T stays AT&T. A ~ only when doubled, as in ~~strike~~. At the start of a block
    /// also # + - = and a "1." or "1)" list marker.
    static func escape(_ text: String, lineStart: Bool) -> String {
        let characters = Array(text)
        var output = ""
        for (index, character) in characters.enumerated() {
            switch character {
            case "\\", "`", "*", "_", "[", "]", "<", ">", "|":
                output.append("\\")
            case "&" where startsEntity(characters, at: index):
                output.append("\\")
            case "~" where (index + 1 < characters.count && characters[index + 1] == "~") || (index > 0 && characters[index - 1] == "~"):
                output.append("\\")
            default: break
            }
            output.append(character)
        }
        if lineStart {
            if let first = output.first, "#+-=".contains(first) { output = "\\" + output }
            else if let marker = output.range(of: "^[0-9]+[.)]", options: .regularExpression) {
                output.insert("\\", at: output.index(before: marker.upperBound))
            }
        }
        return output
    }

    private static func startsEntity(_ characters: [Character], at index: Int) -> Bool {
        let rest = String(characters[(index + 1)...].prefix(33))
        return rest.range(of: "^(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[A-Za-z][A-Za-z0-9]{1,31});", options: .regularExpression) != nil
    }
}
