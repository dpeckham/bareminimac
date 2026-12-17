import Foundation

/// Persists what was stopped so it can be started again later (from the app or the CLI).
public struct RestoreStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL = RestoreStore.defaultURL) {
        self.fileURL = fileURL
    }

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("BareMinimac", isDirectory: true).appendingPathComponent("restore.json")
    }

    public func load() -> [RestoreItem] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([RestoreItem].self, from: data)) ?? []
    }

    public func save(_ items: [RestoreItem]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(items)
        try data.write(to: fileURL, options: [.atomic])
    }

    /// Adds newly stopped items, keeping one entry per target.
    public func merge(_ items: [RestoreItem]) throws {
        var existing = load()
        for item in items where !existing.contains(where: { $0.id == item.id }) {
            existing.append(item)
        }
        try save(existing)
    }
}
