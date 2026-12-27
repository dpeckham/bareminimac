import Foundation

/// One process belonging to a target group.
public struct ProcessEntry: Sendable, Hashable, Codable, Identifiable {
    public var pid: pid_t
    public var ppid: pid_t
    public var realUID: uid_t
    public var startMicros: UInt64
    public var name: String
    public var path: String?
    public var footprint: UInt64?
    public var cpuPercent: Double?
    /// True for a macOS binary (shell, git, python…) included only because a non-system process started it.
    public var isSystemBinaryChild: Bool

    public var id: String { "\(pid):\(startMicros)" }
    public var needsAdmin: Bool { realUID != getuid() }
}

public enum GroupKind: String, Sendable, Codable, CaseIterable {
    case app
    case backgroundAgent
    case commandLine
    case systemDaemon

    public var title: String {
        switch self {
        case .app: "Apps"
        case .backgroundAgent: "Background agents & login items"
        case .commandLine: "Command-line processes"
        case .systemDaemon: "Third-party system daemons"
        }
    }
}

/// Everything that belongs to one "thing" the user recognises: an app with its helpers and agents,
/// a launchd job, or a stand-alone executable and its children.
public struct TargetGroup: Sendable, Hashable, Identifiable {
    /// Stable key, also used by the keep list: "app:<bundle id>", "launchd:<domain>/<label>" or "exe:<path>".
    public var id: String
    public var displayName: String
    public var kind: GroupKind
    public var origin: SystemClassifier.Origin
    public var bundlePath: String?
    public var bundleID: String?
    public var processes: [ProcessEntry]
    public var launchdJobs: [LaunchdJob]
    /// Pids that are LaunchServices apps and should be asked to quit gracefully first.
    public var appPIDs: [pid_t]
    /// All of the group's own processes are owned by another user (typically root), so stopping it needs admin rights.
    public var requiresAdmin: Bool
    public var caution: String?
    /// Non-nil when the group must never be stopped (e.g. it hosts this tool). Cannot be overridden.
    public var protectedReason: String?
    /// The user put this group on the keep list.
    public var kept: Bool

    public var totalFootprint: UInt64 { processes.reduce(0) { $0 + ($1.footprint ?? 0) } }
    public var totalCPU: Double { processes.reduce(0) { $0 + ($1.cpuPercent ?? 0) } }
    public var footprintKnown: Bool { processes.contains { $0.footprint != nil } }

    public var isSelectable: Bool { protectedReason == nil }

    /// Root-owned processes or system-domain launchd jobs that can only be stopped with administrator rights.
    public var adminPartCount: Int {
        processes.filter(\.needsAdmin).count + launchdJobs.filter(\.isSystemDomain).filter { job in
            !processes.contains { $0.pid == job.pid && $0.needsAdmin }
        }.count
    }

    /// Whether the group is pre-selected in the review list.
    public var defaultSelected: Bool {
        isSelectable && !kept && caution == nil && !requiresAdmin && origin == .nonSystem
    }
}

/// What the main thread knows about a running LaunchServices app.
public struct AppInfo: Sendable, Hashable {
    public var pid: pid_t
    public var bundleID: String?
    public var bundlePath: String?
    public var name: String?
    /// Dock-visible app (activation policy `.regular`).
    public var isRegular: Bool
    /// Regular or menu-bar (accessory) app that understands the quit Apple Event.
    public var canQuitGracefully: Bool

    public init(pid: pid_t, bundleID: String?, bundlePath: String?, name: String?, isRegular: Bool, canQuitGracefully: Bool) {
        self.pid = pid
        self.bundleID = bundleID
        self.bundlePath = bundlePath
        self.name = name
        self.isRegular = isRegular
        self.canQuitGracefully = canQuitGracefully
    }
}

public struct ScanResult: Sendable {
    public var snapshot: ResourceSnapshot
    public var groups: [TargetGroup]

    /// The groups the review window pre-selects; what `bareminimac --all` stops.
    public var recommended: [TargetGroup] { groups.filter(\.defaultSelected) }
}

// MARK: Run results

public enum OutcomeStatus: Sendable, Codable, Hashable {
    case stopped
    /// Some processes are still running after every step.
    case partial(remaining: Int)
    /// The app was asked to quit but has not (often an unsaved-changes dialog).
    case waitingForApp
    case failed(String)
    case skipped(String)

    public var isSuccess: Bool { if case .stopped = self { true } else { false } }
}

public struct GroupOutcome: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var displayName: String
    public var kind: GroupKind
    public var bundlePath: String?
    public var processCount: Int
    public var footprint: UInt64
    public var footprintKnown: Bool
    public var cpuPercent: Double
    /// Human-readable list of what was done, in order.
    public var actions: [String]
    public var status: OutcomeStatus
    /// Processes from this group that came back (e.g. relaunched by a launchd KeepAlive job or another app).
    public var respawnedCount: Int
}

/// Something stopped by a run that can be started again.
public struct RestoreItem: Sendable, Codable, Hashable, Identifiable {
    public enum Kind: Sendable, Codable, Hashable {
        case launchAgent(domain: String, label: String, plistPath: String)
        case app(bundlePath: String)
    }
    public var kind: Kind
    public var displayName: String
    public var id: String {
        switch kind {
        case let .launchAgent(domain, label, _): "launchd:\(domain)/\(label)"
        case let .app(bundlePath): "app:\(bundlePath)"
        }
    }
}

public struct RunReport: Sendable, Hashable {
    public var startedAt: Date
    public var finishedAt: Date
    public var before: ResourceSnapshot
    public var after: ResourceSnapshot
    public var outcomes: [GroupOutcome]
    public var restoreItems: [RestoreItem]
    /// Everything found by the scan after the run, whether or not it was selected.
    public var groupsAfter: [TargetGroup]

    /// What is still running that does not come with macOS, and why.
    public var leftovers: [Leftover] { Leftover.list(groups: groupsAfter, outcomes: outcomes) }
}

/// Something that does not come with macOS and is running after a run.
public struct Leftover: Sendable, Hashable, Identifiable {
    public var group: TargetGroup
    public var reason: String
    public var id: String { group.id }

    /// Leaves out Apple apps and the calling process itself.
    public static func list(groups: [TargetGroup], outcomes: [GroupOutcome], ownPID: pid_t = getpid()) -> [Leftover] {
        let byID = Dictionary(outcomes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return groups
            .filter { $0.origin == .nonSystem && !$0.processes.allSatisfy { $0.pid == ownPID } }
            .map { Leftover(group: $0, reason: reason(for: $0, outcome: byID[$0.id])) }
    }

    private static func reason(for group: TargetGroup, outcome: GroupOutcome?) -> String {
        if let reason = group.protectedReason { return reason }
        if let outcome {
            switch outcome.status {
            case .stopped: return "Started again after it was stopped."
            case .waitingForApp: return "Has not quit yet; it may be asking about unsaved changes."
            case let .failed(message), let .skipped(message): return message
            case .partial:
                return group.adminPartCount > 0
                    ? "Has root-owned parts, which need administrator rights to stop."
                    : "Some of its processes are still running."
            }
        }
        if group.kept { return "On your Always Keep list." }
        if let caution = group.caution { return caution }
        if group.requiresAdmin { return "Root-owned; needs administrator rights to stop." }
        return "Not there when the run began."
    }
}
