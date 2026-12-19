import AppKit
import UserNotifications

/// Runs the meeting importer (S41) while note history is on and a meeting source is switched
/// on: when the app opens, when the Mac wakes, soon after Wispr Flow writes a transcript, and
/// once a minute. Detection stops while Note Ferry is quit and catches up on the next launch.
final class MeetingImportService: NSObject, UNUserNotificationCenterDelegate {
    let settings: MeetingSourceSettings
    let wispr: WisprFlowSource
    /// Opens a note from a notification.
    var onOpenNote: ((UUID) -> Void)?
    /// Meetings were imported: refresh the list.
    var onImported: (() -> Void)?
    /// Wispr Flow revised imported meetings (S42): refresh the open note if it's one of them.
    var onRevised: ((Set<UUID>) -> Void)?
    /// The default summarizer, for the provider saved with a waiting question.
    var provider: () -> SummaryProvider = { ProviderSettings.shared.defaultProvider }
    private let work = DispatchQueue(label: "me.nieder.note-ferry.meeting-imports")
    private var importer: MeetingImporter?
    private var timer: Timer?
    private var folderWatch: DispatchSourceFileSystemObject?
    private var nudgeCheck: DispatchWorkItem?
    private var settleCheck: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    /// Bumped when imports stop. A pass begun before then saves and announces nothing, and the
    /// lock makes a save and a stop take turns, so nothing is saved once `stop()` returns.
    private let lifetime = NSLock()
    private var generation = 0
    private var problems: [String: String] = [:]
    /// Notes with a revision waiting, and the revision's token.
    private var revisedNotes: [UUID: String] = [:]
    private var store: LibraryStore?

    /// Whether Wispr Flow has a newer transcript for this note than the one it has (S42).
    func hasRevision(_ noteID: UUID) -> Bool { lifetime.withLock { revisedNotes[noteID] != nil } }

    /// The revision Update Source would apply to this note, to confirm against later. Read from
    /// the published snapshot, so it never waits on a check in progress.
    func revisionToken(_ noteID: UUID) -> String? { lifetime.withLock { revisedNotes[noteID] } }

    /// Update Source: replaces the note's source with Wispr Flow's revised transcript, found by
    /// meeting id, if it's still the revision `token` names and the note is still at `revision`.
    /// Its context is updated too unless the person edited it. The summary stays as it is.
    /// Runs on the import queue, so the window never waits on it; `completion` is on main.
    func updateSource(_ noteID: UUID, token: String, revision: UUID?, replacingEdits: Bool, completion: @escaping (Error?) -> Void) {
        guard let importer, let store else { completion(MeetingSourceError.changed); return }
        let started = lifetime.withLock { generation }
        work.async { [weak self] in
            guard let self else { return }
            var failure: Error?
            do {
                guard let (source, id) = importer.pendingRevision(noteID: noteID) else { throw MeetingSourceError.changed }
                try importer.applyRevision(source: source, id: id, token: token) { meeting, entry in
                    try self.lifetime.withLock {
                        guard self.generation == started else { throw MeetingSourceError.changed }
                        try store.updateSource(noteID, from: meeting, importedSource: entry.sourceFingerprint, importedContext: entry.contextFingerprint,
                                               replacingEdits: replacingEdits, expectedRevision: revision)
                    }
                }
            } catch { failure = error }
            let changed = self.publishRevisions(importer, generation: started)
            DispatchQueue.main.async {
                if !changed.isEmpty { self.onRevised?(changed) }
                completion(failure)
            }
        }
    }

    /// Replaces the revised-notes snapshot, unless imports stopped since `generation`. Returns
    /// the notes whose notice should appear or go.
    private func publishRevisions(_ importer: MeetingImporter, generation started: Int) -> Set<UUID> {
        var pending: [UUID: String] = [:]
        for entry in importer.queue.entries.values { if let id = entry.noteID, let token = entry.pendingSourceFingerprint { pending[id] = token } }
        return lifetime.withLock {
            guard generation == started else { return [] }
            defer { revisedNotes = pending }
            return Set(revisedNotes.keys).union(pending.keys).filter { revisedNotes[$0] != pending[$0] }
        }
    }

    init(settings: MeetingSourceSettings = .shared, wispr: WisprFlowSource = WisprFlowSource()) {
        self.settings = settings; self.wispr = wispr
        super.init()
    }

    static var queueURL: URL? {
        try? LibraryStore.defaultDirectory().deletingLastPathComponent().appendingPathComponent("meeting-imports.json")
    }

    /// The last problem reading a source, to show in Settings. Never waits on a pass in progress.
    var lastError: String? { lifetime.withLock { problems[WisprFlowSource.sourceID] } }

