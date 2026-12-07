import Foundation

/// Whether Note Ferry keeps a library of notes. Nothing is saved until someone chooses Keep my
/// notes: new installs and upgrades from 2.1 both start with no choice, and nothing is preselected.
final class HistorySettings {
    enum Choice: String { case keep, dontKeep }

    static let shared = HistorySettings()
    private let defaults: UserDefaults
    private enum Key {
        static let choice = "historyChoice"
        static let keepSourceText = "keepSourceText"
    }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Nil until the person picks one in setup or Settings.
    var choice: Choice? {
        get { defaults.string(forKey: Key.choice).flatMap(Choice.init(rawValue:)) }
        set { defaults.set(newValue?.rawValue, forKey: Key.choice) }
    }

    var isOn: Bool { choice == .keep }

    /// On by default once history is on. With it off, a source moves to Recently Deleted after its
    /// summary succeeds and is purged after 30 days.
    var keepSourceText: Bool {
        get { defaults.object(forKey: Key.keepSourceText) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.keepSourceText) }
    }
}
