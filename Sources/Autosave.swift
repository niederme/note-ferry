import Foundation

/// When an unsaved change is written. A save happens `idleDelay` after typing pauses, and never
/// later than `maxInterval` after the first unsaved change, so continuous typing still saves
/// about once a second and a crash or force quit loses at most about that much.
struct AutosavePolicy: Equatable {
    var idleDelay: TimeInterval = 1
    var maxInterval: TimeInterval = 1

    func deadline(firstUnsavedChange: Date, lastChange: Date) -> Date {
        min(lastChange.addingTimeInterval(idleDelay), firstUnsavedChange.addingTimeInterval(maxInterval))
    }
}

/// Saves the latest value of something being edited (a note body, interview answers) without a
/// Save command. Changes arrive from any thread; saves run on the autosaver's own serial queue,
/// never the main thread. `flush()` saves at once, for switching notes, closing, sleep and quit.
///
/// A failed save keeps the value pending and reports the error; nothing is dropped. The next
/// change, `retry()` or `flush()` tries again. Saves are silent when they work.
final class Autosaver<Value>: @unchecked Sendable {
    typealias Save = (Value) throws -> Void

    let policy: AutosavePolicy
    private let queue: DispatchQueue
    private let now: () -> Date
    private let saveValue: Save
    private let onFailure: (Error) -> Void
    private let onSaved: () -> Void

    // State, touched only on `queue`.
    private var pending: Value?
    private var generation = 0
    private var firstUnsavedChange: Date?
    private var lastChange: Date?
    private var scheduled: DispatchWorkItem?
    private var failing = false

    init(policy: AutosavePolicy = AutosavePolicy(), label: String = "me.nieder.note-ferry.autosave",
         now: @escaping () -> Date = Date.init,
         save: @escaping Save, onSaved: @escaping () -> Void = {}, onFailure: @escaping (Error) -> Void = { _ in }) {
        self.policy = policy
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
        self.now = now
        self.saveValue = save
        self.onSaved = onSaved
        self.onFailure = onFailure
    }

    /// Records the newest value. Only the latest value is ever written.
    func update(_ value: Value) {
        let time = now()
        queue.async {
            self.pending = value
            self.generation += 1
            if self.firstUnsavedChange == nil { self.firstUnsavedChange = time }
            self.lastChange = time
            self.schedule()
        }
    }

    /// Saves any pending value now and waits for it. Throws when the save fails, with the value
    /// still pending, so the caller can offer Try Again, Copy Text or Discard.
    func flush() throws {
        var failure: Error?
        queue.sync { failure = self.saveNow() }
        if let failure { throw failure }
    }

    /// Tries a failed save again.
    func retry() { queue.async { _ = self.saveNow() } }

    /// Drops the pending value without saving: the Discard choice after a failed save.
    func discard() {
        queue.sync {
            self.scheduled?.cancel(); self.scheduled = nil
            self.pending = nil; self.firstUnsavedChange = nil; self.lastChange = nil; self.failing = false
        }
    }

    var hasUnsavedChanges: Bool { queue.sync { pending != nil } }
    var isFailing: Bool { queue.sync { failing } }

    private func schedule() {
        guard let first = firstUnsavedChange, let last = lastChange else { return }
        let deadline = policy.deadline(firstUnsavedChange: first, lastChange: last)
        scheduled?.cancel()
        let item = DispatchWorkItem { [weak self] in _ = self?.saveNow() }
        scheduled = item
        queue.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSince(now())), execute: item)
    }

    /// Runs on `queue`. Returns the error when the save failed.
    private func saveNow() -> Error? {
        scheduled?.cancel(); scheduled = nil
        guard let value = pending else { return nil }
        let saving = generation
        do {
            try saveValue(value)
        } catch {
            failing = true
            onFailure(error)
            return error
        }
        failing = false
        // A change that arrived while this save ran stays pending with its own deadline.
        if generation == saving {
            pending = nil; firstUnsavedChange = nil; lastChange = nil
        } else {
            firstUnsavedChange = lastChange
            schedule()
        }
        onSaved()
        return nil
    }
}