    /// Starts or stops watching to match the settings. Safe to call again at any time.
    func update(store: LibraryStore?) {
        guard let store else {
            // History is off: meetings that end meanwhile are never imported, even once it's back.
            if settings.isEnabled(WisprFlowSource.sourceID) {
                settings.pause(WisprFlowSource.sourceID)
                dropWaiting(source: WisprFlowSource.sourceID)
            }
            stop(); return
        }
        guard settings.isEnabled(WisprFlowSource.sourceID), let queueURL = Self.queueURL else { stop(); return }
        settings.resume(WisprFlowSource.sourceID)
        self.store = store
        if importer == nil {
            let provider = self.provider
            importer = MeetingImporter(sources: [wispr], settings: settings, queue: MeetingQueue(url: queueURL)) { meeting in
                try store.importMeeting(meeting, provider: provider())
            }
            importer?.noteContent = { id in
                guard let note = try? store.note(id) else { return nil }
                return ((try? store.source(for: id))??.text, note.contextText)
            }
            timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.check() }
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.check()
            }
            UNUserNotificationCenter.current().delegate = self
        }
        watchFolder()
        check()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        folderWatch?.cancel(); folderWatch = nil
        nudgeCheck?.cancel(); nudgeCheck = nil
        settleCheck?.cancel(); settleCheck = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        importer = nil
        store = nil
        lifetime.withLock { generation += 1; problems = [:]; revisedNotes = [:] }
    }

    /// A switch was turned off: forget its waiting meetings. Meetings already imported stay
    /// known, so turning it back on never imports them twice.
    func dropWaiting(source: String) {
        guard let url = Self.queueURL else { return }
        work.async {
            let queue = MeetingQueue(url: url)
            queue.dropWaiting(source: source)
            try? queue.save()
        }
    }

    /// Folder events are only a nudge: a check follows a few seconds after Wispr Flow writes.
    private func watchFolder() {
        guard folderWatch == nil, let url = wispr.watchURL else { return }
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in self?.checkSoon() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        folderWatch = source
    }

    private func checkSoon() {
        nudgeCheck?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.nudgeCheck = nil; self?.check() }
        nudgeCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: item)
    }

    func check() {
        guard let importer else { return }
        let started = lifetime.withLock { generation }
        work.async { [weak self] in
            guard let self else { return }
            guard self.lifetime.withLock({ self.generation == started }) else { return }
            // Each save holds the lock, so it either finishes before a stop or doesn't happen.
            let made = importer.reconcile(gate: { save in
                try self.lifetime.withLock {
                    guard self.generation == started else { return false }
                    try save()
                    return true
                }
            })
            let problem = importer.lastError[WisprFlowSource.sourceID]
            let current = self.lifetime.withLock {
                guard self.generation == started else { return false }
                self.problems[WisprFlowSource.sourceID] = problem
                return true
            }
            guard current else { return }
            let revised = self.publishRevisions(importer, generation: started)
            // A meeting seen this pass is settling: look again once it has had time to.
            let next = importer.nextCheck?.timeIntervalSinceNow
            DispatchQueue.main.async {
                guard self.lifetime.withLock({ self.generation == started }) else { return }
                if let next, next < 60 { self.checkAfter(max(1, next + 1)) }
                if !revised.isEmpty { self.onRevised?(revised) }
                guard !made.isEmpty else { return }
                self.onImported?()
                for note in made { self.notify(note) }
            }
        }
    }

    private func checkAfter(_ seconds: TimeInterval) {
        guard settleCheck == nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.settleCheck = nil; self?.check() }
        settleCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    // MARK: Notifications

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// "Ready to summarize", with the meeting's title unless that's turned off. Never any of the
    /// transcript or speakers' names.
    private func notify(_ note: MeetingImporter.Imported) {
        let content = UNMutableNotificationContent()
        content.title = "Ready to summarize"
        content.body = settings.showTitlesInNotifications ? note.title : "A Wispr Flow meeting arrived in Note Ferry."
        content.userInfo = ["noteID": note.noteID.uuidString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: note.noteID.uuidString, content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        // Only while imports are running: with history off there's no note to open, and opening
        // one would clear the plain editor.
        if importer != nil, let text = response.notification.request.content.userInfo["noteID"] as? String, let id = UUID(uuidString: text) {
            DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true); self.onOpenNote?(id) }
        }
        completionHandler()
    }
}

extension AppDelegate {
    /// Starts or stops meeting imports to match history and the Meeting sources switches.
    func applyMeetingSources() {
        meetingImports.onOpenNote = { [weak self] id in
            // The note has to still be there, with history on: otherwise opening it would clear the editor.
            guard let self, let store = self.libraryStore, (try? store.note(id)) != nil else { return }
            self.window.makeKeyAndOrderFront(nil)
            self.openNote(id)
        }
        meetingImports.onImported = { [weak self] in self?.library?.reload() }
        meetingImports.onRevised = { [weak self] notes in
            guard let self, let id = self.currentNoteID, notes.contains(id) else { return }
            self.refreshSourceUpdate()
        }
        meetingImports.update(store: libraryStore)
    }

    // MARK: Update Source (S42)

    /// Shows the notice and Update Source when Wispr Flow has revised the open note's meeting.
    func refreshSourceUpdate() {
        let pending = library != nil && !viewingDeletedNote && mode != .processing
            && currentNoteID.map(noteHasRevision) == true
        let notice = "Wispr Flow has a newer transcript of this meeting. Update Source to use it; the summary won’t change."
        updateSourceButton.isHidden = !pending
        updateSourceButton.isEnabled = canSwitchNotes && !isRunningSummary
        if pending { detail.stringValue = notice } else if detail.stringValue == notice { detail.stringValue = "" }
    }

