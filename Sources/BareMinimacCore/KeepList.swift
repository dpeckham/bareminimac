import Foundation

/// An item the user wants left running.
public struct KeepEntry: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// The app's "Always Keep" list, readable from the command-line tool as well.
public enum KeepList {
    public static let appDomain = "io.github.dpeckham.BareMinimac"
    public static let defaultsKey = "keepList"

    /// Reads the list from the app's preferences. Throws rather than returning an empty list when the stored
    /// value is unreadable, so an unattended run never stops something the user asked to keep.
    public static func load(domain: String = appDomain) throws -> [KeepEntry] {
        guard let value = CFPreferencesCopyAppValue(defaultsKey as CFString, domain as CFString) else { return [] }
        guard let data = value as? Data else { throw CocoaError(.coderReadCorrupt) }
        return try JSONDecoder().decode([KeepEntry].self, from: data)
    }
}
