import Foundation

public enum Format {
    public static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .memory)
    }

    public static func signedBytes(_ value: Int64) -> String {
        let magnitude = ByteCountFormatter.string(fromByteCount: abs(value), countStyle: .memory)
        return value > 0 ? "+\(magnitude)" : value < 0 ? "−\(magnitude)" : magnitude
    }

    public static func rate(_ bytesPerSecond: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond.rounded()), countStyle: .decimal) + "/s"
    }

    public static func percent(_ fraction: Double) -> String {
        String(format: "%.0f%%", fraction * 100)
    }

    public static func cpu(_ percentOfCore: Double) -> String {
        percentOfCore >= 10 ? String(format: "%.0f%%", percentOfCore) : String(format: "%.1f%%", percentOfCore)
    }
}
