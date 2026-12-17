import Foundation

/// A running launchd job that we may stop with `launchctl bootout`.
public struct LaunchdJob: Sendable, Hashable, Codable {
    /// Domain target, e.g. "gui/501" or "system".
    public let domain: String
    public let label: String
    public let pid: pid_t

    public var serviceTarget: String { "\(domain)/\(label)" }
    public var isSystemDomain: Bool { domain == "system" }
}

public enum Launchd {
    public static var userDomain: String { "gui/\(getuid())" }

    /// Labels launchd assigns to apps started through LaunchServices. Those are quit as apps, never booted out.
    static func isLaunchServicesAppLabel(_ label: String) -> Bool {
        label.hasPrefix("application.")
    }

    /// Labels are reverse-DNS-ish identifiers. Anything else is rejected before it reaches a command line.
    public static func isSafeLabel(_ label: String) -> Bool {
        guard !label.isEmpty, label.count <= 512 else { return false }
        return label.unicodeScalars.allSatisfy { scalar in
            (scalar.isASCII && CharacterSet.alphanumerics.contains(scalar)) || "._-".unicodeScalars.contains(scalar)
        }
    }

    // MARK: Parsing (pure)

    /// Parses `launchctl list` (columns: PID, Status, Label). Only running jobs are returned.
    public static func parseList(_ output: String, domain: String) -> [LaunchdJob] {
        output.split(separator: "\n").compactMap { line in
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count >= 3, let pid = pid_t(columns[0]), pid > 0 else { return nil }
            let label = String(columns[2...].joined(separator: "\t"))
            guard !isLaunchServicesAppLabel(label), isSafeLabel(label) else { return nil }
            return LaunchdJob(domain: domain, label: label, pid: pid)
        }
    }

    /// Parses the top-level `services = { … }` block of `launchctl print system`.
    public static func parseSystemServices(_ output: String) -> [LaunchdJob] {
        var jobs: [LaunchdJob] = []
        var inServices = false
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if !inServices {
                if line == "\tservices = {" { inServices = true }
                continue
            }
            if line == "\t}" { break }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 3, let pid = pid_t(fields[0]), pid > 0 else { continue }
            let label = String(fields[2...].joined(separator: " "))
            guard !isLaunchServicesAppLabel(label), isSafeLabel(label) else { continue }
            jobs.append(LaunchdJob(domain: "system", label: label, pid: pid))
        }
        return jobs
    }

    /// Extracts the job's on-disk plist from `launchctl print <domain>/<label>`.
    /// Returns nil for jobs submitted programmatically (e.g. via SMAppService), which have no plist.
    public static func parsePlistPath(_ output: String) -> String? {
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            guard line.hasPrefix("\tpath = ") else { continue }
            let value = String(line.dropFirst("\tpath = ".count))
            return value.hasPrefix("/") && value.hasSuffix(".plist") ? value : nil
        }
        return nil
    }

    // MARK: Queries

    public static func runningUserJobs() -> [LaunchdJob] {
        let result = Command.run("/bin/launchctl", ["list"])
        guard result.succeeded else { return [] }
        return parseList(result.stdout, domain: userDomain)
    }

    public static func runningSystemJobs() -> [LaunchdJob] {
        let result = Command.run("/bin/launchctl", ["print", "system"])
        guard result.succeeded else { return [] }
        return parseSystemServices(result.stdout)
    }

    public static func plistPath(for job: LaunchdJob) -> String? {
        let result = Command.run("/bin/launchctl", ["print", job.serviceTarget])
        guard result.succeeded else { return nil }
        return parsePlistPath(result.stdout)
    }

    // MARK: Actions

    /// Stops and unloads a job from the user's GUI domain until it is bootstrapped again or the user logs in again.
    public static func bootout(_ job: LaunchdJob) -> CommandResult {
        precondition(!job.isSystemDomain && isSafeLabel(job.label))
        return Command.run("/bin/launchctl", ["bootout", job.serviceTarget])
    }

    public static func bootstrap(domain: String, plistPath: String) -> CommandResult {
        Command.run("/bin/launchctl", ["bootstrap", domain, plistPath])
    }
}
