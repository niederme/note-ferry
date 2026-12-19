import AppKit
import Sparkle

let arguments = CommandLine.arguments
let isDevelopmentBuild = Bundle.main.object(forInfoDictionaryKey: "NFDevelopmentBuild") as? Bool ?? false
if arguments.count == 4 && arguments[1] == "--summarize-file" {
    do {
        let source = try String(contentsOfFile: arguments[2], encoding: .utf8)
        let summaryDate = Date() // Captured before the model runs, so a run past midnight keeps its day.
        let summary = try CodexRunner().run(transcript: source, resources: Bundle.main.resourceURL!, model: ProviderSettings.shared.codexModel)
        let base = URL(fileURLWithPath: arguments[3])
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(summary).write(to: base.appendingPathComponent("summary.json"), options: .atomic)
        let rendered = NoteRenderer.render(summary, date: summaryDate)
        try NoteRenderer.rtf(rendered).write(to: base.appendingPathComponent("summary.rtf"), options: .atomic)
        try NoteRenderer.plainText(rendered).write(to: base.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        print("Summary, rich text, and plain text saved. Clipboard untouched.")
        exit(0)
    } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
}

if arguments.count == 4 && arguments[1] == "--format-file" {
    do {
        let source = try String(contentsOfFile: arguments[2], encoding: .utf8)
        let rendered = try MarkdownFormatter.render(source)
        let base = URL(fileURLWithPath: arguments[3])
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try NoteRenderer.rtf(rendered).write(to: base.appendingPathComponent("formatted.rtf"), options: .atomic)
        try NoteRenderer.plainText(rendered).write(to: base.appendingPathComponent("formatted.txt"), atomically: true, encoding: .utf8)
        print("Rich text and plain text saved locally. Clipboard untouched. No AI used.")
        exit(0)
    } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
}

final class TranscriptTextView: NSTextView {
    var allowsTranscriptPaste = true
    var placeholder = "Paste text here (⌘V)."
    /// Runs before a paste. Returning false cancels the paste.
    var prepareForPaste: (() -> Bool)?
    var copyFormattedSelection: (() -> Bool)?
    override func copy(_ sender: Any?) {
        if copyFormattedSelection?() == true { return }
        super.copy(sender)
    }
    override func paste(_ sender: Any?) {
        guard allowsTranscriptPaste else { return }
        guard prepareForPaste?() ?? true else { return }
        super.pasteAsPlainText(sender)
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(NSText.paste(_:)) {
            return allowsTranscriptPaste && NSPasteboard.general.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.string.rawValue])
        }
        return super.validateUserInterfaceItem(item)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            (placeholder as NSString).draw(
                at: NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height),
                withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.placeholderTextColor])
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextViewDelegate, NSMenuItemValidation {
    enum Mode { case input, processing, result }
    enum Operation { case format, local, codex, claude, openAI }
    var operation: Operation = .format
    var resultName: String { operation == .format ? "formatted text" : "summary" }
    var mode: Mode = .input
    var updatingText = false
    var window: NSWindow!
    var aboutWindow: NSWindow?
    let rootStack = NSStackView()
    let actionButtons = NSStackView()
    var actionButtonsWidth: NSLayoutConstraint?
    let skipInterviewButton = NSButton(title: "Summarize now", target: nil, action: nil)
    let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    let recoverySettingsButton = NSButton(title: "Settings…", target: nil, action: nil)
    var continueWithoutQuestions: (() -> Void)?
    let commandBar = NSStackView()
    let primaryButton = NSButton(title: "Summarize & format", target: nil, action: nil)
    let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    let heading = NSTextField(labelWithString: "Note Ferry")
    let detail = NSTextField(wrappingLabelWithString: "")
    let privacy = NSTextField(wrappingLabelWithString: "Uses your Codex account to process the transcript with OpenAI. Formatting happens on your Mac.")
    let providerAttribution = NSStackView()
    let resultInfoButton = NSButton(title: "", target: nil, action: nil)
    var providerExplanation = ""
    // NSTextTable grids need the classic AppKit layout manager.
    let preview = TranscriptTextView(usingTextLayoutManager: false)
    let sourceLabel = NSTextField(labelWithString: "Transcript or text")
    let contextSection = NSStackView()
    let contextButton = NSButton(title: "Context (optional)", target: nil, action: nil)
    let copyContextButton = NSButton(title: "Copy context", target: nil, action: nil)
    let contextEditor = TranscriptTextView(usingTextLayoutManager: false)
    let contextBody = NSStackView()
    let contextHint = NSTextField(wrappingLabelWithString: "Names, terminology, or background for this summary only. Format only ignores context.")
    var contextExpanded = true
    let spinner = NSProgressIndicator()
    let progress = NSTextField(wrappingLabelWithString: "")
    let formatButton = NSButton(title: "Format only", target: nil, action: nil)
    let summarizeButton = NSButton(title: "Summarize & format", target: nil, action: nil)
    let providerPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let providerInfoButton = NSButton(title: "", target: nil, action: nil)
    let providerInfoPopover = NSPopover()
    var selectedProvider = ProviderSettings.shared.defaultProvider
    lazy var providerSettingsWindow: ProviderSettingsWindow = {
        let controller = ProviderSettingsWindow()
        controller.onChange = { [weak self] in
            guard let self else { return }
            self.selectedProvider = ProviderSettings.shared.defaultProvider
            self.refreshProviderControls()
        }
        controller.history = history
        controller.onSetupComplete = { [weak self] in self?.showHistoryChoice(upgrading: false) }
        controller.onHistoryChange = { [weak self] in self?.applyHistorySetting() }
        controller.onHistoryCommand = { [weak self] command in self?.runHistoryCommand(command) }
        controller.meetingSourceProblem = { [weak self] in self?.meetingImports.lastError }
        controller.onMeetingSourcesChange = { [weak self] turnedOff in
            guard let self else { return }
            if let turnedOff { self.meetingImports.dropWaiting(source: turnedOff) }
            else if self.meetingImports.settings.isEnabled(WisprFlowSource.sourceID) { self.meetingImports.requestNotificationPermission() }
            self.applyMeetingSources()
        }
        return controller
    }()
    let copyButton = NSButton(title: "Copy summary", target: nil, action: nil)
    let newButton = NSButton(title: "Clear", target: nil, action: nil)
    let restoreButton = NSButton(title: "Restore previous clipboard", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    var runner: CodexRunner?
    var apiRunner: SummaryAPIRunner?
    var localTask: Task<Void, Never>?
    var completedChunks = 0
    var totalChunks = 0
    var raw: String?
    var summaryDate: Date?
    var resultContext = ""
    var interview: InterviewWindow?
    var interviewUsage = InterviewUsage()
    var clarificationRetry: (source: String, context: String, provider: SummaryProvider, answers: [Clarification], usage: InterviewUsage)?
    var snapshot: ClipboardSnapshot?
    var rich: NSAttributedString?
    /// The current result as Markdown, for Edit > Copy Markdown.
    var resultMarkdown: String?
    var lastWrite: Int?
    // Note history. All nil or empty with history off.
    var history = HistorySettings.shared
    /// Meetings imported from Wispr Flow (S41), while history and its switch are on.
    let meetingImports = MeetingImportService()
    /// Whether Wispr Flow revised a note's meeting (S42). Replaced in UI tests.
    lazy var noteHasRevision: (UUID) -> Bool = { [meetingImports] in meetingImports.hasRevision($0) }
    lazy var sourceRevisionToken: (UUID) -> String? = { [meetingImports] in meetingImports.revisionToken($0) }
    lazy var applySourceUpdate: (UUID, String, UUID?, Bool, @escaping (Error?) -> Void) -> Void = { [meetingImports] in
        meetingImports.updateSource($0, token: $1, revision: $2, replacingEdits: $3, completion: $4)
    }
    /// The Update Source in progress, and the note it's replacing.
    var sourceUpdate: (operation: UUID, noteID: UUID)?
    var sourceUpdateNoteID: UUID? { sourceUpdate?.noteID }
    var sourceUpdateSheet: NSWindow?
    /// The "Replace your edited source?" question an update is waiting on, and its note.
    var sourceConfirm: (operation: UUID, noteID: UUID, dismiss: (() -> Void)?)?
    var makeLibraryStore: () throws -> LibraryStore = { try LibraryStore(directory: LibraryStore.defaultDirectory()) }
    var libraryExists: () -> Bool = {
        (try? LibraryStore.defaultDirectory()).map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Library.sqlite").path) } ?? false
    }
    var askAboutFailedSave: (Error) -> FailedSaveChoice = AppDelegate.askAboutFailedSave
    var confirmHistoryCommand: (String, String, String) -> Bool = AppDelegate.confirmHistoryCommand
    var copyUnsavedText: (String) -> Void = { text in
        _ = try? ClipboardOutput.writePlainText(text, to: .general, expectedChange: NSPasteboard.general.changeCount)
    }
    var purgeTimer: Timer?
    var library: LibraryController?
    var columns: LibrarySplitViewController!
    let noteView = NSView()
    var currentNoteID: UUID?
    var sourceAutosaver: Autosaver<SourceDraft>?
    /// Edits to the open note's summary in the live editor (S15).
    var bodyAutosaver: Autosaver<BodyDraft>?
    /// The clipboard Copy, Copy Markdown and Restore Previous Clipboard use. Tests use their own.
    var clipboard: NSPasteboard = .general
    lazy var summaryEditor = LiveMarkdownEditor.make(frame: NSRect(x: 0, y: 0, width: 680, height: 400), scrollView: EditorScrollView())
    /// The note whose summary is in the live editor, or nil when the preview is showing.
    var editingSummaryNoteID: UUID?
    /// The note whose saved summary the result on screen is. Only then may the editor load it, so a
    /// result that's showing but not yet saved is never swapped for the note's older body.
    var savedResultNoteID: UUID?
    /// The local MCP server, running while automation is on (S33).
    var automationServer: AutomationServer?
    lazy var automationWindow = AutomationWindow(settings: .shared, folders: { [weak self] in (try? self?.libraryStore?.folders()) ?? [] })
    /// Agent edits to notes that weren't in the editor, so opening the note can still undo them (S37).
    var pendingAgentEdits: [UUID: PendingAgentEdit] = [:]
    var autosaveFailing = false
    /// Any new summary, note switch or undo ends Redo Summarize.
    var summaryUndo: SummaryUndo? { didSet { if !redoingSummary { summaryRedo = nil } } }
    /// Edit > Redo Summarize: the summary Undo Summarize took away, and the undo to restore after.
    var summaryRedo: (redo: SummaryUndo, undo: SummaryUndo)?
    var redoingSummary = false
    var summaryTarget: SummaryTarget?
    /// The summary in flight. It keeps running when another note is opened (S14).
    /// The note list shows which note is being summarized.
    var run: SummaryRun? { didSet { if oldValue?.noteID != run?.noteID { library?.list.reload() } } }
    /// Summaries that finished after their note changed: held, never applied over the edits.
    var heldSummaries: [UUID: HeldSummary] = [:]
    /// Summaries that failed while another note was open, shown when their note opens again.
    var failedRuns: [UUID: FailedRun] = [:]
    var askAboutHeldSummary: () -> HeldSummaryChoice = AppDelegate.askAboutHeldSummary
    let otherProviderButton = NSButton(title: "Choose Another Provider", target: nil, action: nil)
    var viewingDeletedNote = false
    /// Source, Questions and Summary: the states of the open note that it has (S11).
    let noteViewPicker = NSSegmentedControl(labels: ["Source", "Summary"], trackingMode: .selectOne, target: nil, action: nil)
    var noteStates: [NoteState] = []
    /// The Questions state is showing. The editor then holds a read-only record, never source text.
    var showingQuestions = false
    /// The answers as edited in Context, ahead of their autosave. The bottom bar goes by these.
    var editedInterview: InterviewProgress?
    /// Tests watch what a summary is started with here, instead of a provider running.
    var summaryStarter: ((_ text: String, _ context: String, _ clarifications: [Clarification]) -> Void)?
    /// Set by the Questions state's buttons, and used by the next run of processInput.
    var resumeChoice: ResumeChoice?
    var interviewAutosaver: Autosaver<InterviewDraft>?
    /// Summarize Again, Paste New Source, Skip Questions or Summarize With These Answers.
    let noteActionButton = NSButton(title: "Summarize Again", target: nil, action: nil)
    let detailsButton = NSButton(title: "Details", target: nil, action: nil)
    let detailsPopover = NSPopover()
    /// The library window's chrome (direction B): toolbar, inspector, and the pieces of the
    /// 2.1 layout it moves or hides. With history off the window keeps the 2.1 layout.
    var noteHeader: NSStackView!
    var headerText: NSStackView!
    var detailInHeaderWidth: NSLayoutConstraint?
    var labelRow: NSStackView!
    lazy var libraryToolbar = makeLibraryToolbar()
    let inspector = NoteInspectorViewController()
    /// Summarize | ▾ Format Only, in the bottom bar with history on.
    let formatMenuButton = NSButton(title: "", target: nil, action: nil)
    /// The Context view, and the saver for its context box.
    let contextPane = ContextPane()
    var contextAutosaver: Autosaver<ContextDraft>?
    var confirmReplaceEdits: (NSWindow, @escaping (Bool) -> Void) -> Void = AppDelegate.confirmReplaceEdits
    var confirmReplaceSource: (NSWindow, @escaping (Bool) -> Void) -> () -> Void = AppDelegate.confirmReplaceSource
    let updateSourceButton = NSButton(title: "Update Source", target: nil, action: nil)
    var askInterviewSourceChanged: () -> InterviewSourceChoice = AppDelegate.askInterviewSourceChanged
    lazy var historyChoiceWindow = HistoryChoiceWindow()
    var jobID: UUID?
    var timer: Timer?
    var started = Date()

    var inputAttributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.textColor, .paragraphStyle: NSParagraphStyle.default]
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMenu()
        defer { configureAutomation() }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 880), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = isDevelopmentBuild ? "Note Ferry (Development)" : "Note Ferry"
        if let screen = window.screen ?? NSScreen.main {
            window.setContentSize(AppWindowSizing.contentSize(preferred: NSSize(width: 980, height: 880), visibleFrame: screen.visibleFrame, styleMask: window.styleMask))
        }
        window.minSize = NSSize(width: min(620, window.frame.width), height: min(560, window.frame.height))
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("NoteFerryMainWindow")
        window.setFrameUsingName("NoteFerryMainWindow")
        let root = rootStack
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 20
        root.edgeInsets = NSEdgeInsets(top: 25, left: 28, bottom: 0, right: 28)
        root.translatesAutoresizingMaskIntoConstraints = false
        noteView.addSubview(root)
        commandBar.translatesAutoresizingMaskIntoConstraints = false
        noteView.addSubview(commandBar)
        NSLayoutConstraint.activate([root.leadingAnchor.constraint(equalTo: noteView.leadingAnchor), root.trailingAnchor.constraint(equalTo: noteView.trailingAnchor), root.topAnchor.constraint(equalTo: noteView.topAnchor), root.bottomAnchor.constraint(equalTo: commandBar.topAnchor, constant: -16)])
        let headerText = NSStackView(views: [heading, detail])
        self.headerText = headerText
        headerText.orientation = .vertical; headerText.alignment = .leading; headerText.spacing = 2
        let icon = NSImageView()
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") {
            icon.image = NSImage(contentsOf: iconURL)
            NSApp.applicationIconImage = icon.image
        }
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityLabel("Note Ferry app icon")
        icon.widthAnchor.constraint(equalToConstant: 52).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 52).isActive = true
        let header = NSStackView(views: [icon, headerText])
        noteHeader = header
        header.orientation = .horizontal; header.alignment = .centerY; header.spacing = 14
        heading.font = .systemFont(ofSize: 24, weight: .semibold)
        detail.font = .systemFont(ofSize: 13); detail.textColor = .secondaryLabelColor
        root.addArrangedSubview(header)
        headerText.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -66).isActive = true
        detailInHeaderWidth = detail.widthAnchor.constraint(equalTo: headerText.widthAnchor)
        detailInHeaderWidth?.isActive = true
        progress.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        progress.textColor = .secondaryLabelColor; progress.isHidden = true
        root.addArrangedSubview(progress)
        spinner.style = .bar; spinner.isIndeterminate = true; spinner.isHidden = true
        spinner.controlSize = .small
        // A quiet gray bar: the running state uses no accent color.
        spinner.wantsLayer = true
        spinner.contentFilters = [CIFilter(name: "CIColorControls", parameters: ["inputSaturation": 0])].compactMap { $0 }
        root.addArrangedSubview(spinner)
        sourceLabel.font = .systemFont(ofSize: 13, weight: .medium)
        let labelSpacer = NSView()
        labelSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        noteViewPicker.target = self; noteViewPicker.action = #selector(showNoteView(_:))
        noteViewPicker.controlSize = .small
        noteViewPicker.setAccessibilityLabel("Show the note’s source, questions or summary")
        noteViewPicker.isHidden = true
        configureDetailsButton()
        let labelRow = NSStackView(views: [sourceLabel, labelSpacer, detailsButton, noteViewPicker])
        self.labelRow = labelRow
        labelRow.orientation = .horizontal; labelRow.alignment = .centerY
        root.addArrangedSubview(labelRow)
        root.setCustomSpacing(8, after: labelRow)
        let scroll = EditorScrollView()
        preview.delegate = self
        preview.copyFormattedSelection = { [weak self] in self?.copySelection() ?? false }
        summaryEditor.textView.copySelection = { [weak self] range in self?.copyEditorSelection(range) ?? false }
        preview.prepareForPaste = { [weak self] in
            guard let self, self.mode == .result else { return true }
            // Pasting over a note's summary starts a new note; the summary stays in the library.
            if self.library != nil {
                guard self.canSwitchNotes, self.flushNote() else { return false }
                self.currentNoteID = nil
                self.summaryUndo = nil
                self.library?.setOpenNote(nil)
            }
            self.clearContext()
            self.preview.isEditable = true
            self.preview.selectAll(nil)
            self.preview.typingAttributes = self.inputAttributes
            return true
        }
        preview.isEditable = true; preview.isSelectable = true; preview.isRichText = true
        preview.drawsBackground = false
        preview.setAccessibilityLabel("Transcript or text")
        preview.setAccessibilityHelp("Paste or type text. Command-Return summarizes; Command-Shift-Return formats without AI.")
        preview.allowsUndo = true
        preview.isAutomaticLinkDetectionEnabled = false
        preview.isAutomaticQuoteSubstitutionEnabled = false
        preview.isAutomaticDashSubstitutionEnabled = false
        preview.textContainerInset = NSSize(width: 24, height: 25)
        preview.isVerticallyResizable = true; preview.isHorizontallyResizable = false
        preview.autoresizingMask = [.width]
        preview.textContainer?.widthTracksTextView = true
        preview.textContainer?.containerSize = NSSize(width: 680, height: CGFloat.greatestFiniteMagnitude)
        preview.usesFindBar = true
        scroll.documentView = preview
        root.addArrangedSubview(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        let preferredHeight = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 250)
        preferredHeight.priority = .defaultHigh; preferredHeight.isActive = true
        configureSummaryEditor(in: root, after: scroll)
        root.addArrangedSubview(contextPane)
        contextPane.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        let paneHeight = contextPane.heightAnchor.constraint(greaterThanOrEqualToConstant: 250)
        paneHeight.priority = .defaultHigh; paneHeight.isActive = true
        contextPane.isHidden = true
        contextPane.onChange = { [weak self] text in self?.contextPaneChanged(text) }
        contextPane.answers.onChange = { [weak self] progress in self?.contextAnswersChanged(progress) }
        contextSection.orientation = .vertical; contextSection.alignment = .leading; contextSection.spacing = 8
        contextButton.isBordered = false
        contextButton.font = .systemFont(ofSize: 13)
        contextButton.imagePosition = .imageLeading
        contextButton.target = self; contextButton.action = #selector(toggleContext)
        let contextSpacer = NSView()
        contextSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let contextHeader = NSStackView(views: [contextButton, copyContextButton, contextSpacer])
        contextHeader.orientation = .horizontal; contextHeader.alignment = .centerY
        contextHeader.spacing = 8
        copyContextButton.bezelStyle = .rounded; copyContextButton.controlSize = .small
        copyContextButton.target = self; copyContextButton.action = #selector(copyContext)
        copyContextButton.isHidden = true
        contextSection.addArrangedSubview(contextHeader)
        contextHeader.widthAnchor.constraint(equalTo: contextSection.widthAnchor).isActive = true
        contextBody.orientation = .vertical; contextBody.alignment = .leading; contextBody.spacing = 6
        let contextScroll = EditorScrollView()
        contextEditor.drawsBackground = false
        contextEditor.delegate = self
        contextEditor.copyFormattedSelection = { [weak self] in
            guard let self, self.mode == .result else { return false }
            self.copyContextText(selectionOnly: true)
            return true
        }
        contextEditor.isRichText = false; contextEditor.allowsUndo = true
        contextEditor.font = .systemFont(ofSize: 13)
        contextEditor.isAutomaticQuoteSubstitutionEnabled = false
        contextEditor.isAutomaticDashSubstitutionEnabled = false
        contextEditor.isAutomaticSpellingCorrectionEnabled = false
        contextEditor.textContainerInset = NSSize(width: 10, height: 10)
        contextEditor.isVerticallyResizable = true; contextEditor.isHorizontallyResizable = false
        contextEditor.autoresizingMask = [.width]
        contextEditor.textContainer?.widthTracksTextView = true
        contextEditor.placeholder = "e.g. NOVA is our planning tool. Jamie leads the project."
        contextEditor.setAccessibilityLabel("Context for this summary")
        contextScroll.documentView = contextEditor
        contextScroll.heightAnchor.constraint(equalToConstant: 64).isActive = true
        contextBody.addArrangedSubview(contextScroll)
        contextHint.font = .systemFont(ofSize: 11); contextHint.textColor = .secondaryLabelColor
        contextBody.addArrangedSubview(contextHint)
        contextSection.addArrangedSubview(contextBody)
        root.addArrangedSubview(contextSection)
        for view in [contextBody, contextScroll, contextHint] {
            view.widthAnchor.constraint(equalTo: contextSection.widthAnchor).isActive = true
        }
        privacy.font = .systemFont(ofSize: 11); privacy.textColor = .secondaryLabelColor
        resultInfoButton.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        resultInfoButton.isBordered = false; resultInfoButton.contentTintColor = .secondaryLabelColor
        resultInfoButton.widthAnchor.constraint(equalToConstant: 28).isActive = true
        resultInfoButton.heightAnchor.constraint(equalToConstant: 28).isActive = true
        resultInfoButton.target = self; resultInfoButton.action = #selector(showResultProviderInfo)
        resultInfoButton.setAccessibilityLabel("How this summary was processed")
        let attributionSpacer = NSView()
        attributionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        providerAttribution.orientation = .horizontal; providerAttribution.alignment = .centerY; providerAttribution.spacing = 4
        for view in [privacy, resultInfoButton, attributionSpacer] { providerAttribution.addArrangedSubview(view) }
        root.addArrangedSubview(providerAttribution)
        let buttonSpacer = NSView()
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttonSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let buttons = actionButtons
        for view in [restoreButton, retryButton, otherProviderButton, recoverySettingsButton, skipInterviewButton, buttonSpacer, cancelButton] { buttons.addArrangedSubview(view) }
        buttons.orientation = .horizontal; buttons.alignment = .centerY; buttons.spacing = 10
        root.addArrangedSubview(buttons)
        actionButtonsWidth = buttons.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -56)
        actionButtonsWidth?.isActive = true
        for button in [formatButton, summarizeButton, copyButton, newButton, restoreButton, cancelButton, skipInterviewButton, retryButton, otherProviderButton, recoverySettingsButton] { button.bezelStyle = .rounded; button.target = self }
        otherProviderButton.action = #selector(chooseAnotherProvider)
        otherProviderButton.isHidden = true
        formatButton.action = #selector(formatInput)
        formatButton.toolTip = "Keep the wording, format locally, and copy the result. No AI required."
        summarizeButton.action = #selector(summarizeInput)
        for provider in SummaryProvider.allCases {
            providerPicker.addItem(withTitle: provider.displayName)
            providerPicker.lastItem?.tag = SummaryProvider.allCases.firstIndex(of: provider) ?? 0
        }
        providerPicker.target = self
        providerPicker.action = #selector(providerPickerChanged)
        providerPicker.setAccessibilityLabel("Summarizer for this text")
        providerInfoButton.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        providerInfoButton.isBordered = false
        providerInfoButton.contentTintColor = .secondaryLabelColor
        providerInfoButton.widthAnchor.constraint(equalToConstant: 28).isActive = true
        providerInfoButton.heightAnchor.constraint(equalToConstant: 28).isActive = true
        providerInfoButton.target = self; providerInfoButton.action = #selector(showProviderInfo)
        providerInfoPopover.behavior = .transient
        copyButton.action = #selector(copySummary)
        copyButton.toolTip = "Copy the formatted result to your clipboard again."
        newButton.action = #selector(newNote)
        newButton.toolTip = "Clear this window so you can paste new text."
        restoreButton.action = #selector(restoreClipboard)
        skipInterviewButton.action = #selector(skipInterview)
        retryButton.action = #selector(summarizeInput)
        recoverySettingsButton.action = #selector(openSettings)
        skipInterviewButton.isHidden = true; retryButton.isHidden = true; recoverySettingsButton.isHidden = true
        cancelButton.action = #selector(cancel); cancelButton.keyEquivalent = "\u{1b}"
        for view in [header, progress, spinner, labelRow, scroll, contextPane, contextSection, providerAttribution] { view.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -56).isActive = true }
        configureCommandBar()
        let frame = window.frame
        columns = LibrarySplitViewController(noteView: noteView)
        window.contentViewController = columns
        window.setFrame(frame, display: false)
        newTranscript()
        if history.isOn { openLibrary() } else { purgeExpiredHistory() }
        purgeTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in self?.purgeExpiredHistory() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            try? self?.sourceAutosaver?.flush()
        }
        if !ProviderSettings.shared.hasCompletedOnboarding {
            DispatchQueue.main.async { [weak self] in self?.providerSettingsWindow.show(onboarding: true) }
        } else if history.choice == nil {
            // Upgrading from 2.1: ask once. Nothing is kept until a choice is made.
            DispatchQueue.main.async { [weak self] in self?.showHistoryChoice(upgrading: true) }
        }
        if let index = arguments.firstIndex(of: "--preview"), arguments.count > index + 1 {
            do {
                let note = try JSONDecoder().decode(Summary.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[index + 1])))
                try note.validate()
                operation = .codex
                display(note)
                detail.stringValue = "Your text, formatted for pasting into Apple Notes."
            } catch { showError(error) }
        } else if let index = arguments.firstIndex(of: "--preview-markdown"), arguments.count > index + 1 {
            do {
                let source = try String(contentsOfFile: arguments[index + 1], encoding: .utf8)
                operation = .format
                displayRich(try MarkdownFormatter.render(source))
                detail.stringValue = "Formatting preview. Your clipboard is unchanged."
            } catch { showError(error) }
        }
        // Opening, reopening, and clipboard changes never start a model request.
    }

    func makeMenu() {
        let menu = NSMenu(), appItem = NSMenuItem(), appMenu = NSMenu()
        menu.addItem(appItem)
        appMenu.addItem(withTitle: "About Note Ferry", action: #selector(about), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "").target = updaterController
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        appMenu.addItem(withTitle: "Automation…", action: #selector(openAutomation), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Note Ferry", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Note Ferry", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: ""), fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "New Note", action: #selector(newNote), keyEquivalent: "n").target = self
        let folder = fileMenu.addItem(withTitle: "New Folder", action: #selector(newFolder), keyEquivalent: "n")
        folder.target = self; folder.keyEquivalentModifierMask = [.command, .shift]
        // ⌘⌫, unless a text editor has focus (see validateMenuItem), where it deletes to the line's start.
        let deleteNote = fileMenu.addItem(withTitle: "Delete Note", action: #selector(deleteCurrentNote), keyEquivalent: "\u{8}")
        deleteNote.target = self; deleteNote.keyEquivalentModifierMask = [.command]
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu; menu.addItem(fileItem)
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: ""), editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(withTitle: "Undo Summarize", action: #selector(undoSummarize), keyEquivalent: "").target = self
        editMenu.addItem(withTitle: "Redo Summarize", action: #selector(redoSummarize), keyEquivalent: "").target = self
        editMenu.addItem(withTitle: "Revert to Generated Summary", action: #selector(revertToGeneratedSummary), keyEquivalent: "").target = self
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Copy Markdown", action: #selector(copyMarkdown), keyEquivalent: "").target = self
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        // S16: Find and spelling work in every state.
        let findItem = editMenu.addItem(withTitle: "Find", action: nil, keyEquivalent: ""), findMenu = NSMenu(title: "Find")
        for (title, key, shift, action) in [("Find…", "f", false, NSTextFinder.Action.showFindInterface), ("Find Next", "g", false, .nextMatch),
                                            ("Find Previous", "g", true, .previousMatch), ("Use Selection for Find", "e", false, .setSearchString)] {
            let item = findMenu.addItem(withTitle: title, action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: key)
            item.tag = action.rawValue
            if shift { item.keyEquivalentModifierMask = [.command, .shift] }
        }
        findItem.submenu = findMenu
        let spellingItem = editMenu.addItem(withTitle: "Spelling and Grammar", action: nil, keyEquivalent: ""), spellingMenu = NSMenu(title: "Spelling and Grammar")
        spellingMenu.addItem(withTitle: "Show Spelling and Grammar", action: #selector(NSText.showGuessPanel(_:)), keyEquivalent: ":")
        spellingMenu.addItem(withTitle: "Check Document Now", action: #selector(NSText.checkSpelling(_:)), keyEquivalent: ";")
        spellingMenu.addItem(withTitle: "Check Spelling While Typing", action: #selector(NSTextView.toggleContinuousSpellChecking(_:)), keyEquivalent: "")
        spellingItem.submenu = spellingMenu
        editItem.submenu = editMenu; menu.addItem(editItem)
        let textItem = NSMenuItem(title: "Text", action: nil, keyEquivalent: ""), textMenu = NSMenu(title: "Text")
        textMenu.addItem(withTitle: "Summarize & Format", action: #selector(primaryAction), keyEquivalent: "\r").target = self
        let format = textMenu.addItem(withTitle: "Format Only", action: #selector(formatInput), keyEquivalent: "\r")
        format.target = self; format.keyEquivalentModifierMask = [.command, .shift]
        textMenu.addItem(.separator())
        // Markdown commands for the summary editor (S16). They reach it through the responder chain.
        textMenu.addItem(withTitle: "Bold", action: #selector(MarkdownTextView.toggleBold(_:)), keyEquivalent: "b")
        textMenu.addItem(withTitle: "Italic", action: #selector(MarkdownTextView.toggleItalic(_:)), keyEquivalent: "i")
        textMenu.addItem(withTitle: "Add Link", action: #selector(MarkdownTextView.insertLink(_:)), keyEquivalent: "k")
        textMenu.addItem(.separator())
        textMenu.addItem(withTitle: "Copy Context", action: #selector(copyContext), keyEquivalent: "").target = self
        textMenu.addItem(withTitle: "Restore Previous Clipboard", action: #selector(restoreClipboard), keyEquivalent: "").target = self
        textMenu.addItem(withTitle: "Show Context", action: #selector(toggleContext), keyEquivalent: "").target = self
        textItem.submenu = textMenu; menu.addItem(textItem)
        let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: ""), viewMenu = NSMenu(title: "View")
        let sidebar = viewMenu.addItem(withTitle: "Show Sidebar", action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        let inspectorItem = viewMenu.addItem(withTitle: "Show Inspector", action: #selector(toggleNoteInspector), keyEquivalent: "i")
        inspectorItem.target = self; inspectorItem.keyEquivalentModifierMask = [.command, .option]
        // The note's views, also in the toolbar's switcher, which can be removed from the toolbar.
        viewMenu.addItem(.separator())
        for (index, title) in ["Show Source", "Show Context", "Show Summary"].enumerated() {
            let item = viewMenu.addItem(withTitle: title, action: #selector(showNoteViewFromMenu(_:)), keyEquivalent: "\(index + 1)")
            item.target = self; item.tag = index
        }
        viewItem.submenu = viewMenu; menu.addItem(viewItem)
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: ""), windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu; menu.addItem(windowItem); NSApp.windowsMenu = windowMenu
        let helpItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: ""), helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(withTitle: "Note Ferry User Guide", action: #selector(openUserGuide), keyEquivalent: "").target = self
        helpItem.submenu = helpMenu; menu.addItem(helpItem); NSApp.helpMenu = helpMenu
        NSApp.mainMenu = menu
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let hasText = !preview.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch item.action {
        case #selector(primaryAction) where showingQuestions:
            item.title = primaryButton.title
            return primaryButton.isEnabled
        case #selector(primaryAction):
            item.title = mode == .result ? (operation == .format ? "Copy Formatted Text" : "Copy Summary") : "Summarize & Format"
            return mode == .result || (mode == .input && summaryBlockReason == nil)
        case #selector(formatInput): return mode == .input && hasText && !viewingDeletedNote && !showingQuestions && !isRunningSummary
        case #selector(newTranscript): return mode != .processing && (hasText || !contextEditor.string.isEmpty)
        case #selector(newNote):
            item.title = library == nil ? "Clear" : "New Note"
            return library == nil ? mode != .processing && (hasText || !contextEditor.string.isEmpty) : canSwitchNotes
        case #selector(newFolder): return library != nil
        case #selector(deleteCurrentNote):
            item.title = viewingDeletedNote ? "Delete Note Now…" : "Delete Note"
            // ⌘⌫ in a text editor deletes text, never the note.
            if let editor = window.firstResponder as? NSTextView, editor.isEditable { return false }
            return library != nil && currentNoteID != nil && canSwitchNotes
        case #selector(showNoteViewFromMenu(_:)):
            let state = AppDelegate.menuNoteStates[item.tag]
            if state == .summary { item.title = openedNote?.kind == .format ? "Show Formatted Text" : "Show Summary" }
            let current: NoteState = showingQuestions ? .questions : (mode == .result ? .summary : .source)
            item.state = library != nil && currentNoteID != nil && current == state ? .on : .off
            return library != nil && currentNoteID != nil && canSwitchNotes && noteStates.contains(state)
        case #selector(toggleNoteInspector):
            item.title = columns.isInspectorShown ? "Hide Inspector" : "Show Inspector"
            return library != nil
        case #selector(undoSummarize): return canUndoSummary
        case #selector(redoSummarize): return canRedoSummary
        case #selector(revertToGeneratedSummary): return canRevertToGenerated
        case #selector(copyMarkdown): return mode == .result && resultMarkdown != nil
        case #selector(copyContext): return mode == .result && !resultContext.isEmpty && operation != .format
        case #selector(restoreClipboard): return mode == .result && snapshot != nil && lastWrite == clipboard.changeCount
        case #selector(toggleContext):
            item.title = contextExpanded ? "Hide Context Field" : "Show Context Field"
            return mode != .processing && !contextSection.isHidden
        default: return true
        }
    }
    @objc func openUserGuide() {
        NSWorkspace.shared.open(URL(string: "https://github.com/niederme/note-ferry/blob/main/docs/USER_GUIDE.md")!)
    }
    @objc func about() {
        if let aboutWindow {
            aboutWindow.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 475),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "About Note Ferry"
        panel.isReleasedWhenClosed = false
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityLabel("Note Ferry app icon")
        icon.widthAnchor.constraint(equalToConstant: 128).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 128).isActive = true
        let name = NSTextField(labelWithString: "Note Ferry")
        name.font = .systemFont(ofSize: 24, weight: .semibold)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let versionText = "Version \(version) (\(build))" + (isDevelopmentBuild ? " · Development build" : "")
        let versionLabel = NSTextField(labelWithString: versionText)
        versionLabel.font = .systemFont(ofSize: 12)
        versionLabel.textColor = .secondaryLabelColor
        let description = NSTextField(wrappingLabelWithString: "Your text, formatted for pasting into Apple Notes.\n\nFormat Markdown on your Mac, summarize locally with Apple Intelligence on eligible Macs, or use Codex or your Claude API key. Copy the result and paste it where you want it.")
        description.font = .systemFont(ofSize: 13)
        description.alignment = .center
        description.widthAnchor.constraint(equalToConstant: 344).isActive = true
        let credit = NSTextField(labelWithString: "Made by John Niedermeyer · MIT License")
        credit.font = .systemFont(ofSize: 11)
        credit.textColor = .secondaryLabelColor
        let website = NSButton(title: "View on GitHub", target: self, action: #selector(openWebsite))
        website.bezelStyle = .rounded
        let stack = NSStackView(views: [icon, name, versionLabel, description, website, credit])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.setCustomSpacing(4, after: name)
        stack.setCustomSpacing(22, after: versionLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: panel.contentView!.centerXAnchor),
            stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: panel.contentView!.bottomAnchor, constant: -24)
        ])
        aboutWindow = panel
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }
    @objc func openWebsite() {
        NSWorkspace.shared.open(URL(string: "https://github.com/niederme/note-ferry")!)
    }
    @objc func newTranscript() {
        // With notes kept, a summary keeps running for its own note while the editor moves on.
        guard interview == nil, library != nil || !isRunningSummary else { return }
        detachRunView()
        updatingText = true
        preview.textStorage?.setAttributedString(NSAttributedString(string: "", attributes: inputAttributes))
        preview.typingAttributes = inputAttributes
        preview.undoManager?.removeAllActions()
        clearContext()
        updatingText = false
        raw = nil; rich = nil; resultMarkdown = nil; snapshot = nil; lastWrite = nil
        viewingDeletedNote = false
        showInputControls()
        window?.makeFirstResponder(preview)
    }
    func clearContext() {
        clarificationRetry = nil
        resultContext = ""
        contextEditor.string = ""
        contextEditor.undoManager?.removeAllActions()
        contextExpanded = true
        refreshContextControls()
    }
    @objc func toggleContext() {
        guard mode != .processing else { return }
        contextExpanded.toggle()
        refreshContextControls()
        window.makeFirstResponder(contextExpanded ? contextEditor : preview)
    }
    func refreshContextControls() {
        let count = SummaryContext.normalized(contextEditor.string).count
        let showingResult = mode == .result
        contextButton.title = showingResult ? "Context used" : (contextExpanded || count == 0 ? "Context (optional)" : "Context added")
        contextButton.image = NSImage(systemSymbolName: contextExpanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        contextButton.setAccessibilityLabel(contextButton.title)
        contextButton.toolTip = showingResult ? "Show or hide the context used for this summary." : (contextExpanded ? "Hide context. It will still be used when summarizing." : "Add names, terminology, or background for this summary.")
        contextBody.isHidden = !contextExpanded
        contextEditor.isEditable = !showingResult
        contextEditor.isSelectable = true
        contextEditor.allowsTranscriptPaste = !showingResult
        contextEditor.textColor = showingResult ? .secondaryLabelColor : .textColor
        contextEditor.drawsBackground = false
        contextEditor.textContainerInset = NSSize(width: 10, height: 10)
        contextEditor.textContainer?.lineFragmentPadding = 5
        (contextEditor.enclosingScrollView as? EditorScrollView)?.showsEditingBackground = !showingResult
        contextHint.isHidden = showingResult
        copyContextButton.isHidden = !showingResult
        contextEditor.setAccessibilityLabel(showingResult ? "Context used for this summary, read only" : "Context for this summary")
        contextEditor.needsDisplay = true
        contextHint.stringValue = "Names, terminology, or background for this summary only. Format only ignores context. \(count)/1,000"
        contextHint.textColor = count > SummaryContext.maximumCharacters ? .systemRed : .secondaryLabelColor
    }
    func showInputControls() {
        leaveSavedResult()
        mode = .input
        showingQuestions = false
        clearRecovery()
        preview.setAccessibilityLabel("Transcript or text")
        (preview.enclosingScrollView as? EditorScrollView)?.showsEditingBackground = true
        positionActionButtons(forResult: false)
        resultContext = ""
        progress.isHidden = true
        providerAttribution.isHidden = true
        providerInfoButton.isHidden = false
        providerInfoButton.toolTip = "How \(selectedProvider.displayName) handles your text"
        providerInfoButton.setAccessibilityLabel(providerInfoButton.toolTip)
        sourceLabel.stringValue = "Transcript or text"
        contextSection.isHidden = false
        refreshContextControls()
        preview.isEditable = true; preview.allowsTranscriptPaste = true; preview.needsDisplay = true
        detail.stringValue = "Your text, formatted for pasting into Apple Notes."
        switch selectedProvider {
        case .apple:
            providerExplanation = (LocalModelAvailability.message ?? "Apple Intelligence summarizes on this Mac.") + " Experimental: review names and follow-ups."
        case .codex:
            providerExplanation = "Codex sends text and any context to OpenAI using your Codex account. Formatting happens on your Mac."
        case .claude:
            providerExplanation = "Claude sends text and any context to Anthropic using your API key. API use is billed separately."
        case .openAI:
            providerExplanation = "OpenAI sends text and any context to OpenAI using your API key. API use is billed separately."
        }
        preview.placeholder = "Paste your text here (⌘V)."
        let hasText = !preview.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        formatButton.isHidden = false; formatButton.isEnabled = hasText; formatButton.keyEquivalent = ""
        summarizeButton.isHidden = false; summarizeButton.isEnabled = hasText; summarizeButton.keyEquivalent = "\r"
        summarizeButton.toolTip = "Summarize with \(selectedProvider.displayName), then format and copy the result."
        providerPicker.isHidden = false; providerPicker.isEnabled = true
        providerPicker.selectItem(withTag: SummaryProvider.allCases.firstIndex(of: selectedProvider) ?? 0)
        copyButton.isHidden = true; copyButton.keyEquivalent = ""
        window.defaultButtonCell = summarizeButton.cell as? NSButtonCell
        newButton.isHidden = false; newButton.isEnabled = hasText || !contextEditor.string.isEmpty
        restoreButton.isHidden = true; cancelButton.isHidden = true
        refreshCommandBar()
    }
    func positionActionButtons(forResult: Bool) {
        // Session commands remain pinned to the bottom in every state.
    }
    func configureCommandBar() {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let providerGroup = NSStackView(views: [providerPicker, providerInfoButton])
        providerGroup.spacing = 2
        commandBar.orientation = .horizontal
        commandBar.alignment = .centerY
        commandBar.spacing = 10
        noteActionButton.bezelStyle = .rounded
        noteActionButton.target = self
        noteActionButton.action = #selector(noteAction)
        noteActionButton.isHidden = true
        updateSourceButton.bezelStyle = .rounded
        updateSourceButton.target = self
        updateSourceButton.action = #selector(updateSourceAction)
        updateSourceButton.isHidden = true
        updateSourceButton.toolTip = "Replace this note’s source with Wispr Flow’s newer transcript. The summary isn’t changed."
        for view in [newButton, spacer, providerGroup, formatButton, updateSourceButton, noteActionButton, primaryButton] {
            commandBar.addArrangedSubview(view)
        }
        primaryButton.bezelStyle = .rounded
        primaryButton.target = self
        primaryButton.action = #selector(primaryAction)
        primaryButton.keyEquivalent = "\r"
        primaryButton.widthAnchor.constraint(equalToConstant: 168).isActive = true
        configureFormatMenuButton()
        NSLayoutConstraint.activate([
            commandBar.leadingAnchor.constraint(equalTo: noteView.leadingAnchor, constant: 28),
            commandBar.trailingAnchor.constraint(equalTo: noteView.trailingAnchor, constant: -28),
            commandBar.bottomAnchor.constraint(equalTo: noteView.bottomAnchor, constant: -20)
        ])
    }
    func refreshCommandBar() {
        if showingQuestions { refreshQuestionsCommandBar(); return }
        let hasText = !preview.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        primaryButton.title = mode == .result ? copyButton.title : "Summarize & format"
        primaryButton.isEnabled = mode == .result || (mode == .input && summaryBlockReason == nil)
        primaryButton.toolTip = mode == .result ? "Copy the result (⌘Return)" : (summaryBlockReason ?? "Summarize with \(selectedProvider.displayName) (⌘Return)")
        window.defaultButtonCell = primaryButton.cell as? NSButtonCell
        formatButton.isHidden = false
        formatButton.isEnabled = mode == .input && hasText && !isRunningSummary
        newButton.isHidden = false
        newButton.isEnabled = library == nil ? mode != .processing && (hasText || !contextEditor.string.isEmpty) : canSwitchNotes
        providerPicker.isHidden = false; providerPicker.isEnabled = mode == .input
        if viewingDeletedNote { formatButton.isEnabled = false }
        refreshNoteActionButton()
        refreshLibraryControls()
        providerInfoButton.isHidden = false; providerInfoButton.isEnabled = mode == .input
    }
    var summaryBlockReason: String? {
        if viewingDeletedNote { return "Recover this note to summarize it." }
        if isRunningSummary { return "Another note is being summarized. Wait for it to finish." }
        do {
            try Transcript.validate(preview.string)
            try SummaryContext.validate(contextEditor.string)
        } catch { return error.localizedDescription }
        if selectedProvider == .apple {
            if let message = LocalModelAvailability.message { return message }
            if preview.string.utf8.count > 100_000 { return "On-device summaries support up to 100 KB. Choose another summarizer or shorten the text." }
        }
        return nil
    }
    func clearRecovery() {
        retryButton.isHidden = true; recoverySettingsButton.isHidden = true; otherProviderButton.isHidden = true
        retryButton.title = "Retry"
        skipInterviewButton.isHidden = true
        skipInterviewButton.title = "Summarize now"
        continueWithoutQuestions = nil
    }
    @objc func primaryAction() {
        if showingQuestions { questionsPrimaryAction(); return }
        if mode == .result { copySummary() } else { summarizeInput() }
    }
    @objc func skipInterview() {
        if let interview { interview.finish() }
        else if let continuation = continueWithoutQuestions { clearRecovery(); continuation() }
    }
    func refreshProviderControls() {
        if mode == .input && !showingQuestions { showInputControls() }
    }
    @objc func providerPickerChanged() {
        guard mode == .input, !showingQuestions, SummaryProvider.allCases.indices.contains(providerPicker.indexOfSelectedItem) else { return }
        providerInfoPopover.close()
        selectedProvider = SummaryProvider.allCases[providerPicker.indexOfSelectedItem]
        showInputControls()
    }
    @objc func showProviderInfo() {
        guard mode == .input else { return }
        presentProviderInfo(relativeTo: providerInfoButton)
    }
    @objc func showResultProviderInfo() {
        guard mode == .result, operation != .format else { return }
        presentProviderInfo(relativeTo: resultInfoButton)
    }
    func presentProviderInfo(relativeTo button: NSButton) {
        if providerInfoPopover.isShown { providerInfoPopover.close(); return }
        let label = NSTextField(wrappingLabelWithString: providerExplanation)
        label.font = .systemFont(ofSize: 13)
        label.isSelectable = true
        label.translatesAutoresizingMaskIntoConstraints = false
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.widthAnchor.constraint(equalToConstant: 300),
            label.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 16),
            label.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor, constant: -16)
        ])
        providerInfoPopover.contentViewController = controller
        providerInfoPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    }
    @objc func openSettings() { providerSettingsWindow.show() }
    func textDidChange(_ notification: Notification) {
        guard !updatingText, mode != .processing else { return }
        clarificationRetry = nil
        if notification.object as? NSTextView === contextEditor {
            guard mode == .input else { return }
            showInputControls()
            noteTextChanged()
            return
        }
        if mode == .result {
            clearContext()
            updatingText = true
            preview.textStorage?.setAttributes(inputAttributes, range: NSRange(location: 0, length: preview.textStorage?.length ?? 0))
            preview.typingAttributes = inputAttributes
            updatingText = false
            rich = nil; resultMarkdown = nil
        }
        showInputControls()
        noteTextChanged()
    }
    @objc func formatInput() { processInput(.format) }
    @objc func summarizeInput() {
        switch selectedProvider {
        case .apple: processInput(.local)
        case .codex: processInput(.codex)
        case .claude: processInput(.claude)
        case .openAI: processInput(.openAI)
        }
    }
    private func confirmTransfer(_ action: Operation) -> Bool {
        let openAI = action == .openAI
        let approval = openAI ? "approvedOpenAIAPITransfer" : "approvedClaudeAPITransfer"
        if UserDefaults.standard.bool(forKey: approval) { return true }
        let alert = NSAlert()
        alert.messageText = openAI ? "Send this text to OpenAI?" : "Send this text to Anthropic?"
        alert.informativeText = openAI
            ? "Note Ferry will send the text and any context in this window and your saved API key directly to OpenAI’s Responses API when you choose Send & summarize. OpenAI is asked not to store the request. API usage is billed separately from a ChatGPT subscription. Future requests only run when you choose Summarize & format with OpenAI selected."
            : "Note Ferry will send the text and any context in this window and your saved API key directly to Anthropic’s Messages API when you choose Send & summarize. API usage is billed separately from a Claude subscription. Future requests only run when you choose Summarize & format with Claude selected."
        alert.addButton(withTitle: "Send & summarize")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        UserDefaults.standard.set(true, forKey: approval)
        return true
    }
    func processInput(_ action: Operation) {
        let choice = resumeChoice
        resumeChoice = nil
        guard !showingQuestions, runner == nil, apiRunner == nil, localTask == nil, interview == nil, mode == .input, !viewingDeletedNote,
              sourceUpdateNoteID == nil else { return }
        operation = action
        let text = preview.string
        if action == .format {
            do {
                let originalClipboard = ClipboardSnapshot(.general)
                let rendered = try MarkdownFormatter.render(text)
                snapshot = originalClipboard
                raw = text; lastWrite = nil
                resultMarkdown = text
                displayRich(rendered)
                copyWhenReady()
                recordLibraryFormat()
            } catch { showError(error) }
            return
        }
        let context = contextEditor.string
        do {
            try Transcript.validate(text)
            try SummaryContext.validate(context)
        } catch { showError(error); return }
        if action == .local, let message = LocalModelAvailability.message { showError(AppError.message(message)); return }
        var apiKey: String?
        var claudeWorkspaceID: String?
        if action == .claude {
            if ProviderSettings.shared.claudeNeedsWorkspaceID && ProviderSettings.shared.claudeWorkspaceID == nil {
                showError(AppError.message("Choose a Claude workspace in Settings before summarizing. Your text and clipboard are unchanged."))
                openSettings()
                return
            }
            do {
                apiKey = try ProviderSettings.shared.loadClaudeAPIKey()
                claudeWorkspaceID = ProviderSettings.shared.claudeWorkspaceID
            } catch { showError(error); return }
            guard apiKey != nil else {
                showError(AppError.message("Add your Claude API key in Settings before summarizing. Nothing was sent or copied."))
                openSettings()
                return
            }
            guard confirmTransfer(action) else { return }
        }
        if action == .openAI {
            do { apiKey = try ProviderSettings.shared.loadOpenAIAPIKey() } catch { showError(error); return }
            guard apiKey != nil else {
                showError(AppError.message("Add your OpenAI API key in Settings before summarizing. Nothing was sent or copied."))
                openSettings()
                return
            }
            guard confirmTransfer(action) else { return }
        }
        let initialClipboard = ClipboardSnapshot(.general)
        let model = ProviderSettings.shared.codexModel
        var prepared: InterviewStart?
        if choice == .savedAnswers {
            // Summarize Again from Context: the finished interview's answers, as edited there.
            // Answers about a source edited since are only used after Carry On; Start Over asks again.
            guard let id = try? saveSourceNow(), let note = try? libraryStore?.note(id),
                  let saved = InterviewProgress.decode(note.interviewJSON) else { return }
            var useSaved = true
            if let asked = saved.sourceRevisionID, asked != note.sourceRevisionID {
                switch askInterviewSourceChanged() {
                case .carryOn: break
                case .startOver: useSaved = false
                case .cancel: return
                }
            }
            if useSaved {
                beginSummary(action, text: text, context: context, clarifications: saved.history, interviewUsage: InterviewUsage(), initialClipboard: initialClipboard, apiKey: apiKey, claudeWorkspaceID: claudeWorkspaceID, codexModel: model)
                return
            }
        }
        if choice == .skip || choice == .answers {
            // From the Questions state: summarize now with no answers, or with the answers so far.
            // Answers about a source edited since are only used after Carry On; Start Over asks again.
            guard let start = prepareInterview() else { return }
            if start.resuming != nil {
                let answers = finishSavedInterview(skipping: choice == .skip, sourceRevisionID: start.sourceRevisionID)
                beginSummary(action, text: text, context: context, clarifications: answers, interviewUsage: InterviewUsage(), initialClipboard: initialClipboard, apiKey: apiKey, claudeWorkspaceID: claudeWorkspaceID, codexModel: model)
                return
            }
            prepared = start
        }
        if choice == nil, let retry = clarificationRetry, retry.source == text, retry.context == context, retry.provider == selectedProvider {
            beginSummary(action, text: text, context: context, clarifications: retry.answers, interviewUsage: retry.usage, initialClipboard: initialClipboard, apiKey: apiKey, claudeWorkspaceID: claudeWorkspaceID, codexModel: model)
            return
        }
        // An imported meeting always gets its questions, whatever the setting: its speakers need checking.
        if ProviderSettings.shared.clarificationInterviewEnabled || choice != nil || openedNote?.importSource != nil {
            let provider = selectedProvider
            // With history on, the interview is saved on the note as it goes, and an unfinished one picks up where it stopped (S14).
            guard let saved = prepared ?? prepareInterview() else { return }
            let sheet = InterviewWindow(source: text, context: context, provider: provider, model: model, apiKey: apiKey, workspaceID: claudeWorkspaceID, resources: Bundle.main.resourceURL!,
                                        resuming: saved.resuming, sourceRevisionID: saved.sourceRevisionID)
            interview = sheet
            mode = .processing; preview.isEditable = false; preview.allowsTranscriptPaste = false
            contextEditor.isEditable = false
            showProcessing(action, text: text)
            if let noteID = saved.noteID {
                sheet.onProgress = { [weak self] progress in self?.interviewAutosaver?.update(InterviewDraft(noteID: noteID, json: progress.json())) }
            }
            sheet.onPresent = { [weak self] in self?.stopInterviewProgress() }
            sheet.onInitialFailure = { [weak self, weak sheet] error in
                guard let self else { return }
                let failedInterviewUsage = sheet?.usage ?? InterviewUsage()
                self.interview = nil
                self.endInterview(saved, progress: nil)
                self.stopInterviewProgress()
                self.showInputControls()
                self.showError(error)
                self.skipInterviewButton.title = "Continue without questions"
                self.skipInterviewButton.isHidden = false
                self.continueWithoutQuestions = { [weak self] in
                    self?.beginSummary(action, text: text, context: context, clarifications: [], interviewUsage: failedInterviewUsage, initialClipboard: initialClipboard, apiKey: apiKey, claudeWorkspaceID: claudeWorkspaceID, codexModel: model)
                }
            }
            sheet.onFinish = { [weak self, weak sheet] answers, usage in
                guard let self else { return }
                self.interview = nil
                self.endInterview(saved, progress: sheet?.progress)
                self.stopInterviewProgress()
                self.clarificationRetry = (text, context, provider, answers, usage)
                self.beginSummary(action, text: text, context: context, clarifications: answers, interviewUsage: usage, initialClipboard: initialClipboard, apiKey: apiKey, claudeWorkspaceID: claudeWorkspaceID, codexModel: model)
            }
            sheet.onCancel = { [weak self, weak sheet] in
                guard let self else { return }
                self.interview = nil
                self.endInterview(saved, progress: sheet?.progress)
                self.stopInterviewProgress()
                self.showInputControls()
                self.detail.stringValue = saved.noteID != nil && (sheet?.progress.hasQuestions ?? false)
                    ? "Cancelled. Your answers are saved in this note’s Questions."
                    : "Cancelled. Your original text and clipboard are unchanged."
                self.refreshLibraryControls()
            }
            sheet.start(on: window)
            return
        }
        beginSummary(action, text: text, context: context, clarifications: [], interviewUsage: InterviewUsage(), initialClipboard: initialClipboard, apiKey: apiKey, claudeWorkspaceID: claudeWorkspaceID, codexModel: model)
    }

    func stopInterviewProgress() {
        timer?.invalidate(); timer = nil
        spinner.stopAnimation(nil); spinner.isHidden = true
        progress.isHidden = true
        cancelButton.isHidden = true
        skipInterviewButton.isHidden = true
    }

    func showProcessing(_ action: Operation, text: String, since: Date = Date()) {
        leaveSavedResult()
        clearRecovery()
        providerInfoPopover.close(); providerInfoButton.isHidden = true
        window.makeFirstResponder(preview)
        contextSection.isHidden = true
        started = since
        let words = text.split(whereSeparator: \.isWhitespace).count
        switch action {
        case .format: break
        case .local: detail.stringValue = "Summarizing on this Mac. Your clipboard will update when it’s ready."
        case .codex: detail.stringValue = "Summarizing with Codex. Your clipboard will update when it’s ready."
        case .claude: detail.stringValue = "Summarizing with Claude. Your clipboard will update when it’s ready."
        case .openAI: detail.stringValue = "Summarizing with OpenAI. Your clipboard will update when it’s ready."
        }
        if library != nil && action != .format {
            detail.stringValue = detail.stringValue.replacingOccurrences(of: "Your clipboard will update when it’s ready.",
                                                                         with: "You can open other notes meanwhile. It’s copied if this note is still open when it’s ready.")
        }
        if interview != nil { detail.stringValue = "Checking for questions with \(selectedProvider.displayName)…" }
        skipInterviewButton.isHidden = interview == nil
        progress.stringValue = "\(words.formatted()) words · 0:00 elapsed"; progress.isHidden = false
        spinner.isHidden = false; spinner.startAnimation(nil)
        formatButton.isHidden = true; summarizeButton.isHidden = true; providerPicker.isHidden = true
        copyButton.isHidden = true; newButton.isHidden = true; restoreButton.isHidden = true
        cancelButton.isHidden = false; cancelButton.isEnabled = true
        refreshCommandBar()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let elapsed = Int(Date().timeIntervalSince(self.started))
            let parts = self.operation == .local && self.totalChunks > 0
                ? " · \(self.completedChunks)/\(self.totalChunks) parts" : ""
            self.progress.stringValue = "\(words.formatted()) words · \(elapsed / 60):\(String(format: "%02d", elapsed % 60)) elapsed\(parts)"
        }
    }

    func beginSummary(_ action: Operation, text: String, context: String, clarifications: [Clarification], interviewUsage: InterviewUsage, initialClipboard: ClipboardSnapshot, apiKey: String?, claudeWorkspaceID: String?, codexModel: String?) {
        if let summaryStarter { summaryStarter(text, context, clarifications); return }
        self.interviewUsage = interviewUsage
        snapshot = initialClipboard
        raw = text; rich = nil; resultMarkdown = nil; lastWrite = nil
        // The title's date: the note's meeting date, else now. Captured before the run, so a
        // summary that finishes after midnight keeps its day. Both render paths use it.
        summaryDate = prepareLibrarySummary(date: Date())
        let answers = InterviewSession.summaryText(clarifications)
        resultContext = [SummaryContext.normalized(context), answers.isEmpty ? "" : "Clarifications\n" + answers].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let token = UUID(); jobID = token
        mode = .processing; preview.isEditable = false; preview.allowsTranscriptPaste = false
        showProcessing(action, text: text)
        run = SummaryRun(token: token, noteID: summaryTarget?.noteID, operation: action, date: summaryDate!, text: text,
                         context: resultContext, snapshot: initialClipboard, started: started)
        if action == .local {
            if #available(macOS 26.0, *) {
                localTask = Task { @MainActor [weak self] in
                    do {
                        var usage: TokenUsage?
                        let note = try await LocalSummarizer.run(text, context: context, clarifications: clarifications, onUsage: { usage = $0 }) { [weak self] completed, total in
                            guard let self, self.jobID == token else { return }
                            self.completedChunks = completed; self.totalChunks = total
                        }
                        self?.finish(token, result: .success(note), usage: usage)
                    } catch {
                        self?.finish(token, result: .failure(error))
                    }
                }
            } else {
                finish(token, result: .failure(AppError.message("On-device summaries require macOS 26 or later.")))
            }
        } else if action == .codex {
            let worker = CodexRunner(); runner = worker
            let resources = Bundle.main.resourceURL!
            let model = codexModel
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var usage: TokenUsage?
                let result = Result { try worker.run(transcript: text, context: context, clarifications: clarifications, resources: resources, model: model, onUsage: { usage = $0 }) }
                let reportedUsage = usage
                DispatchQueue.main.async { self?.finish(token, result: result, usage: reportedUsage) }
            }
        } else if action == .openAI, let key = apiKey {
            let worker = OpenAIRunner(); apiRunner = worker
            let resources = Bundle.main.resourceURL!
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var usage: TokenUsage?
                let result = Result { try worker.run(transcript: text, context: context, clarifications: clarifications, resources: resources, apiKey: key, onUsage: { usage = $0 }) }
                let reportedUsage = usage
                DispatchQueue.main.async { self?.finish(token, result: result, usage: reportedUsage) }
            }
        } else if let key = apiKey {
            let worker = ClaudeRunner(); apiRunner = worker
            let resources = Bundle.main.resourceURL!
            let workspaceID = claudeWorkspaceID
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var usage: TokenUsage?
                let result = Result { try worker.run(transcript: text, context: context, clarifications: clarifications, resources: resources, apiKey: key, workspaceID: workspaceID, onUsage: { usage = $0 }) }
                let reportedUsage = usage
                DispatchQueue.main.async { self?.finish(token, result: result, usage: reportedUsage) }
            }
        }
    }
    func finish(_ token: UUID, result: Result<Summary, Error>, usage: TokenUsage? = nil) {
        guard jobID == token else { return }
        timer?.invalidate(); timer = nil; runner = nil; apiRunner = nil; localTask = nil; jobID = nil
        completedChunks = 0; totalChunks = 0
        let finishedRun = run
        run = nil
        // The editor moved on to another note or state: save the result without touching it.
        if mode != .processing, let finishedRun {
            finishInBackground(finishedRun, result: result, usage: usage)
            return
        }
        spinner.stopAnimation(nil); spinner.isHidden = true; progress.isHidden = true
        cancelButton.isHidden = true
        switch result {
        case .success(let note):
            display(note)
            let elapsed = Int(Date().timeIntervalSince(started))
            let words = raw?.split(whereSeparator: \.isWhitespace).count ?? 0
            let tokens = interviewUsage.including(usage).map { "\($0.input.formatted()) input / \($0.output.formatted()) output tokens" } ?? "Complete token usage unavailable"
            progress.stringValue = "\(words.formatted()) words · \(elapsed / 60):\(String(format: "%02d", elapsed % 60)) elapsed · \(tokens)"
            progress.toolTip = "Provider-reported usage includes interview requests, instructions, context, and the summary. Elapsed time covers summary generation only. Cancelled or unreported requests make the total unavailable. For on-device summaries, counts include all portions and overview passes. Token counts are not prices or remaining account limits."
            providerExplanation += "\n\n" + progress.stringValue + "\nElapsed time covers summary generation only. Token counts include reported interview usage."
            progress.isHidden = true
            copyWhenReady()
            recordLibrarySummary(note, usage: interviewUsage.including(usage), run: finishedRun)
            NSSound(named: "Glass")?.play(); NSApp.requestUserAttention(.informationalRequest)
        case .failure(let error):
            summaryTarget = nil
            if var retry = clarificationRetry {
                retry.usage.record(usage)
                clarificationRetry = retry
            }
            showInputControls()
            if error is CancellationError { detail.stringValue = "Cancelled. Your transcript is still here and your clipboard is unchanged." }
            else if operation == .local && !(error is AppError) {
                showError(AppError.message("Apple Intelligence couldn’t finish. Your text and clipboard were kept. Try again or choose another summarizer."))
            } else {
                showError(error)

            }
        }
    }
    func display(_ note: Summary) {
        resultMarkdown = SummaryMarkdown.markdown(note, date: summaryDate ?? Date())
        displayRich(NoteRenderer.render(note, date: summaryDate ?? Date()))
    }
    func copyWhenReady() {
        guard let rich else { return }
        do {
            let copied = try ClipboardOutput.write(rich, to: .general, expectedChange: snapshot?.changeCount)
            if copied {
                lastWrite = NSPasteboard.general.changeCount; restoreButton.isHidden = false
                detail.stringValue = "Copied. Paste into Apple Notes with ⌘V."
            } else {
                detail.stringValue = "Ready. Your newer clipboard was kept. Choose \(copyButton.title) to copy."
            }
        } catch { showError(error) }
    }
    func displayRich(_ rendered: NSAttributedString) {
        // The live editor loads again from the saved note once the result is recorded.
        leaveSavedResult()
        showingQuestions = false
        progress.isHidden = true
        providerInfoPopover.close(); providerInfoButton.isHidden = true
        providerAttribution.isHidden = false
        resultInfoButton.isHidden = operation == .format
        preview.isEditable = false
        clearRecovery()
        (preview.enclosingScrollView as? EditorScrollView)?.showsEditingBackground = false
        rich = rendered
        switch operation {
        case .format:
            privacy.stringValue = "Formatted on your Mac"
            providerExplanation = "Formatted on your Mac. No AI was used."
        case .local:
            privacy.stringValue = "Summarized with Apple Intelligence"
            providerExplanation = "Summarized on this Mac with Apple Intelligence. Formatting also happened here."
        case .codex:
            privacy.stringValue = "Summarized with Codex"
            providerExplanation = "Summarized with your Codex account through OpenAI. Formatting happened on your Mac."
        case .claude:
            privacy.stringValue = "Summarized with Claude"
            providerExplanation = "Summarized with your API key through Anthropic. Formatting happened on your Mac."
        case .openAI:
            privacy.stringValue = "Summarized with OpenAI"
            providerExplanation = "Summarized with your API key through OpenAI. Formatting happened on your Mac."
        }
        copyButton.title = operation == .format ? "Copy formatted text" : "Copy summary"
        sourceLabel.stringValue = operation == .format ? "Formatted text" : "Summary"
        preview.setAccessibilityLabel(sourceLabel.stringValue + ", read only")
        let screen = NSMutableAttributedString(attributedString: NoteRenderer.previewText(rich!))
        screen.addAttribute(.foregroundColor, value: NSColor.textColor, range: NSRange(location: 0, length: screen.length))
        updatingText = true
        preview.textStorage?.setAttributedString(screen)
        preview.setSelectedRange(NSRange(location: 0, length: 0))
        preview.scrollToBeginningOfDocument(nil)
        preview.undoManager?.removeAllActions()
        updatingText = false
        mode = .result; preview.isEditable = false; preview.allowsTranscriptPaste = true
        positionActionButtons(forResult: true)
        window.makeFirstResponder(preview)
        contextSection.isHidden = operation == .format || resultContext.isEmpty
        if !contextSection.isHidden {
            contextEditor.string = resultContext
            contextExpanded = false
        }
        refreshContextControls()
        formatButton.isHidden = true; formatButton.keyEquivalent = ""
        providerPicker.isHidden = true
        copyButton.isHidden = false; copyButton.keyEquivalent = "\r"
        summarizeButton.isHidden = true; summarizeButton.keyEquivalent = ""
        window.defaultButtonCell = copyButton.cell as? NSButtonCell
        newButton.isHidden = false; newButton.isEnabled = true
        refreshCommandBar()
        NSAccessibility.post(element: preview, notification: .valueChanged)
    }
    func showError(_ error: Error) {
        detail.stringValue = error.localizedDescription
        if mode == .input {
            retryButton.title = "Retry"; otherProviderButton.isHidden = true
            retryButton.isHidden = preview.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            retryButton.action = operation == .format ? #selector(formatInput) : #selector(summarizeInput)
            recoverySettingsButton.isHidden = operation == .format
            // An unavailable provider offers waiting (Try Again) or another provider.
            if (error as? AppError)?.isUnavailable == true, operation != .format {
                retryButton.title = "Try Again"
                otherProviderButton.isHidden = false
                recoverySettingsButton.isHidden = true
            }
        }
        NSAccessibility.post(element: detail, notification: .announcementRequested,
            userInfo: [.announcement: error.localizedDescription, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    @objc func copyContext() { copyContextText(selectionOnly: false) }
    func copyContextText(selectionOnly: Bool) {
        guard mode == .result, operation != .format, !resultContext.isEmpty else { return }
        var text = resultContext
        if selectionOnly {
            let range = contextEditor.selectedRange()
            guard range.length > 0, NSMaxRange(range) <= (text as NSString).length else { return }
            text = (text as NSString).substring(with: range)
        }
        do {
            let beforeCopy = ClipboardSnapshot(.general)
            let backup = lastWrite == beforeCopy.changeCount ? snapshot : beforeCopy
            guard try ClipboardOutput.writePlainText(text, to: .general, expectedChange: beforeCopy.changeCount) else {
                detail.stringValue = "Your clipboard changed while copying. Choose Copy context to try again."
                return
            }
            snapshot = backup
            lastWrite = NSPasteboard.general.changeCount; restoreButton.isHidden = false
            detail.stringValue = "Context copied. Choose Copy summary to copy your notes."
        } catch { showError(error) }
    }
    @objc func cancel() {
        if let interview { interview.cancel(); return }
        runner?.cancel(); apiRunner?.cancel(); localTask?.cancel()
        cancelButton.isEnabled = false; detail.stringValue = "Cancelling…"
    }
    @objc func copyMarkdown() {
        guard mode == .result, let resultMarkdown else { return }
        do {
            let beforeCopy = ClipboardSnapshot(clipboard)
            let backup = lastWrite == beforeCopy.changeCount ? snapshot : beforeCopy
            guard try NoteCopy.copyMarkdown(resultMarkdown, to: clipboard, expectedChange: beforeCopy.changeCount) else {
                detail.stringValue = "Your clipboard changed while copying. Choose Copy Markdown to try again."
                return
            }
            snapshot = backup
            lastWrite = clipboard.changeCount; restoreButton.isHidden = snapshot == nil
            detail.stringValue = "Markdown copied."
        } catch { showError(error) }
    }
    /// ⌘C and ⌘X in the summary editor: the selection formatted for Apple Notes, with its
    /// Markdown as plain text. Restore Previous Clipboard still brings back what was there
    /// before the first copy. False when nothing was copied, so Cut keeps the selection.
    func copyEditorSelection(_ range: NSRange) -> Bool {
        let markdown = summaryEditor.textView.string as NSString
        guard range.length > 0, NSMaxRange(range) <= markdown.length else { return false }
        let selected = markdown.substring(with: range)
        do {
            let beforeCopy = ClipboardSnapshot(clipboard)
            let backup = lastWrite == beforeCopy.changeCount ? snapshot : beforeCopy
            let copied: Bool
            if let formatted = try? NoteCopy.selection(of: markdown as String, range: range) {
                copied = try ClipboardOutput.write(formatted, to: clipboard, expectedChange: beforeCopy.changeCount, plainText: selected)
            } else {
                copied = try ClipboardOutput.writePlainText(selected, to: clipboard, expectedChange: beforeCopy.changeCount)
            }
            guard copied else {
                detail.stringValue = "Your clipboard changed while copying. Copy again."
                return false
            }
            snapshot = backup
            lastWrite = clipboard.changeCount; restoreButton.isHidden = snapshot == nil
            return true
        } catch { showError(error); return false }
    }
    @objc func copySummary() {
        guard mode == .result else { return }
        do {
            guard let rich = try richForCopy() else { return }
            let beforeCopy = ClipboardSnapshot(clipboard)
            let backup = lastWrite == beforeCopy.changeCount ? snapshot : beforeCopy
            guard try ClipboardOutput.write(rich, to: clipboard, expectedChange: beforeCopy.changeCount) else {
                detail.stringValue = "Your clipboard changed while copying. Choose \(copyButton.title) to try again."
                return
            }
            snapshot = backup
            lastWrite = clipboard.changeCount; restoreButton.isHidden = snapshot == nil
            detail.stringValue = "Copied. Paste into Apple Notes with ⌘V."
        } catch { showError(error) }
    }
    func copySelection() -> Bool {
        guard mode == .result, let rich, let screen = preview.textStorage else { return false }
        guard let range = NoteRenderer.sourceRange(for: preview.selectedRange(), in: screen),
              range.length > 0, NSMaxRange(range) <= rich.length else { return true }
        do {
            let beforeCopy = ClipboardSnapshot(.general)
            let backup = lastWrite == beforeCopy.changeCount ? snapshot : beforeCopy
            guard try ClipboardOutput.write(rich.attributedSubstring(from: range), to: .general, expectedChange: beforeCopy.changeCount) else {
                detail.stringValue = "Your clipboard changed while copying. Select the text and copy again."
                return true
            }
            snapshot = backup
            lastWrite = NSPasteboard.general.changeCount; restoreButton.isHidden = false
            detail.stringValue = "Your selected formatted text is on the clipboard. Paste it into Apple Notes with ⌘V."
        } catch { showError(error) }
        return true
    }
    @objc func restoreClipboard() {
        guard let snapshot else { return }
        guard lastWrite == clipboard.changeCount else {
            detail.stringValue = "Your clipboard has changed since the result was copied, so it was left alone."
            return
        }
        if snapshot.restore(to: clipboard) {
            lastWrite = nil; restoreButton.isHidden = true
            detail.stringValue = "Previous clipboard restored."
        } else { detail.stringValue = "Couldn't restore the clipboard. The result is still available here." }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard flushNote() else { return false }
        sender.orderOut(nil)
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        flushNote() ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) {
        automationServer?.stop()
        interview?.stop(); runner?.cancel(); apiRunner?.cancel(); localTask?.cancel()
        try? sourceAutosaver?.flush()
        try? bodyAutosaver?.flush()
        try? interviewAutosaver?.flush()
        leaveCurrentNote()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.regular)
app.delegate = delegate
app.run()
