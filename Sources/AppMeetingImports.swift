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
    private var revisedNotes: Set<UUID> = []
    private var store: LibraryStore?

    /// Whether Wispr Flow has a newer transcript for this note than the one it has (S42).
    func hasRevision(_ noteID: UUID) -> Bool { lifetime.withLock { revisedNotes.contains(noteID) } }

    /// Update Source: replaces the note's source with Wispr Flow's revised transcript, found by
    /// meeting id. Its context is updated too unless the person edited it. The summary stays as
    /// it is, shown as made from an older source.
    func updateSource(_ noteID: UUID, replacingEdits: Bool, completion: @escaping (Error?) -> Void) {
        guard let importer, let store else { completion(MeetingSourceError.notFound); return }
        work.async { [weak self] in
            var failure: Error?
            do {
                guard let (source, id) = importer.pendingRevision(noteID: noteID) else { throw MeetingSourceError.notFound }
                try importer.applyRevision(source: source, id: id) { meeting, entry in
                    try store.updateSource(noteID, from: meeting, imported: entry, replacingEdits: replacingEdits)
                }
            } catch { failure = error }
            self?.publishRevisions(importer)
            DispatchQueue.main.async { completion(failure) }
        }
    }

    private func publishRevisions(_ importer: MeetingImporter) {
        let pending = Set(importer.queue.entries.values.filter(\.hasPendingRevision).compactMap(\.noteID))
        lifetime.withLock { revisedNotes = pending }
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
        lifetime.withLock { generation += 1; problems = [:]; revisedNotes = [] }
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
            let revised = Set(importer.revised.map(\.noteID))
            self.publishRevisions(importer)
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
        updateSourceButton.isHidden = !pending
        updateSourceButton.isEnabled = canSwitchNotes && !isRunningSummary
        if pending { detail.stringValue = "Wispr Flow has a newer transcript of this meeting. Update Source to use it; the summary won’t change." }
    }

    @objc func updateSourceAction() { updateSourceFromMeeting(replacingEdits: false) }

    static func confirmReplaceSource(_ window: NSWindow, _ done: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Replace your edited source?"
        alert.informativeText = "You’ve changed this note’s source since it came from Wispr Flow. Update Source replaces it with Wispr Flow’s newer transcript."
        alert.addButton(withTitle: "Cancel")  // The default button, so Return never replaces edits.
        alert.addButton(withTitle: "Update Source").keyEquivalent = ""
        alert.buttons[0].keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { done($0 == .alertSecondButtonReturn) }
    }

    func updateSourceFromMeeting(replacingEdits: Bool) {
        guard let id = currentNoteID, canSwitchNotes, flushNote() else { return }
        updateSourceButton.isEnabled = false
        meetingImports.updateSource(id, replacingEdits: replacingEdits) { [weak self] error in
            guard let self else { return }
            if case LibraryError.sourceEditedSinceImport? = error {
                self.confirmReplaceSource(self.window) { replace in
                    if replace { self.updateSourceFromMeeting(replacingEdits: true) } else { self.refreshSourceUpdate() }
                }
                return
            }
            if let error { self.showError(error); self.refreshSourceUpdate(); return }
            guard self.currentNoteID == id else { return }
            self.loadOpenNote(state: .source)
            self.library?.reload()
            self.detail.stringValue = "Source updated from Wispr Flow. The summary wasn’t changed."
        }
    }
}