    @objc func updateSourceAction() {
        guard sourceUpdateNoteID == nil, let id = currentNoteID, canSwitchNotes, !isRunningSummary, flushNote(),
              let token = sourceRevisionToken(id) else { refreshSourceUpdate(); return }
        updateSource(id, token: token, revision: openedNote?.revisionID, replacingEdits: false)
    }

    /// While the update runs the note can't be edited, switched or summarized, so it can't
    /// overwrite anything typed meanwhile. The window stays responsive.
    func updateSource(_ id: UUID, token: String, revision: UUID?, replacingEdits: Bool) {
        let operation = beginSourceUpdate(id)
        applySourceUpdate(id, token, revision, replacingEdits) { [weak self] error in
            // Ignored once history was turned off or deleted meanwhile: that note's view is gone.
            guard let self, self.endSourceUpdate(operation) else { return }
            switch error {
            case LibraryError.sourceEditedSinceImport?:
                // The question is part of the update: history going away dismisses it and retires its answer.
                let asking = UUID()
                self.sourceConfirm = (asking, id, nil)
                let dismiss = self.confirmReplaceSource(self.window) { [weak self] replace in
                    guard let self, self.sourceConfirm?.operation == asking else { return }
                    self.sourceConfirm = nil
                    // Only for the note, revision and local version that asked, if none changed meanwhile.
                    guard replace, self.currentNoteID == id, self.sourceUpdateNoteID == nil, self.canSwitchNotes, !self.isRunningSummary,
                          self.flushNote(), self.sourceRevisionToken(id) == token, self.openedNote?.revisionID == revision else {
                        self.refreshSourceUpdate(); return
                    }
                    self.updateSource(id, token: token, revision: revision, replacingEdits: true)
                }
                if self.sourceConfirm?.operation == asking { self.sourceConfirm?.dismiss = dismiss }
            case MeetingSourceError.changed?, LibraryError.staleRevision?:
                self.refreshSourceUpdate()
                if self.currentNoteID == id { self.detail.stringValue = "This transcript or note changed. Nothing was replaced; Update Source comes back once Wispr Flow’s version settles." }
            case let error?:
                self.showError(error); self.refreshSourceUpdate()
            case nil:
                guard self.currentNoteID == id else { return }
                self.loadOpenNote(state: .source)
                self.library?.reload()
                self.detail.stringValue = "Source updated from Wispr Flow. The summary wasn’t changed."
            }
        }
    }

    /// Asks, and returns how to dismiss this question (and only it) without an answer.
    static func confirmReplaceSource(_ window: NSWindow, _ done: @escaping (Bool) -> Void) -> () -> Void {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Replace your edited source?"
        alert.informativeText = "You’ve changed this note’s source since it came from Wispr Flow. Update Source replaces it with Wispr Flow’s newer transcript."
        alert.addButton(withTitle: "Cancel")  // The default button, so Return never replaces edits.
        alert.addButton(withTitle: "Update Source").keyEquivalent = ""
        alert.buttons[0].keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { done($0 == .alertSecondButtonReturn) }
        return { [weak window, weak alert] in
            guard let window, let sheet = alert?.window else { return }
            // A question queued behind another sheet is already this window's (sheetParent), and
            // ending it takes it out of the queue, so it never shows: checked with real sheets.
            if sheet.sheetParent === window { window.endSheet(sheet, returnCode: .cancel) }
            else { sheet.orderOut(nil) }
        }
    }

    /// While an update is out, a sheet covers the window, so no editor, field, toolbar button or
    /// paste reaches the note, in any view. Editors keep their own state: nothing to restore.
    private func beginSourceUpdate(_ id: UUID) -> UUID {
        let operation = UUID()
        sourceUpdate = (operation, id)
        updateSourceButton.isEnabled = false
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 64), styleMask: [.titled], backing: .buffered, defer: true)
        let spinner = NSProgressIndicator(frame: NSRect(x: 20, y: 24, width: 16, height: 16))
        spinner.style = .spinning; spinner.controlSize = .small; spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: "Updating source from Wispr Flow…")
        label.frame = NSRect(x: 46, y: 22, width: 236, height: 20)
        sheet.contentView?.addSubview(spinner); sheet.contentView?.addSubview(label)
        sourceUpdateSheet = sheet
        window.beginSheet(sheet)
        return operation
    }

    /// Ends the update if it's still `operation`. False when history was closed or deleted meanwhile.
    @discardableResult
    func endSourceUpdate(_ operation: UUID? = nil) -> Bool {
        if operation == nil, sourceConfirm != nil {
            // Teardown: the replace question goes too, and its answer is ignored.
            let dismiss = sourceConfirm?.dismiss
            sourceConfirm = nil
            dismiss?()
        }
        guard let current = sourceUpdate, operation == nil || current.operation == operation else { return false }
        sourceUpdate = nil
        if let sheet = sourceUpdateSheet { window.endSheet(sheet) }
        sourceUpdateSheet = nil
        return true
    }
}
