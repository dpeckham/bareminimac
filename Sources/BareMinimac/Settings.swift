import BareMinimacCore
import Foundation

/// User preferences, stored in UserDefaults.
struct Settings {
    private static let keepListKey = KeepList.defaultsKey
    private static let forceQuitKey = "forceQuitUnresponsiveApps"

    static var keepList: [KeepEntry] {
        get {
            guard let data = UserDefaults.standard.data(forKey: keepListKey) else { return [] }
            return (try? JSONDecoder().decode([KeepEntry].self, from: data)) ?? []
        }
        set {
            let sorted = newValue.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            UserDefaults.standard.set(try? JSONEncoder().encode(sorted), forKey: keepListKey)
        }
    }

    static var forceQuitUnresponsiveApps: Bool {
        get { UserDefaults.standard.bool(forKey: forceQuitKey) }
        set { UserDefaults.standard.set(newValue, forKey: forceQuitKey) }
    }
}
