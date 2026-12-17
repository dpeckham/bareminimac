import Foundation

/// Builds the one shell script run with administrator rights to stop root-owned targets.
/// Only validated launchd labels, integer pids and validated start-time strings are ever embedded.
public enum AdminScript {
    public struct Target: Sendable, Hashable {
        public var pid: pid_t
        /// `ps -o lstart=` output captured just before building the script, normalised with `normalizeStartTime`.
        public var startTime: String
    }

    public enum BuildError: Error, Equatable {
        case unsafeLabel(String)
        case unsafeStartTime(String)
        case invalidPID(pid_t)
    }

    /// Collapses runs of spaces and trims, matching what the generated script does to live `ps` output.
    public static func normalizeStartTime(_ value: String) -> String {
        value.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    static func isSafeStartTime(_ value: String) -> Bool {
        !value.isEmpty && value.count < 64 && value.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == " " || $0 == ":"
        }
    }

    public static func shellScript(systemLabels: [String], processes: [Target], grace: Int = 3) throws -> String {
        var lines = [
            "export LC_ALL=C",
            // Signal a pid only while it is still the same process instance we inspected.
            "same() { [ \"$(/bin/ps -o lstart= -p \"$1\" 2>/dev/null | /usr/bin/tr -s ' ' | /usr/bin/sed 's/^ //;s/ $//')\" = \"$2\" ]; }",
        ]
        for label in systemLabels {
            guard Launchd.isSafeLabel(label) else { throw BuildError.unsafeLabel(label) }
            lines.append("/bin/launchctl bootout 'system/\(label)' >/dev/null 2>&1")
        }
        for target in processes {
            guard target.pid > 1 else { throw BuildError.invalidPID(target.pid) }
            guard isSafeStartTime(target.startTime) else { throw BuildError.unsafeStartTime(target.startTime) }
        }
        if !processes.isEmpty {
            for target in processes {
                lines.append("same \(target.pid) '\(target.startTime)' && /bin/kill -TERM \(target.pid)")
            }
            lines.append("/bin/sleep \(max(1, grace))")
            for target in processes {
                lines.append("same \(target.pid) '\(target.startTime)' && /bin/kill -KILL \(target.pid)")
            }
        }
        lines.append("exit 0")
        return lines.joined(separator: "\n")
    }

    /// Wraps a shell script in AppleScript that asks for an administrator password.
    public static func appleScript(for shell: String) -> String {
        let escaped = shell
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(escaped)\" with administrator privileges"
    }

    /// Start times for the given pids, as `ps -o lstart=` reports them.
    public static func startTimes(of pids: [pid_t]) -> [pid_t: String] {
        guard !pids.isEmpty else { return [:] }
        let list = pids.map(String.init).joined(separator: ",")
        let result = Command.run("/bin/ps", ["-o", "pid=,lstart=", "-p", list], environment: ["LC_ALL": "C"])
        var times: [pid_t: String] = [:]
        for line in result.stdout.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " }
            guard let space = trimmed.firstIndex(of: " "), let pid = pid_t(trimmed[..<space]) else { continue }
            times[pid] = normalizeStartTime(String(trimmed[space...]))
        }
        return times
    }

    public enum RunResult: Sendable, Equatable {
        case succeeded
        case cancelled
        case failed(String)
    }

    /// Prompts for an administrator password and runs the script. Blocks; call off the main thread.
    public static func run(_ shell: String) -> RunResult {
        let result = Command.run("/usr/bin/osascript", ["-e", appleScript(for: shell)])
        if result.succeeded { return .succeeded }
        if result.stderr.contains("-128") { return .cancelled }
        return .failed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
