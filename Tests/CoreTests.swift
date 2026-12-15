import AppKit

final class MockClaudeURLProtocol: URLProtocol {
    static var status = 200
    static var payload = Data()
    static var responseProvider: ((URLRequest) -> (Int, Data))?
    static var observedRequest: URLRequest?
    static var observedBody = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.observedRequest = request
        if Self.status == -1 { return } // No response until cancelled or timed out.
        Self.observedBody = request.httpBody ?? Data()
        if Self.observedBody.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                Self.observedBody.append(contentsOf: buffer.prefix(count))
            }
        }
        let (status, payload) = Self.responseProvider?(request) ?? (Self.status, Self.payload)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct CoreTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) {
        checks += 1
        do { guard try condition() else { fatalError(message) } } catch { fatalError("\(message): \(error)") }
    }
    static func rejects(_ body: () throws -> Void, _ message: String) {
        do { try body(); fatalError(message) } catch { checks += 1 }
    }
    static func main() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        try codexDiscoveryTests(root: root)
        try interviewTests(root: root)
        try libraryTests(root: root)
        try meetingImportTests()
        try automationTests()
        let preferencesSuite = "me.nieder.note-ferry.tests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: preferencesSuite)!
        defer { preferences.removePersistentDomain(forName: preferencesSuite) }
        let providerSettings = ProviderSettings(defaults: preferences, bundleIdentifier: preferencesSuite)
        check(providerSettings.defaultProvider == .apple, "New installs did not start with Apple Intelligence selected")
        check(!providerSettings.hasCompletedOnboarding, "New installs skipped provider onboarding")
        providerSettings.defaultProvider = .codex
        providerSettings.hasCompletedOnboarding = true
        let restoredSettings = ProviderSettings(defaults: preferences, bundleIdentifier: preferencesSuite)
        check(restoredSettings.defaultProvider == .codex && restoredSettings.hasCompletedOnboarding,
              "Provider choice and onboarding state did not persist")
        check(providerSettings.codexModel == nil, "New installs forced a Codex model")
        try providerSettings.saveCodexModel("  enterprise-test-model  ")
        check(restoredSettings.codexModel == "enterprise-test-model", "Codex model did not normalize and persist")
        rejects({ try providerSettings.saveCodexModel("--model=other") }, "A flag was accepted as a model ID")
        rejects({ try providerSettings.saveCodexModel("model with spaces") }, "A model ID with spaces was accepted")
        check(providerSettings.codexModel == "enterprise-test-model", "Invalid model replaced the saved choice")
        try providerSettings.saveCodexModel("  ")
        check(restoredSettings.codexModel == nil, "Clearing the model did not restore the CLI default")
        providerSettings.claudeNeedsWorkspaceID = true
        check(restoredSettings.claudeNeedsWorkspaceID,
              "An unfinished workspace setup was lost when settings reopened")
        providerSettings.claudeNeedsWorkspaceID = false
        check(!restoredSettings.claudeNeedsWorkspaceID,
              "A completed workspace setup still asked for an ID")
        rejects({ try providerSettings.saveClaudeAPIKey("not-a-claude-api-key") },
                "Non-API clipboard text was accepted as a Claude key")
        let sampleKey = "sk-ant-api03-example_key_123456"
        let normalizedSampleKey = try ProviderSettings.validatedClaudeAPIKey("  \(sampleKey)\n")
        check(normalizedSampleKey == sampleKey,
              "Surrounding whitespace was not removed from an API key")
        let personalKey = "sk-ant-usr-example_key_123456"
        let normalizedPersonalKey = try ProviderSettings.validatedClaudeAPIKey(personalKey)
        check(normalizedPersonalKey == personalKey,
              "A personal Claude API key was rejected")
        let normalizedWorkspace = try ProviderSettings.validatedClaudeWorkspaceID(" wrkspc_example123\n")
        check(normalizedWorkspace == "wrkspc_example123",
              "Workspace ID was not normalized")
        let emptyWorkspace = try ProviderSettings.validatedClaudeWorkspaceID("  ")
        check(emptyWorkspace == nil,
              "A blank workspace ID was not optional")
        rejects({ _ = try ProviderSettings.validatedClaudeWorkspaceID("Default") },
                "A workspace name was accepted as an ID")
        rejects({ _ = try ProviderSettings.validatedClaudeAPIKey("sk-ant-api03-key\nwith-another-line") },
                "Multiline clipboard text was accepted as an API key")
        rejects({ _ = try ProviderSettings.validatedClaudeAPIKey("sk-ant-api03-key with a space") },
                "Embedded spaces were accepted as an API key")
        rejects({ _ = try ProviderSettings.validatedClaudeAPIKey("sk-ant-api") },
                "An incomplete API key was accepted")
        rejects({ _ = try ProviderSettings.validatedClaudeAPIKey("sk-ant-api03-example_key_123456🎈") },
                "Non-ASCII clipboard content was accepted as an API key")
        if ProcessInfo.processInfo.environment["NF_TEST_SKIP_KEYCHAIN"] != "1" {
            let hasTestKey = try providerSettings.hasClaudeAPIKey()
            check(!hasTestKey, "A fresh test Keychain unexpectedly has a Claude key")
        } else {
            print("Skipped the Keychain availability check (NF_TEST_SKIP_KEYCHAIN=1).")
        }
        if #available(macOS 26.0, *) {
            let actions = LocalSummarizer.unique([
                NoteItem(label: "FAQ drafting", text: "Sam will draft the updated FAQ by Thursday."),
                NoteItem(label: "FAQ drafting", text: "Sam offered to draft an updated FAQ by Thursday."),
                NoteItem(label: "FAQ drafting", text: "Priya will draft the marketing FAQ by Monday.")
            ])
            check(actions.count == 2 && actions[0].text.hasPrefix("Sam") && actions[1].text.hasPrefix("Priya"),
                  "On-device action consolidation lost a distinct action or kept a repeated one")
        }
        let resources = root.appendingPathComponent("Resources")
        let fixture = try Data(contentsOf: root.appendingPathComponent("Tests/fixture.json"))
        let note = try JSONDecoder().decode(Summary.self, from: fixture)
        try note.validate()
        let rendered = NoteRenderer.render(note)
        let rtf = try NoteRenderer.rtf(rendered)
        let decoded = try NSAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        // Modern AppKit moves typed bullet markers into native list metadata on import.
        check(decoded.string.replacingOccurrences(of: "\t•\t", with: "") == rendered.string.replacingOccurrences(of: "\t•\t", with: ""), "RTF round trip changed paragraph breaks or Unicode")
        check(decoded.string.contains("José’s café") && decoded.string.contains("🧭"), "Unicode lost")
        check(decoded.string.contains("\n\n\nAction items\n\n"), "Missing two blank paragraphs before a section and one after")
        check(!decoded.string.contains("Transcription notes"), "Empty sections should be omitted")
        // The heading starts with the summary's date as YYYYMMDD and one space, in the user's time zone.
        let iso = ISO8601DateFormatter()
        let newYork = TimeZone(identifier: "America/New_York")!
        func day(_ stamp: String, _ zone: TimeZone? = nil) -> String { NoteTitle.stamp(iso.date(from: stamp)!, timeZone: zone ?? newYork) }
        check(day("2026-12-02T23:59:59-05:00") == "20261202", "Date before midnight moved to the next day")
        check(day("2026-12-03T00:00:00-05:00") == "20261203", "Date at midnight stayed on the previous day")
        check(day("2026-12-31T23:30:00-05:00") == "20261231", "New Year's Eve in New York became the next year")
        check(day("2026-12-31T23:30:00-05:00", TimeZone(identifier: "UTC")!) == "20270101", "Time zone was ignored at the year boundary")
        check(day("2026-03-08T01:59:00-05:00") == "20260308" && day("2026-03-08T03:00:00-04:00") == "20260308", "Daylight saving start changed the date")
        check(day("2026-11-01T01:30:00-04:00") == "20261101" && day("2026-11-01T01:30:00-05:00") == "20261101", "Daylight saving end changed the date")
        let started = iso.date(from: "2026-12-02T09:00:00-05:00")!
        check(NoteTitle.prefixed("Weekly sync", date: started, timeZone: newYork) == "20261202 Weekly sync", "Title prefix is not YYYYMMDD and one space")
        check(NoteTitle.prefixed("20261202 Weekly sync", date: started, timeZone: newYork) == "20261202 Weekly sync", "Title got a second date prefix")
        check(NoteTitle.prefixed("2026 planning", date: started, timeZone: newYork) == "20261202 2026 planning", "A title starting with a number was mistaken for a date prefix")
        let retried = iso.date(from: "2026-12-04T10:00:00-05:00")!
        check(NoteTitle.prefixed("Weekly sync", date: retried, timeZone: newYork) == "20261204 Weekly sync", "A retry on a later day did not use its own date")
        let dated = NoteRenderer.render(note, date: started, timeZone: newYork)
        check(dated.string.hasPrefix("20261202 Launch planning\n"), "Rendered heading lacks the date prefix")
        check(dated.string.dropFirst(9) == rendered.string, "Date prefix changed anything besides the heading")
        check(NoteRenderer.plainText(dated).hasPrefix("20261202 Launch planning\n"), "Plain text heading lacks the date prefix")
        let encoded = String(decoding: try JSONEncoder().encode(note), as: UTF8.self)
        check(encoded.contains("\"title\":\"Launch planning\""), "summary.json should keep the raw title")
        check(decoded.string.contains("deferred.\u{2028}\nEvidence:"), "Soft return between bullets did not survive RTF round trip")
        check(!decoded.string.contains("claimed.\u{2028}"), "Last bullet should retain the existing section spacing")
        let heading = (decoded.string as NSString).range(of: "Action items")
        let font = decoded.attribute(.font, at: heading.location, effectiveRange: nil) as! NSFont
        check(NSFontManager.shared.traits(of: font).contains(.boldFontMask), "Section heading is not bold")
        let bullet = (decoded.string as NSString).range(of: "Focus on the core")
        let paragraph = decoded.attribute(.paragraphStyle, at: bullet.location, effectiveRange: nil) as! NSParagraphStyle
        check(!paragraph.textLists.isEmpty, "Bullet is decorative rather than a native list after RTF round trip")
        // Action items are an unchecked checklist, in the rendered note and its Markdown.
        let action = (rendered.string as NSString).range(of: "Maya")
        let actionLine = (rendered.string as NSString).substring(with: (rendered.string as NSString).lineRange(for: action))
        let actionStyle = rendered.attribute(.paragraphStyle, at: action.location, effectiveRange: nil) as! NSParagraphStyle
        check(actionLine.hasPrefix("☐\t") && actionStyle.textLists.isEmpty, "Action items aren't a checklist")
        // Generated action items are tasks in Notes' format: their ☐ becomes Notes' own box.
        let notesProto = [UInt8](NotesRichText.protobuf(rendered)!)
        var textLength = 0, shift = 0, cursor = 1
        while true { let byte = Int(notesProto[cursor]); cursor += 1; textLength |= (byte & 0x7f) << shift; shift += 7; if byte < 0x80 { break } }
        let notesText = String(decoding: notesProto[cursor..<cursor + textLength], as: UTF8.self)
        check(notesProto[0] == 0x12 && notesText.contains("Maya") && !notesText.contains("☐"), "Generated action items aren't tasks in Notes' format")
        let actionMarkdown = SummaryMarkdown.markdown(note)
        check(actionMarkdown.contains("## Action items\n\n- [ ] ") && !actionMarkdown.contains("## Key takeaways\n\n- [ ]"), "Only action items should be Markdown tasks")
        let spacer = decoded.attribute(.paragraphStyle, at: heading.location - 1, effectiveRange: nil) as! NSParagraphStyle
        check(spacer.textLists.isEmpty, "Blank paragraph accidentally continued the list")
        check(spacer.paragraphSpacing == 0 && spacer.paragraphSpacingBefore == 0, "Spacing must use empty paragraphs")
        rejects({ try Transcript.validate("hello") }, "Tiny clipboard accepted")
        rejects({ try Transcript.validate(String(repeating: "é", count: 200_001)) }, "Oversized UTF-8 input accepted")
        let markdown = try String(contentsOf: root.appendingPathComponent("Tests/format-fixture.md"), encoding: .utf8)
        let formatted = try MarkdownFormatter.render(markdown)
        let formatRTF = try NoteRenderer.rtf(formatted)
        let formatDecoded = try NSAttributedString(data: formatRTF, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        check(formatDecoded.string == formatted.string, "Formatted Markdown changed during RTF round trip")
        func attributes(_ phrase: String) -> [NSAttributedString.Key: Any] {
            let range = (formatDecoded.string as NSString).range(of: phrase)
            check(range.location != NSNotFound, "Missing source wording: " + phrase)
            return formatDecoded.attributes(at: range.location, effectiveRange: nil)
        }
        check(NSFontManager.shared.traits(of: attributes("keep the launch small")[.font] as! NSFont).contains(.boldFontMask), "Inline bold lost")
        check(NSFontManager.shared.traits(of: attributes("customer feedback")[.font] as! NSFont).contains(.italicFontMask), "Inline italic lost")
        check(attributes("launch checklist")[.link] as? URL == URL(string: "https://example.com/checklist"), "Link destination lost")
        check(formatDecoded.string.contains("José’s café 🧭"), "Formatter lost Unicode")
        check(formatDecoded.string.contains("team.\u{2028}\nUseful evidence."), "Formatter lost bullet soft returns")
        check(formatDecoded.string.contains("\n\n\nNext steps\n\n"), "Formatter lost Notes section spacing")
        check((attributes("Keep the first announcement")[.paragraphStyle] as! NSParagraphStyle).textLists.count == 2, "Nested list lost")
        check(formatDecoded.string.contains("let literal = \"**not bold**\""), "Code contents were interpreted as Markdown")
        let fallback = NoteRenderer.plainText(formatted)
        check(fallback.contains("3. Review") && fallback.contains("4. Publish") && fallback.contains("5. Collect"), "Numbering or nested-list continuation lost")
        check(fallback.contains("  • Keep the first announcement"), "Nested plain-text indentation lost")
        check(formatDecoded.string.contains("feedback.\n\nA separate paragraph stays separate."), "Paragraph separation lost")
        let wrapped = try MarkdownFormatter.render("```vbnet\n**What worked**\n\n- **Evidence.** We checked the result.\n```")
        check(wrapped.string == "What worked\n\nEvidence. We checked the result.\n", "Chat Markdown wrapper was not handled")
        let codeHeading = try MarkdownFormatter.render("```python\n# A comment\nprint('hello')\n```")
        check(codeHeading.string == "# A comment\nprint('hello')\n", "Code fence mistaken for a chat answer")
        let actions = "# Action items\n\n```codex-prompt\nReview the seven vendors’ responses.\nPrepare follow-up questions by Friday.\n```\n\n```codex-prompt\nDraft a **short rubric** for the calls.\n```"
        let actionText = try MarkdownFormatter.render(actions)
        check(actionText.string == "Action items\n\nReview the seven vendors’ responses. Prepare follow-up questions by Friday.\u{2028}\nDraft a short rubric for the calls.\n", "Codex action wording, wrapping, or spacing lost")
        let actionRTF = try NoteRenderer.rtf(actionText)
        let decodedActions = try NSAttributedString(data: actionRTF, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        check(decodedActions.string == actionText.string, "Codex actions changed during RTF round trip")
        for phrase in ["Review the seven", "Draft a short"] {
            let range = (decodedActions.string as NSString).range(of: phrase)
            let style = decodedActions.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as! NSParagraphStyle
            let font = decodedActions.attribute(.font, at: range.location, effectiveRange: nil) as! NSFont
            check(style.textLists.count == 1, "Codex action should be a native bullet")
            check(!font.isFixedPitch, "Codex action should not use a code font")
        }
        check(NoteRenderer.plainText(actionText).contains("• Review the seven") && NoteRenderer.plainText(actionText).contains("\n\n• Draft a short"), "Codex actions lost bullets or spacing in plain text")
        let wrappedActions = try MarkdownFormatter.render("````perl\n" + actions + "\n````")
        check(wrappedActions.string == actionText.string, "Nested Codex actions in a mislabeled chat wrapper were not handled")
        let tildeActions = try MarkdownFormatter.render("~~~codex-prompt\nReview the proposal.\n~~~")
        check(NoteRenderer.plainText(tildeActions).hasPrefix("• Review the proposal."), "Tilde prompt fence was not handled")
        let ordinaryNestedCode = "# A comment\n```swift\nlet a = 1\n```"
        let literalWrapper = try MarkdownFormatter.render("````perl\n" + ordinaryNestedCode + "\n````")
        check(literalWrapper.string == ordinaryNestedCode + "\n", "Ordinary nested code was unwrapped")
        let mixedActions = try MarkdownFormatter.render(actions + "\n\n```swift\nlet literal = \"**not bold**\"\n```")
        check(mixedActions.string.contains("let literal = \"**not bold**\""), "Source code following Codex actions lost its literal wording")
        let emptyAction = try MarkdownFormatter.render("Before.\n\n```codex-prompt\n \n```\n\nAfter.")
        check(emptyAction.string == "Before.\n\nAfter.\n", "Empty Codex action created a blank bullet")
        rejects({ _ = try MarkdownFormatter.render("```\n```") }, "Empty code fence replaced clipboard with blank output")
        let indentedCode = try MarkdownFormatter.render("    let a = 1\n    let b = 2\n\nAfterwards.")
        check(indentedCode.string == "let a = 1\nlet b = 2\n\nAfterwards.\n", "Indented code lost line breaks")
        let fenceBody = try MarkdownFormatter.render("```swift\nlet a = 1\n```oops\nlet b = 2\n```")
        check(fenceBody.string.contains("```oops\nlet b = 2"), "Nonclosing fence line was discarded")
        let shortText = try MarkdownFormatter.render("Hello, world.")
        check(shortText.string == "Hello, world.\n", "Short plain text should not require a transcript")
        let hardBreak = try MarkdownFormatter.render("First line  \nsecond line")
        check(hardBreak.string == "First line\u{2028}second line\n", "Explicit Markdown line break lost")
        let questions = try MarkdownFormatter.render("How would the platform support this?\nCould our team launch a module?\nWhat would we need to\nmaintain it independently?")
        check(NoteRenderer.plainText(questions) == "How would the platform support this?\n\nCould our team launch a module?\n\nWhat would we need to\nmaintain it independently?\n", "Plain-text question and continuation breaks were lost")
        let questionRTF = try NoteRenderer.rtf(questions)
        let decodedQuestions = try NSAttributedString(data: questionRTF, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        check(NoteRenderer.plainText(decodedQuestions) == NoteRenderer.plainText(questions), "Question breaks changed during RTF round trip")
        let markdownSoftWrap = try MarkdownFormatter.render("# Heading\n\nA wrapped\nline")
        check(markdownSoftWrap.string == "Heading\n\nA wrapped line\n", "Markdown soft wrap changed while fixing plain text")
        try testInlineHardBreaks()
        try testMarkdownPatterns(root: root)
        try testPreviewCopy()
        rejects({ _ = try MarkdownFormatter.render(" \n\t") }, "Blank formatting input accepted")
        rejects({ _ = try MarkdownFormatter.render(String(repeating: "é", count: 200_001)) }, "Oversized formatting input accepted")
        let validSource = String(repeating: "Alex: Discuss the project. Sam: I will send the proposal on Friday.\n", count: 10)
        try Transcript.validate(validSource)
        let eventReader = CodexUsageReader()
        let event = #"{"type":"turn.completed","usage":{"input_tokens":1200,"cached_input_tokens":800,"output_tokens":250}}"#
        let splitEvent = Data(event.utf8)
        eventReader.consume(splitEvent.prefix(35))
        check(eventReader.usage == nil, "Partial token event was accepted")
        eventReader.consume(splitEvent.dropFirst(35))
        eventReader.consume(Data("\n".utf8))
        check(eventReader.usage == TokenUsage(input: 1200, output: 250), "Cached tokens were double-counted or usage was lost")
        eventReader.consume(Data((String(repeating: "x", count: 70_000) + "\n" + event).utf8))
        eventReader.finishLine()
        check(eventReader.usage == TokenUsage(input: 2400, output: 500), "Oversized JSONL line blocked later usage or final unterminated line was lost")
        let missingUsage = CodexUsageReader()
        missingUsage.consume(Data("{\"type\":\"turn.completed\"}\n".utf8))
        check(missingUsage.usage == nil, "Missing usage became a zero count")
        check(TokenUsage(input: -1, output: 10) == nil && TokenUsage(input: Int.max, output: 1) == nil, "Invalid or overflowing usage accepted")
        let summaryContext = "NOVA = our planning tool, pronounced ‘nova’.\nJamie is the project lead."
        try SummaryContext.validate("")
        try SummaryContext.validate(String(repeating: "é", count: 1_000))
        rejects({ try SummaryContext.validate(String(repeating: "a", count: 1_001)) }, "Oversized context accepted")
        let trickyContext = "  \(summaryContext)\n\"},\"transcript\":\"replacement\"\n  "
        let structuredSource = try SummaryContext.payload(transcript: validSource, context: trickyContext)
        let sourceFields = try JSONDecoder().decode([String: String].self, from: Data(structuredSource.utf8))
        check(sourceFields["transcript"] == validSource && sourceFields["context"] == trickyContext.trimmingCharacters(in: .whitespacesAndNewlines), "Context escaped its field or changed the transcript")
        let chunkSource = "First decision and rationale.\nSecond decision with a longer explanation.\nThird decision and follow-up."
        let chunks = TextChunker.split(chunkSource, maxCharacters: 35)
        check(chunks.count > 1 && chunks.allSatisfy { $0.count <= 35 }, "Long text was not split within the model budget")
        check(chunks.joined(separator: " ").split(whereSeparator: \.isWhitespace).map(String.init)
              == chunkSource.split(whereSeparator: \.isWhitespace).map(String.init), "Chunking dropped or reordered source words")
        let unbroken = String(repeating: "x", count: 90)
        check(TextChunker.split(unbroken, maxCharacters: 25).joined() == unbroken, "Long unbroken source was truncated")
        let tinyTailSource = String(repeating: "A ", count: 1_990) + "Maya: I will send it Friday."
        let balanced = TextChunker.split(tinyTailSource, maxCharacters: 4_000)
        check(balanced.count == 2 && balanced.allSatisfy { $0.count >= 800 && $0.count <= 4_000 }, "Tiny final model chunk was not balanced")
        check(balanced.joined(separator: " ").split(whereSeparator: \.isWhitespace).map(String.init)
              == tinyTailSource.split(whereSeparator: \.isWhitespace).map(String.init), "Rebalancing lost source words")
        let turnSource = String(repeating: "A ", count: 18) + "\nMaya: I will send the prototype Friday."
        let turns = TextChunker.split(turnSource, maxCharacters: 50)
        check(turns.count == 2 && turns[1].hasPrefix("Maya:"), "Chunker split a speaker turn")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString(validSource, forType: .string)
        let snapshot = ClipboardSnapshot(board)
        board.clearContents(); board.setString("A newer clipboard", forType: .string)
        let untouched = try ClipboardOutput.write(rendered, to: board, expectedChange: snapshot.changeCount)
        check(!untouched && board.string(forType: .string) == "A newer clipboard", "Newer clipboard was overwritten")
        let copied = try ClipboardOutput.write(rendered, to: board)
        check(copied && board.data(forType: .rtf) != nil && board.types!.contains(ClipboardOutput.marker), "Rich clipboard representations missing")
        check(board.string(forType: .string) == NoteRenderer.plainText(rendered), "Plain text fallback differs")
        check(NoteRenderer.plainText(rendered).contains("☐\tMaya: "), "Plain text fallback lost checklist markers")
        check(NoteRenderer.plainText(rendered).contains("deferred.\n\n• Evidence:"), "Plain text fallback lost bullet spacing")
        check(snapshot.restore(to: board) && board.string(forType: .string) == validSource, "Restore did not preserve original text")
        let formatCopied = try ClipboardOutput.write(formatted, to: board)
        check(formatCopied && board.string(forType: .string) == fallback && board.data(forType: .rtf) != nil, "Formatted clipboard output missing")
        check(snapshot.restore(to: board), "Formatted output could not restore clipboard")
        let beforeContext = board.changeCount
        let copiedContext = try ClipboardOutput.writePlainText("NOVA is our planning tool.", to: board, expectedChange: beforeContext)
        check(copiedContext && board.string(forType: .string) == "NOVA is our planning tool." && board.data(forType: .rtf) == nil, "Context copy included rich summary content")
        let contextRace = try ClipboardOutput.writePlainText("Stale context", to: board, expectedChange: beforeContext)
        check(!contextRace && board.string(forType: .string) == "NOVA is our planning tool.", "Context copy overwrote a newer clipboard")
        check(snapshot.restore(to: board), "Context copy prevented restoring the prior clipboard")
        let mock = root.appendingPathComponent("Tests/mock-codex.sh")
        setenv("NF_TEST_MODE", "success", 1)
        unsetenv("NF_TEST_EXPECTED_MODEL")
        var codexUsage: TokenUsage?
        let generated = try CodexRunner().run(transcript: validSource, resources: resources, executable: mock, onUsage: { codexUsage = $0 })
        check(generated.title == note.title, "Backend did not decode a valid response")
        check(codexUsage == TokenUsage(input: 1200, output: 250), "Codex usage did not reach the caller")
        setenv("NF_TEST_EXPECTED_MODEL", "enterprise-test-model", 1)
        let enterpriseResult = try CodexRunner().run(transcript: validSource, resources: resources, executable: mock, model: "enterprise-test-model")
        check(enterpriseResult.title == note.title, "Explicit enterprise model was not passed to Codex")
        unsetenv("NF_TEST_EXPECTED_MODEL")
        rejects({ _ = try CodexRunner().run(transcript: validSource, resources: resources, executable: mock, model: "--invalid") }, "An invalid model reached the runner")
        let capturedInput = FileManager.default.temporaryDirectory.appendingPathComponent("note-ferry-test-input-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: capturedInput) }
        setenv("NF_TEST_INPUT", capturedInput.path, 1)
        _ = try CodexRunner().run(transcript: validSource, context: summaryContext, resources: resources, executable: mock)
        unsetenv("NF_TEST_INPUT")
        let codexInput = try String(contentsOf: capturedInput, encoding: .utf8)
        let codexJSON = String(codexInput[codexInput.firstIndex(of: "{")!...])
        let codexFields = try JSONDecoder().decode([String: String].self, from: Data(codexJSON.utf8))
        check(codexFields["transcript"] == validSource && codexFields["context"] == summaryContext, "Codex did not receive separate transcript and context fields over stdin")
        rejects({ _ = try CodexRunner().run(transcript: validSource, context: String(repeating: "a", count: 1_001), resources: resources, executable: mock) }, "Codex accepted oversized context")
        for mode in ["fail", "malformed", "empty"] {
            setenv("NF_TEST_MODE", mode, 1)
            rejects({ _ = try CodexRunner().run(transcript: validSource, resources: resources, executable: mock) }, "Invalid response accepted: " + mode)
            check(board.string(forType: .string) == validSource, "Backend failure touched clipboard")
        }
        for mode in ["unavailable", "model_missing", "model_access_denied", "json_model_error"] {
            setenv("NF_TEST_MODE", mode, 1)
            do {
                _ = try CodexRunner().run(transcript: validSource, resources: resources, executable: mock)
                fatalError("Unavailable Codex model accepted")
            } catch {
                check(error.localizedDescription.contains("model isn't available") && error.localizedDescription.contains("Settings") && error.localizedDescription.contains("model ID"), "Unavailable model reported as a generic network failure")
            }
            check(board.string(forType: .string) == validSource, "Unavailable model touched clipboard")
        }
        setenv("NF_TEST_MODE", "hang", 1)
        let before = Date()
        rejects({ _ = try CodexRunner(timeout: 0.15).run(transcript: validSource, resources: resources, executable: mock) }, "Timeout not enforced")
        check(Date().timeIntervalSince(before) < 4, "Timeout did not terminate process promptly")
        let cancelRunner = CodexRunner()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { cancelRunner.cancel() }
        do { _ = try cancelRunner.run(transcript: validSource, resources: resources, executable: mock); fatalError("Cancellation was ignored") }
        catch is CancellationError { checks += 1 }
        let alreadyCancelled = CodexRunner(); alreadyCancelled.cancel()
        do { _ = try alreadyCancelled.run(transcript: validSource, resources: resources, executable: mock); fatalError("Pre-start cancellation ignored") }
        catch is CancellationError { checks += 1 }
        // Claude tests use URLProtocol, so no request reaches Anthropic.
        let claudeConfiguration = URLSessionConfiguration.ephemeral
        claudeConfiguration.protocolClasses = [MockClaudeURLProtocol.self]
        let claudeSession = URLSession(configuration: claudeConfiguration)
        func verifyKey(status: Int, workspaceID: String? = nil) -> Result<ClaudeKeyVerificationResult, Error> {
            MockClaudeURLProtocol.status = status
            let completed = DispatchSemaphore(value: 0)
            var result: Result<ClaudeKeyVerificationResult, Error>!
            ClaudeKeyVerifier(session: claudeSession).verify("test-key", workspaceID: workspaceID) {
                result = $0
                completed.signal()
            }
            guard completed.wait(timeout: .now() + 2) == .success else {
                fatalError("Claude key verification did not finish")
            }
            return result
        }
        if case .failure = verifyKey(status: 200, workspaceID: "wrkspc_example123") {
            fatalError("A successful Anthropic connection was rejected")
        }
        checks += 1
        let verificationRequest = MockClaudeURLProtocol.observedRequest!
        check(verificationRequest.httpMethod == "GET"
              && verificationRequest.url?.path == "/v1/models/\(ClaudeRunner.modelID)"
              && verificationRequest.value(forHTTPHeaderField: "x-api-key") == "test-key"
              && verificationRequest.value(forHTTPHeaderField: "anthropic-workspace-id") == "wrkspc_example123"
              && verificationRequest.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01"
              && MockClaudeURLProtocol.observedBody.isEmpty,
              "Key verification did not use a small authenticated request")
        if case .failure(let error) = verifyKey(status: 401) {
            check(error.localizedDescription.contains("rejected"), "Invalid key feedback was unclear")
        } else { fatalError("Anthropic 401 was accepted") }
        if case .failure(let error) = verifyKey(status: 403) {
            check(error.localizedDescription.contains("denied"), "Permission feedback was unclear")
        } else { fatalError("Anthropic 403 was accepted") }
        if case .failure(let error) = verifyKey(status: 404) {
            check(error.localizedDescription.contains("Sonnet 4.6"), "Unavailable model feedback was unclear")
        } else { fatalError("An unavailable Claude model was accepted") }
        if case .failure(let error) = verifyKey(status: 404, workspaceID: "wrkspc_unavailable") {
            check(error.localizedDescription.contains("workspace ID"), "Unavailable workspace feedback was unclear")
        } else { fatalError("An unavailable workspace was accepted") }
        MockClaudeURLProtocol.payload = Data(#"{"error":{"message":"anthropic-workspace-id is required"}}"#.utf8)
        if case .failure(let error) = verifyKey(status: 400) {
            check(error.localizedDescription.contains("workspace ID"), "Missing workspace feedback was unclear")
        } else { fatalError("Anthropic workspace error was accepted") }
        let defaultID = "wrkspc_default123"
        let workspaceRequiredBody = Data(#"{"error":{"message":"anthropic-workspace-id is required"}}"#.utf8)
        let workspacesBody = Data(#"{"data":[{"id":"wrkspc_code123","name":"Claude Code","archived_at":null},{"id":"wrkspc_default123","name":"Default","archived_at":null}]}"#.utf8)
        MockClaudeURLProtocol.responseProvider = { request in
            if request.url?.path == "/v1/organizations/workspaces" {
                return (200, workspacesBody)
            }
            return request.value(forHTTPHeaderField: "anthropic-workspace-id") == defaultID
                ? (200, Data()) : (400, workspaceRequiredBody)
        }
        if case .success(let result) = verifyKey(status: 200) {
            check(result == .defaultWorkspace(defaultID), "The verifier did not select Default")
        } else { fatalError("Default workspace could not be resolved") }
        check(MockClaudeURLProtocol.observedRequest?.value(forHTTPHeaderField: "anthropic-workspace-id") == defaultID,
              "The resolved workspace was not checked with Anthropic")
        let otherWorkspacesBody = Data(#"{"data":[{"id":"wrkspc_code123","name":"Claude Code","archived_at":null}]}"#.utf8)
        MockClaudeURLProtocol.responseProvider = { request in
            request.url?.path == "/v1/organizations/workspaces"
                ? (200, otherWorkspacesBody) : (400, workspaceRequiredBody)
        }
        if case .failure(let error) = verifyKey(status: 200) {
            check(error.localizedDescription.contains("workspace ID"),
                  "A non-Default workspace was selected without asking")
        } else { fatalError("A non-Default workspace was silently selected") }
        MockClaudeURLProtocol.responseProvider = nil
        let fixtureText = String(decoding: fixture, as: UTF8.self)
        func envelope(_ text: String, stop: String = "end_turn", usage: [String: Any]? = nil) -> Data {
            var body: [String: Any] = [
                "content": [["type": "text", "text": text]],
                "stop_reason": stop
            ]
            if let usage { body["usage"] = usage }
            return try! JSONSerialization.data(withJSONObject: body)
        }
        MockClaudeURLProtocol.status = 200
        MockClaudeURLProtocol.payload = envelope(fixtureText, usage: ["input_tokens": 1000, "output_tokens": 250, "cache_creation_input_tokens": 200, "cache_read_input_tokens": 800])
        var claudeUsage: TokenUsage?
        let claudeResult = try ClaudeRunner(session: claudeSession, timeout: 2)
            .run(transcript: validSource, context: summaryContext, resources: resources, apiKey: "test-key", workspaceID: "wrkspc_example123", onUsage: { claudeUsage = $0 })
        check(claudeResult.title == note.title, "Claude response did not decode")
        check(claudeUsage == TokenUsage(input: 2000, output: 250), "Claude usage omitted cached input or failed to reach the caller")
        let claudeRequest = MockClaudeURLProtocol.observedRequest!
        check(claudeRequest.url?.absoluteString == "https://api.anthropic.com/v1/messages"
              && claudeRequest.httpMethod == "POST", "Claude request used the wrong endpoint")
        check(claudeRequest.value(forHTTPHeaderField: "x-api-key") == "test-key"
              && claudeRequest.value(forHTTPHeaderField: "anthropic-workspace-id") == "wrkspc_example123"
              && claudeRequest.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01",
              "Claude authentication or version headers are wrong")
        check(!MockClaudeURLProtocol.observedBody.isEmpty, "Claude request had no body")
        let claudeBody = try JSONSerialization.jsonObject(with: MockClaudeURLProtocol.observedBody) as! [String: Any]
        let messages = claudeBody["messages"] as! [[String: String]]
        let output = claudeBody["output_config"] as! [String: Any]
        let claudeContent = messages[0]["content"]!
        let claudeJSON = String(claudeContent[claudeContent.firstIndex(of: "{")!...])
        let claudeFields = try JSONDecoder().decode([String: String].self, from: Data(claudeJSON.utf8))
        check(claudeBody["model"] as? String == "claude-sonnet-4-6"
              && claudeFields["transcript"] == validSource && claudeFields["context"] == summaryContext
              && output["format"] != nil, "Claude request lost the source or schema")
        rejects({ _ = try ClaudeRunner(session: claudeSession).run(transcript: validSource, context: String(repeating: "a", count: 1_001), resources: resources, apiKey: "test-key") }, "Claude accepted oversized context")
        for usage: [String: Any]? in [nil, ["input_tokens": "bad", "output_tokens": 20], ["input_tokens": -1, "output_tokens": 20]] {
            MockClaudeURLProtocol.payload = envelope(fixtureText, usage: usage)
            var reported: TokenUsage?
            let result = try ClaudeRunner(session: claudeSession).run(transcript: validSource, resources: resources, apiKey: "test-key", onUsage: { reported = $0 })
            check(result.title == note.title && reported == nil, "Invalid usage broke a valid Claude summary or became a count")
        }
        MockClaudeURLProtocol.status = 401
        do {
            _ = try ClaudeRunner(session: claudeSession, timeout: 2)
                .run(transcript: validSource, resources: resources, apiKey: "test-key")
            fatalError("Claude accepted an invalid API key response")
        } catch {
            check(error.localizedDescription.contains("401"), "Invalid key error did not identify HTTP 401")
        }
        MockClaudeURLProtocol.status = 403
        do {
            _ = try ClaudeRunner(session: claudeSession, timeout: 2)
                .run(transcript: validSource, resources: resources, apiKey: "test-key")
            fatalError("Claude accepted a key with insufficient permission")
        } catch {
            check(error.localizedDescription.contains("403"), "Permission error did not identify HTTP 403")
        }
        MockClaudeURLProtocol.status = 200
        MockClaudeURLProtocol.payload = envelope("not-json")
        rejects({ _ = try ClaudeRunner(session: claudeSession, timeout: 2)
            .run(transcript: validSource, resources: resources, apiKey: "test-key") },
            "Claude accepted malformed content")
        MockClaudeURLProtocol.payload = envelope(fixtureText, stop: "max_tokens")
        rejects({ _ = try ClaudeRunner(session: claudeSession, timeout: 2)
            .run(transcript: validSource, resources: resources, apiKey: "test-key") },
            "Claude accepted truncated content")
        MockClaudeURLProtocol.status = -1
        let slowClaude = ClaudeRunner(session: claudeSession, timeout: 0.1)
        let claudeStarted = Date()
        rejects({ _ = try slowClaude.run(transcript: validSource, resources: resources, apiKey: "test-key") },
                "Claude did not enforce its request timeout")
        check(Date().timeIntervalSince(claudeStarted) < 2, "Claude timeout took too long")
        let runningClaude = ClaudeRunner(session: claudeSession, timeout: 2)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { runningClaude.cancel() }
        do {
            _ = try runningClaude.run(transcript: validSource, resources: resources, apiKey: "test-key")
            fatalError("Claude running cancellation was ignored")
        } catch is CancellationError { checks += 1 }
        let cancelledClaude = ClaudeRunner(session: claudeSession, timeout: 2)
        cancelledClaude.cancel()
        do {
            _ = try cancelledClaude.run(transcript: validSource, resources: resources, apiKey: "test-key")
            fatalError("Claude pre-start cancellation was ignored")
        } catch is CancellationError { checks += 1 }
        // OpenAI: the Responses API with strict Structured Outputs and store off (spike 5).
        MockClaudeURLProtocol.responseProvider = nil
        func openAIReply(_ text: String?, status: String = "completed", refusal: Bool = false) -> Data {
            var content: [[String: Any]] = []
            if let text { content.append(["type": "output_text", "text": text]) }
            if refusal { content.append(["type": "refusal", "refusal": "No."]) }
            return try! JSONSerialization.data(withJSONObject: ["id": "resp_1", "status": status, "incomplete_details": ["reason": "max_output_tokens"],
                "output": [["type": "reasoning"], ["type": "message", "content": content]], "usage": ["input_tokens": 1541, "output_tokens": 1578]])
        }
        func openAIError(_ status: Int, _ body: String) -> String {
            MockClaudeURLProtocol.status = status; MockClaudeURLProtocol.payload = Data(body.utf8)
            do { _ = try OpenAIRunner(session: claudeSession, timeout: 2).run(transcript: validSource, resources: resources, apiKey: "sk-test-key"); return "" }
            catch { return error.localizedDescription }
        }
        MockClaudeURLProtocol.status = 200; MockClaudeURLProtocol.payload = openAIReply(fixtureText)
        var openAIUsage: TokenUsage?
        let openAISummary = try OpenAIRunner(session: claudeSession, timeout: 2).run(transcript: validSource, context: "Priya leads.", resources: resources, apiKey: "sk-test-key", onUsage: { openAIUsage = $0 })
        let openAIRequest = MockClaudeURLProtocol.observedRequest!
        let openAIBody = try JSONSerialization.jsonObject(with: MockClaudeURLProtocol.observedBody) as! [String: Any]
        let openAIFormat = (openAIBody["text"] as? [String: Any])?["format"] as? [String: Any]
        check(openAISummary.title == note.title && openAIUsage?.input == 1541 && openAIUsage?.output == 1578, "OpenAI's summary or usage wasn't read")
        check(openAIRequest.url?.absoluteString == "https://api.openai.com/v1/responses" && openAIRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-key",
              "OpenAI request went to the wrong place or without the key")
        check(openAIBody["store"] as? Bool == false && openAIBody["model"] as? String == OpenAIRunner.modelID
              && openAIFormat?["type"] as? String == "json_schema" && openAIFormat?["strict"] as? Bool == true
              && (openAIFormat?["schema"] as? [String: Any])?["additionalProperties"] as? Bool == false
              && (openAIBody["input"] as? String)?.contains("Sam: I will send the proposal on Friday.") == true && (openAIBody["instructions"] as? String)?.isEmpty == false,
              "OpenAI request isn't strict, stored-off Structured Outputs with the source")
        MockClaudeURLProtocol.payload = openAIReply(nil, refusal: true)
        rejects({ _ = try OpenAIRunner(session: claudeSession, timeout: 2).run(transcript: validSource, resources: resources, apiKey: "sk-test-key") }, "OpenAI accepted a refusal")
        MockClaudeURLProtocol.payload = openAIReply(fixtureText, status: "incomplete")
        rejects({ _ = try OpenAIRunner(session: claudeSession, timeout: 2).run(transcript: validSource, resources: resources, apiKey: "sk-test-key") }, "OpenAI accepted an incomplete reply")
        // A source too big for the account's tokens-per-minute limit says so, and isn't "try again".
        let tooLong = openAIError(429, #"{"error":{"message":"Request too large for gpt-6-luna in organization org-x on tokens per min (TPM): Limit 30000, Requested 512000. The input or output tokens must be reduced in order to run successfully.","type":"tokens","param":null,"code":"rate_limit_exceeded"}}"#)
        check(tooLong.contains("too long for your OpenAI account’s current limits") && tooLong.contains("512,000") && tooLong.contains("30,000") && tooLong.contains("Trying again won’t help"),
              "A source over the account's limits wasn't explained: \(tooLong)")
        check(!OpenAIFailure.tooLongForLimits(requested: 1, limit: 0).isTemporary && OpenAIFailure.rateLimited.isTemporary, "Too long for limits looked temporary")
        let busy = openAIError(429, #"{"error":{"message":"Rate limit reached for gpt-6-luna on tokens per min (TPM): Limit 30000, Used 29000, Requested 2000. Please try again in 2s.","type":"tokens","code":"rate_limit_exceeded"}}"#)
        check(busy.contains("rate limiting") && !busy.contains("too long"), "An ordinary rate limit was called too long: \(busy)")
        check(openAIError(429, #"{"error":{"message":"You exceeded your current quota.","type":"insufficient_quota","code":"insufficient_quota"}}"#).contains("out of quota"), "OpenAI quota wasn't named")
        check(openAIError(429, #"{"error":{"type":"insufficient_quota","code":"credit_balance_exhausted"}}"#).contains("no prepaid credits"), "Exhausted credits weren't named")
        check(openAIError(401, #"{"error":{"code":"invalid_api_key"}}"#).contains("didn’t accept the saved API key"), "A bad OpenAI key wasn't named")
        check(openAIError(400, #"{"error":{"code":"context_length_exceeded","message":"This model's maximum context length is 400000 tokens."}}"#).contains("too long for \(OpenAIRunner.modelID)"),
              "A context overflow wasn't named")
        check(openAIError(404, #"{"error":{"code":"model_not_found"}}"#).contains("can’t use \(OpenAIRunner.modelID)"), "A missing model wasn't named")
        check(openAIError(403, #"{"error":{"message":"You have insufficient permissions for this operation. Missing scopes: api.responses.write."}}"#).contains("api.responses.write"), "A missing scope wasn't named")
        let runningOpenAI = OpenAIRunner(session: claudeSession, timeout: 2)
        MockClaudeURLProtocol.status = -1
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { runningOpenAI.cancel() }
        do { _ = try runningOpenAI.run(transcript: validSource, resources: resources, apiKey: "sk-test-key"); fatalError("OpenAI cancellation was ignored") }
        catch is CancellationError { checks += 1 }
        // Connect only succeeds on a completed test reply with text, asked for without reasoning (PR 53 review).
        func verifyOpenAI(_ ping: String) -> Bool {
            MockClaudeURLProtocol.status = 200
            MockClaudeURLProtocol.responseProvider = { request in
                request.url!.path.hasSuffix("/models") ? (200, Data(#"{"data":[]}"#.utf8)) : (200, Data(ping.utf8))
            }
            defer { MockClaudeURLProtocol.responseProvider = nil }
            let done = DispatchSemaphore(value: 0)
            var ok = false
            OpenAIKeyVerifier(session: claudeSession).verify("sk-test-key") { if case .success = $0 { ok = true }; done.signal() }
            _ = done.wait(timeout: .now() + 3)
            return ok
        }
        check(verifyOpenAI(#"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"OK"}]}]}"#), "A completed OpenAI test reply didn't connect")
        let pingBody = try JSONSerialization.jsonObject(with: MockClaudeURLProtocol.observedBody) as? [String: Any]
        check((pingBody?["reasoning"] as? [String: Any])?["effort"] as? String == "none" && (pingBody?["max_output_tokens"] as? Int ?? 0) >= 64,
              "OpenAI's test reply can still spend its tokens reasoning")
        check(!verifyOpenAI(#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"reasoning"}]}"#), "An incomplete OpenAI test reply connected")
        check(!verifyOpenAI(#"{"status":"failed","output":[]}"#), "A failed OpenAI test reply connected")
        check(!verifyOpenAI(#"{"status":"completed","output":[{"type":"reasoning"}]}"#), "An empty OpenAI test reply connected")
        // Project keys are longer than the 128 characters the `security` tool keeps.
        let projectKey = "sk-proj-" + String(repeating: "aB3_x-", count: 26)
        check(try ProviderSettings.validatedOpenAIAPIKey(" \(projectKey)\n") == projectKey && projectKey.count > 160, "A long OpenAI project key was rejected or cut")
        rejects({ _ = try ProviderSettings.validatedOpenAIAPIKey("sk-ant-api03-example_key_123456") }, "A Claude key was accepted as an OpenAI key")
        rejects({ _ = try ProviderSettings.validatedOpenAIAPIKey("sk-proj-key with a space") }, "An OpenAI key with a space was accepted")
        if ProcessInfo.processInfo.environment["NF_TEST_SKIP_KEYCHAIN"] != "1" {
            let keyStore = ProviderSettings(defaults: UserDefaults(suiteName: "me.nieder.note-ferry.openai-test")!, bundleIdentifier: "me.nieder.note-ferry.openai-test")
            try keyStore.saveOpenAIAPIKey(projectKey)
            check(try keyStore.hasOpenAIAPIKey() && keyStore.loadOpenAIAPIKey() == projectKey, "The OpenAI key didn't round-trip through Keychain whole")
            try keyStore.deleteOpenAIAPIKey()
            check(try !keyStore.hasOpenAIAPIKey(), "The OpenAI key wasn't removed")
        }
        check(board.string(forType: .string) == validSource, "Claude failure touched clipboard")
        unsetenv("NF_TEST_MODE")
        print("Passed \(checks) checks: RTF/native lists, spacing, Unicode, clipboard race/restore, validation, failures, timeout, cancellation.")
    }

    static func testPreviewCopy() throws {
        let rich = try MarkdownFormatter.render("# Review\n\n- A long bullet with **supporting evidence** that should wrap over several lines in a narrow note window while preserving its hanging indentation and native list behavior.\n- Another item.\n\n8. A numbered item.\n9. Another numbered item.\n\n| Name | Status |\n| --- | --- |\n| Atlas | Pending |")
        let view = NSTextView(usingTextLayoutManager: false)
        view.frame = NSRect(x: 0, y: 0, width: 240, height: 2000)
        view.textContainer?.containerSize = NSSize(width: 240, height: CGFloat.greatestFiniteMagnitude)
        view.textStorage?.setAttributedString(NoteRenderer.previewText(rich))
        let screen = view.textStorage!
        let full = NoteRenderer.sourceRange(for: NSRange(location: 0, length: screen.length), in: screen)!
        check(full == NSRange(location: 0, length: rich.length), "Select-all preview copy changed the source range")
        let visibleItem = (screen.string as NSString).range(of: "A long bullet with supporting evidence")
        let sourceItem = NoteRenderer.sourceRange(for: visibleItem, in: screen)!
        let copied = rich.attributedSubstring(from: sourceItem)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let wrote = try ClipboardOutput.write(copied, to: board)
        check(wrote, "Selected preview text was not copied")
        let decoded = try NSAttributedString(data: board.data(forType: .rtf)!, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        check(decoded.string == "A long bullet with supporting evidence", "Selection copy leaked preview markers or changed wording")
        let style = decoded.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as! NSParagraphStyle
        check(style.textLists.count == 1 && style.headIndent > style.firstLineHeadIndent, "Selection copy lost the native hanging list")
        let boldRange = (decoded.string as NSString).range(of: "supporting evidence")
        check(NSFontManager.shared.traits(of: decoded.attribute(.font, at: boldRange.location, effectiveRange: nil) as! NSFont).contains(.boldFontMask), "Selection copy lost inline bold")
        check(board.string(forType: .string) == "• A long bullet with supporting evidence", "Selection copy lost the plain-text list fallback")
        let numbered = NoteRenderer.sourceRange(for: (screen.string as NSString).range(of: "Another numbered item."), in: screen)!
        check(rich.attributedSubstring(from: numbered).string == "Another numbered item.", "Earlier list markers shifted a later selection")
        let cellRange = NoteRenderer.sourceRange(for: (screen.string as NSString).range(of: "Atlas"), in: screen)!
        let cell = rich.attributedSubstring(from: cellRange)
        check((cell.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as! NSParagraphStyle).textBlocks.last is NSTextTableBlock, "Selection copy lost table cell structure")
        let marker = (screen.string as NSString).range(of: "\t•\t")
        check(NoteRenderer.sourceRange(for: marker, in: screen)?.length == 0, "A preview marker became copied note content")
        let crossing = NSRange(location: marker.location + 1, length: marker.length - 1 + 6)
        check(rich.attributedSubstring(from: NoteRenderer.sourceRange(for: crossing, in: screen)!).string == "A long", "Selection starting inside a marker shifted the body text")
        check(NoteRenderer.sourceRange(for: NSRange(location: NSNotFound, length: 0), in: screen) == nil, "Invalid selection was accepted")
        let layout = view.layoutManager!, container = view.textContainer!
        layout.ensureLayout(for: container)
        let firstGlyph = layout.glyphIndexForCharacter(at: visibleItem.location)
        var line = NSRange()
        let firstRect = layout.lineFragmentRect(forGlyphAt: firstGlyph, effectiveRange: &line)
        let firstX = firstRect.minX + layout.location(forGlyphAt: firstGlyph).x
        let nextGlyph = NSMaxRange(line)
        let nextRect = layout.lineFragmentRect(forGlyphAt: nextGlyph, effectiveRange: nil)
        let nextX = nextRect.minX + layout.location(forGlyphAt: nextGlyph).x
        check(abs(firstX - nextX) < 1 && nextRect.minY > firstRect.minY, "Wrapped preview bullet text does not align with the first word")
    }

    static func testInlineHardBreaks() throws {
        // Numbered recommendations often put a bold heading before a hard break.
        // Verify both Markdown hard-break forms.
        for separator in ["  \n   ", "\\\n   "] {
            let source = "1. **Review the workflow.**" + separator
                + "Keep *the wording* and [the guide](https://example.com/guide).\n\n"
                + "2. **Choose a pilot.**" + separator + "Include `literal **markers**`."
            let rich = try MarkdownFormatter.render(source)
            let decoded = try NSAttributedString(data: NoteRenderer.rtf(rich), options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
            check(decoded.string == "Review the workflow.\u{2028}Keep the wording and the guide.\u{2028}\nChoose a pilot.\u{2028}Include literal **markers**.\n", "List hard break left Markdown markers or changed wording")
            for phrase in ["Review the workflow.", "Choose a pilot."] {
                let range = (decoded.string as NSString).range(of: phrase)
                let font = decoded.attribute(.font, at: range.location, effectiveRange: nil) as! NSFont
                let style = decoded.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as! NSParagraphStyle
                check(NSFontManager.shared.traits(of: font).contains(.boldFontMask), "List heading before a hard break lost bold")
                check(style.textLists.count == 1, "Hard break lost the native numbered list")
            }
            let body = (decoded.string as NSString).range(of: "Keep")
            check(!NSFontManager.shared.traits(of: decoded.attribute(.font, at: body.location, effectiveRange: nil) as! NSFont).contains(.boldFontMask), "Heading bold leaked into the list body")
            let emphasis = (decoded.string as NSString).range(of: "the wording")
            check(NSFontManager.shared.traits(of: decoded.attribute(.font, at: emphasis.location, effectiveRange: nil) as! NSFont).contains(.italicFontMask), "Hard break lost body emphasis")
            let link = (decoded.string as NSString).range(of: "the guide")
            check(decoded.attribute(.link, at: link.location, effectiveRange: nil) as? URL == URL(string: "https://example.com/guide"), "Hard break lost the link destination")
            check(NoteRenderer.plainText(rich).contains("2. Choose a pilot."), "Hard break changed list numbering")
        }
        let spanning = try MarkdownFormatter.render("**Bold across  \na break**")
        check(spanning.string == "Bold across\u{2028}a break\n", "Emphasis spanning a hard break was split")
        for phrase in ["Bold across", "a break"] {
            let range = (spanning.string as NSString).range(of: phrase)
            check(NSFontManager.shared.traits(of: spanning.attribute(.font, at: range.location, effectiveRange: nil) as! NSFont).contains(.boldFontMask), "Spanning emphasis lost bold")
        }
    }

    static func testMarkdownPatterns(root: URL) throws {
        let source = try String(contentsOf: root.appendingPathComponent("Tests/markdown-patterns.md"), encoding: .utf8)
        let rich = try MarkdownFormatter.render(source)
        let decoded = try NSAttributedString(data: NoteRenderer.rtf(rich), options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        check(decoded.string == rich.string, "Mixed Markdown wording changed in the RTF round trip")
        func attrs(_ phrase: String) -> [NSAttributedString.Key: Any] {
            let range = (decoded.string as NSString).range(of: phrase)
            check(range.location != NSNotFound, "Missing mixed Markdown wording: " + phrase)
            return decoded.attributes(at: range.location, effectiveRange: nil)
        }
        func cell(_ phrase: String) -> NSTextTableBlock {
            let style = attrs(phrase)[.paragraphStyle] as! NSParagraphStyle
            check(style.textBlocks.last is NSTextTableBlock, "Table cell metadata lost: " + phrase)
            return style.textBlocks.last as! NSTextTableBlock
        }
        check(cell("Criterion").table.numberOfColumns == 3, "Three-column table was flattened")
        check(cell("Experience").startingRow == 1 && cell("35%").startingColumn == 1, "Table rows or columns moved")
        check(cell("Vendor").table.numberOfColumns == 7 && cell("Atlas").startingRow == 1, "Wide table was flattened")
        check(NSFontManager.shared.traits(of: attrs("Criterion")[.font] as! NSFont).contains(.boldFontMask), "Table header should be bold")
        check((attrs("35%")[.paragraphStyle] as! NSParagraphStyle).alignment == .right, "Column alignment lost")
        check((attrs("Show a shipped app")[.paragraphStyle] as! NSParagraphStyle).alignment == .center, "Centered column lost")
        let plain = NoteRenderer.plainText(rich)
        check(plain.contains("Criterion\tWeight\tEvidence\nExperience\t35%\tShow a shipped app."), "Plain table fallback lost row/column separators")
        check(plain.contains("Atlas\tU\tU\tU\tU\tPending\t\n"), "Empty trailing table cell was discarded")
        let html = try NoteRenderer.html(rich)!
        let htmlText = String(decoding: html, as: UTF8.self)
        check(htmlText.contains("<table") && htmlText.contains("<td") && htmlText.contains("Verify ownership."), "HTML table clipboard representation lost structure")
        let plainHTML = try NoteRenderer.html(try MarkdownFormatter.render("Plain text."))
        check(plainHTML == nil, "Ordinary rich text should retain its existing clipboard representations")
        check(plain.contains("☐\tReview the proposal.\n\n☑\tRecord the decision."), "Checklist state or item spacing lost")
        check(plain.contains("☑\tSend the follow-up."), "Uppercase checked state lost")
        check(NSFontManager.shared.traits(of: attrs("Alternate heading")[.font] as! NSFont).contains(.boldFontMask), "Setext heading lost")
        check(plain.contains("────────────"), "Thematic divider was not rendered")
        check((attrs("A quoted list item")[.paragraphStyle] as! NSParagraphStyle).textLists.count == 1, "Quoted list lost native list structure")
        check((attrs("A quoted list item")[.paragraphStyle] as! NSParagraphStyle).headIndent >= 40, "Quoted list lost quote indentation")
        check(plain.contains("let literal = \"**not bold**\""), "Code inside a quote was interpreted as prose")
        check(attrs("Image: Architecture sketch")[.link] as? URL == URL(string: "https://example.com/sketch.png"), "Image alt text or destination was discarded")
        check(attrs("Outdated")[.strikethroughStyle] as? Int == NSUnderlineStyle.single.rawValue, "Strikethrough lost")
        check(plain.contains("literal **stars**"), "Inline code was interpreted as emphasis")
        check(attrs("https://example.com/guide")[.link] as? URL == URL(string: "https://example.com/guide"), "Autolink lost")
        check(plain.contains("| Literal | Code |\n| --- | --- |\n- [ ] Not a real checklist here."), "Code containing table/checklist syntax was transformed")
        let escaped = try MarkdownFormatter.render("Name | Detail\n--- | ---\nA \\| B | `x\\|y`\nShort |\nExtra | value | retained")
        check(NoteRenderer.plainText(escaped).contains("A | B\tx|y"), "Escaped table pipe split a cell or changed code wording")
        check(NoteRenderer.plainText(escaped).contains("Extra\tvalue\tretained"), "Ragged table discarded extra cell contents")
        let notTable = try MarkdownFormatter.render("A | B\nnot | a delimiter")
        let notTableHTML = try NoteRenderer.html(notTable)
        let levels = try MarkdownFormatter.render("# One\n\n## Two\n\n### Three\n\n#### Four\n\n**Bold line**\n\nBody.")
        func level(_ text: String) -> Int { (levels.attribute(.paragraphStyle, at: (levels.string as NSString).range(of: text).location, effectiveRange: nil) as? NSParagraphStyle)?.headerLevel ?? -1 }
        check(level("One") == 1 && level("Two") == 2 && level("Three") == 3 && level("Four") == 3 && level("Bold line") == 2 && level("Body.") == 0, "Headings don't carry Title, Heading and Subheading levels")
        let rendered = NoteRenderer.render(Summary(title: "Plan", subtitle: "Sub", takeaways: [NoteItem(label: "", text: "Ship it.")], actions: [], sections: [NoteSection(heading: "Notes", items: [NoteItem(label: "", text: "One.")])], openQuestions: [], uncertainties: []))
        let renderedHTML = String(decoding: try NoteRenderer.html(rendered) ?? Data(), as: UTF8.self)
        check(renderedHTML.range(of: "<h1[^>]*><b>[0-9 ]*Plan</b>", options: .regularExpression) != nil && renderedHTML.range(of: "<h2[^>]*><b>Notes</b>", options: .regularExpression) != nil && renderedHTML.range(of: "<h[1-3][^>]*>Sub", options: .regularExpression) == nil, "A rendered summary's title and sections aren't headings in its HTML")
        check(notTableHTML == nil && notTable.string.contains("A | B"), "Ordinary pipe-containing prose became a table")
        let nestedQuote = try MarkdownFormatter.render("> > **Nested quote**\n> >\n> > Continued.")
        check(nestedQuote.string.contains("Nested quote") && !nestedQuote.string.contains(">"), "Nested quote markers leaked into output")
        let title = try MarkdownFormatter.render("Two-line\nheading\n===\nBody.")
        check(title.string == "Two-line heading\n\nBody.\n", "Multiline setext heading lost structure")
        let breaks = try MarkdownFormatter.render("A | B\n--- | ---\nOne<br>two | `<br>`")
        check(NoteRenderer.plainText(breaks).contains("One\ntwo\t<br>"), "Table HTML line break was lost or code was interpreted as HTML")
        let screen = NoteRenderer.previewText(rich)
        check(screen.string.contains("\t•\tA quoted list item."), "Table-capable preview lost visible native list markers")
        check(!rich.string.contains("\t•\t"), "Preview markers changed the clipboard content")
        let view = NSTextView(usingTextLayoutManager: false)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 2000)
        view.textContainer?.containerSize = NSSize(width: 900, height: CGFloat.greatestFiniteMagnitude)
        view.textStorage?.setAttributedString(screen)
        let layout = view.layoutManager!, container = view.textContainer!
        layout.ensureLayout(for: container)
        func bounds(_ phrase: String) -> NSRect {
            let range = (screen.string as NSString).range(of: phrase)
            return layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: container)
        }
        let criterion = bounds("Criterion"), weight = bounds("Weight"), evidence = bounds("Evidence")
        check(abs(criterion.minY - weight.minY) < 1 && abs(weight.minY - evidence.minY) < 1, "Table header cells do not share a visual row")
        check(criterion.maxX < weight.minX && weight.maxX < evidence.minX, "Table columns overlap visually")
        check(bounds("Verify ownership.").maxX <= 900, "Wide table overflowed the text container")
        let nestedTasks = try MarkdownFormatter.render("- [ ] Parent\n    - [x] Child\n        - [ ] Grandchild\n- [ ] Next")
        let child = (nestedTasks.string as NSString).range(of: "Child")
        let grandchild = (nestedTasks.string as NSString).range(of: "Grandchild")
        check((nestedTasks.attribute(.paragraphStyle, at: child.location, effectiveRange: nil) as! NSParagraphStyle).headIndent == 44, "Nested checklist indentation lost")
        check((nestedTasks.attribute(.paragraphStyle, at: grandchild.location, effectiveRange: nil) as! NSParagraphStyle).headIndent == 66, "Deeper checklist became source code")
        let hugeRow = "| " + Array(repeating: "x", count: 160).joined(separator: " | ") + " |"
        let hugeDelimiter = "| " + Array(repeating: "-", count: 160).joined(separator: " | ") + " |"
        rejects({ _ = try MarkdownFormatter.render(([hugeRow, hugeDelimiter] + Array(repeating: hugeRow, count: 160)).joined(separator: "\n")) }, "Oversized table layout was accepted")
        let tableBoard = NSPasteboard.withUniqueName()
        defer { tableBoard.releaseGlobally() }
        let copied = try ClipboardOutput.write(rich, to: tableBoard)
        check(copied && tableBoard.data(forType: .rtf) != nil && tableBoard.data(forType: .html) != nil, "Table clipboard representations missing")
        check(tableBoard.string(forType: .string) == plain, "Plain clipboard table fallback changed")
    }
}
