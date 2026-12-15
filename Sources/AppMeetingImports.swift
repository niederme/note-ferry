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
    /// The default summarizer, for the provider saved with a waiting question.
    var provider: () -> SummaryProvider = { ProviderSettings.shared.defaultProvider }
    private let work = DispatchQueue(label: "me.nieder.note-ferry.meeting-imports")
    private var importer: MeetingImporter?
    private var timer: Timer?
    private var folderWatch: DispatchSourceFileSystemObject?
    private var pendingCheck: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?

    init(settings: MeetingSourceSettings = .shared, wispr: WisprFlowSource = WisprFlowSource()) {
        self.settings = settings; self.wispr = wispr
        super.init()
    }

    static var queueURL: URL? {
        try? LibraryStore.defaultDirectory().deletingLastPathComponent().appendingPathComponent("meeting-imports.json")
    }

    /// The last problem reading a source, to show in Settings.
    var lastError: String? { work.sync { importer?.lastError[WisprFlowSource.sourceID] } }

    /// Starts or stops watching to match the settings. Safe to call again at any time.
    func update(store: LibraryStore?) {
        let wanted = store != nil && settings.isEnabled(WisprFlowSource.sourceID)
        guard wanted, let store, let queueURL = Self.queueURL else { stop(); return }
        if importer == nil {
            let provider = self.provider
            importer = MeetingImporter(sources: [wispr], settings: settings, queue: MeetingQueue(url: queueURL)) { meeting in
                let made = try store.importMeeting(source: meeting.source, id: meeting.id, text: meeting.sourceText, context: meeting.context,
                                                   date: meeting.startedAt, dateSource: meeting.dateSource,
                                                   questions: meeting.speakerQuestions, provider: provider())
                return (made.note.id, made.isNew)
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
        pendingCheck?.cancel(); pendingCheck = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        work.sync { importer = nil }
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
        pendingCheck?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.check() }
        pendingCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: item)
    }

    func check() {
        work.async { [weak self] in
            guard let self, let importer = self.importer else { return }
            let made = importer.reconcile()
            // The transcript must settle first, so look again once it has had time to.
            let settling = importer.queue.entries.values.contains { $0.state == .waiting && $0.stampSeenAt != nil }
            DispatchQueue.main.async {
                if settling { self.checkAfter(importer.settleTime + 2) }
                guard !made.isEmpty else { return }
                self.onImported?()
                for note in made { self.notify(note) }
            }
        }
    }

    private func checkAfter(_ seconds: TimeInterval) {
        guard pendingCheck == nil || pendingCheck!.isCancelled else { return }
        let item = DispatchWorkItem { [weak self] in self?.pendingCheck = nil; self?.check() }
        pendingCheck = item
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
        if let text = response.notification.request.content.userInfo["noteID"] as? String, let id = UUID(uuidString: text) {
            DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true); self.onOpenNote?(id) }
        }
        completionHandler()
    }
}

extension AppDelegate {
    /// Starts or stops meeting imports to match history and the Meeting sources switches.
    func applyMeetingSources() {
        meetingImports.onOpenNote = { [weak self] id in
            guard let self else { return }
            self.window.makeKeyAndOrderFront(nil)
            self.openNote(id)
        }
        meetingImports.onImported = { [weak self] in self?.library?.reload() }
        meetingImports.update(store: libraryStore)
    }
}
