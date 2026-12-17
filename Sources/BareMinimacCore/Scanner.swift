import Darwin
import Foundation

/// Finds everything that is not part of macOS and groups it into stoppable targets.
public enum Scanner {
    public struct Options: Sendable {
        /// Group keys the user asked to always keep running.
        public var keepKeys: Set<String>
        /// The process requesting the scan; it and everything it runs inside are protected.
        public var requesterPID: pid_t
        public var sampleWindow: Duration

        public init(keepKeys: Set<String> = [], requesterPID: pid_t = getpid(), sampleWindow: Duration = .seconds(2)) {
            self.keepKeys = keepKeys
            self.requesterPID = requesterPID
            self.sampleWindow = sampleWindow
        }
    }

    /// - Parameter apps: running LaunchServices apps keyed by pid (collect on the main thread with `RunningApps.snapshot()`).
    public static func scan(apps: [pid_t: AppInfo], options: Options) async -> ScanResult {
        let classification = classify(apps: apps, options: options)
        let nonSystem = classification.nonSystemInstances
        let measured = await ResourceSampler.measure(window: options.sampleWindow) { process in
            nonSystem.contains(InstanceKey(pid: process.pid, start: process.startMicros))
        }
        var groups = classification.groups
        for index in groups.indices {
            for p in groups[index].processes.indices {
                let entry = groups[index].processes[p]
                if let usage = measured.perProcess[entry.pid] {
                    groups[index].processes[p].footprint = usage.footprint
                    groups[index].processes[p].cpuPercent = usage.cpuPercent
                }
            }
            groups[index].processes.sort { ($0.footprint ?? 0) > ($1.footprint ?? 0) }
        }
        groups.sort { lhs, rhs in
            if lhs.totalFootprint != rhs.totalFootprint { return lhs.totalFootprint > rhs.totalFootprint }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
        return ScanResult(snapshot: measured.snapshot, groups: groups)
    }

    struct InstanceKey: Hashable { var pid: pid_t; var start: UInt64 }

    struct Classification {
        var groups: [TargetGroup]
        var nonSystemInstances: Set<InstanceKey>
    }

    static func classify(apps: [pid_t: AppInfo], options: Options) -> Classification {
        let myUID = getuid()
        let table = ProcessTable.all().filter { !$0.isZombie && $0.pid > 1 }
        let byPID = Dictionary(table.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var paths: [pid_t: String] = [:]
        for process in table {
            if let path = ProcessTable.executablePath(process.pid) { paths[process.pid] = path }
        }

        // launchd jobs that run third-party code, keyed by pid.
        var jobs: [pid_t: LaunchdJob] = [:]
        var jobIsThirdParty: [pid_t: Bool] = [:]
        for job in Launchd.runningUserJobs() + Launchd.runningSystemJobs() where byPID[job.pid] != nil {
            jobs[job.pid] = job
            if job.label.hasPrefix("com.apple.") {
                jobIsThirdParty[job.pid] = false
            } else if let plist = Launchd.plistPath(for: job) {
                jobIsThirdParty[job.pid] = !SystemClassifier.isSystemLocation(plist)
            } else {
                // Submitted without a plist (SMAppService, network extensions…): judge by the binary.
                jobIsThirdParty[job.pid] = paths[job.pid].map { !SystemClassifier.isSystemLocation($0) } ?? false
            }
        }

        let checker = CodeSignatureChecker()
        var origins: [pid_t: SystemClassifier.Origin] = [:]
        for process in table {
            let path = paths[process.pid]
            let app = apps[process.pid]
            var origin: SystemClassifier.Origin
            if jobIsThirdParty[process.pid] == true {
                origin = .nonSystem
            } else if let path, SystemClassifier.isSystemLocation(path) {
                // On a system path: confirm Apple's signature where the location is not sealed, and to
                // recognise Apple apps.
                let needsSignature = !SystemClassifier.isSealedLocation(path) || app?.isRegular == true
                let signed: Bool? = needsSignature ? {
                    switch checker.verdict(pid: process.pid, path: path) {
                    case .apple: true
                    case .notApple: false
                    case .unknown: nil
                    }
                }() : true
                if signed == false && !SystemClassifier.isSealedLocation(path) {
                    origin = .nonSystem
                } else {
                    origin = SystemClassifier.origin(path: path, appleSigned: signed, isRegularApp: app?.isRegular == true, bundleID: app?.bundleID)
                }
            } else {
                origin = SystemClassifier.origin(path: path, appleSigned: nil, isRegularApp: app?.isRegular == true, bundleID: app?.bundleID)
            }
            origins[process.pid] = origin
        }

        // Direct owner key of a process, if it has one of its own.
        func directKey(_ pid: pid_t) -> String? {
            if origins[pid] == .appleApp, let bundleID = apps[pid]?.bundleID { return "app:\(bundleID)" }
            guard origins[pid] == .nonSystem else { return nil }
            if let path = paths[pid], let bundle = SystemClassifier.outermostAppBundle(of: path) {
                return "app:\(Bundle(path: bundle)?.bundleIdentifier ?? bundle)"
            }
            if let job = jobs[pid], jobIsThirdParty[pid] == true { return "launchd:\(job.serviceTarget)" }
            return nil
        }

        func ancestors(of pid: pid_t) -> [pid_t] {
            var chain: [pid_t] = []
            var current = byPID[pid]?.ppid ?? 0
            while current > 1, chain.count < 64, let process = byPID[current] {
                chain.append(current)
                current = process.ppid
            }
            return chain
        }

        func isGroupable(_ pid: pid_t) -> Bool { origins[pid] == .nonSystem || origins[pid] == .appleApp }

        /// Group key for a process, and whether it is a system binary pulled in by a non-system parent.
        func groupKey(_ pid: pid_t) -> (key: String, systemChild: Bool)? {
            let chain = ancestors(of: pid)
            if isGroupable(pid) {
                if let key = directKey(pid) { return (key, false) }
                // Loose executable: belongs to the nearest ancestor that owns a group, else to the
                // top-most non-system ancestor's executable.
                var topmost = pid
                for ancestor in chain where origins[ancestor] == .nonSystem {
                    if let key = directKey(ancestor) { return (key, false) }
                    topmost = ancestor
                }
                return ("exe:\(paths[topmost] ?? byPID[topmost]?.comm ?? "pid \(topmost)")", false)
            }
            // A macOS binary started (directly or indirectly) by non-system code.
            guard origins[pid] == .system, let owner = chain.first(where: { origins[$0] == .nonSystem }),
                  let ownerKey = groupKey(owner) else { return nil }
            return (ownerKey.key, true)
        }

        // Everything the requester runs inside is off-limits, as is the requester itself.
        var protectedKeys: [String: String] = [:]
        for pid in [options.requesterPID] + ancestors(of: options.requesterPID) {
            if let key = groupKey(pid)?.key {
                protectedKeys[key] = pid == options.requesterPID
                    ? "This is Bare Minimac itself."
                    : "Bare Minimac is running inside this."
            }
        }

        var builders: [String: TargetGroup] = [:]
        var nonSystemInstances = Set<InstanceKey>()
        for process in table {
            guard let (key, systemChild) = groupKey(process.pid) else { continue }
            let path = paths[process.pid]
            if origins[process.pid] == .nonSystem {
                nonSystemInstances.insert(InstanceKey(pid: process.pid, start: process.startMicros))
            }
            let entry = ProcessEntry(
                pid: process.pid,
                ppid: process.ppid,
                realUID: process.realUID,
                startMicros: process.startMicros,
                name: apps[process.pid]?.name ?? path.map { ($0 as NSString).lastPathComponent } ?? process.comm,
                path: path,
                footprint: nil,
                cpuPercent: nil,
                isSystemBinaryChild: systemChild
            )
            var group = builders[key] ?? TargetGroup(
                id: key,
                displayName: "",
                kind: .commandLine,
                origin: origins[process.pid] == .appleApp ? .appleApp : .nonSystem,
                bundlePath: nil,
                bundleID: nil,
                processes: [],
                launchdJobs: [],
                appPIDs: [],
                requiresAdmin: false,
                caution: nil,
                protectedReason: protectedKeys[key],
                kept: options.keepKeys.contains(key)
            )
            group.processes.append(entry)
            if let job = jobs[process.pid], jobIsThirdParty[process.pid] == true, !systemChild {
                group.launchdJobs.append(job)
            }
            if let app = apps[process.pid], app.canQuitGracefully, !systemChild {
                group.appPIDs.append(process.pid)
            }
            if group.caution == nil, !systemChild {
                group.caution = SystemClassifier.caution(path: path, launchdLabel: jobs[process.pid]?.label)
            }
            builders[key] = group
        }

        let groups = builders.values.map { finalize($0, apps: apps, myUID: myUID) }
        return Classification(groups: groups, nonSystemInstances: nonSystemInstances)
    }

    private static func finalize(_ input: TargetGroup, apps: [pid_t: AppInfo], myUID: uid_t) -> TargetGroup {
        var group = input
        let primary = group.processes.filter { !$0.isSystemBinaryChild }
        let owners = primary.isEmpty ? group.processes : primary
        // Admin-only when the group's own processes all belong to another user. A user app with a single
        // root helper is still a user app; its root parts are handled separately.
        group.requiresAdmin = owners.allSatisfy { $0.realUID != myUID }

        if group.id.hasPrefix("app:") {
            let bundlePath = owners.compactMap(\.path).compactMap(SystemClassifier.outermostAppBundle(of:)).first
                ?? group.appPIDs.compactMap { apps[$0]?.bundlePath }.first
            let mainApp = group.appPIDs.compactMap { apps[$0] }.first { $0.bundlePath == bundlePath }
            group.bundlePath = bundlePath
            group.bundleID = mainApp?.bundleID ?? bundlePath.flatMap { Bundle(path: $0)?.bundleIdentifier }
            group.displayName = mainApp?.name
                ?? bundlePath.map { displayName(ofBundle: $0) }
                ?? String(group.id.dropFirst(4))
        } else if group.id.hasPrefix("launchd:"), let job = group.launchdJobs.first {
            // Prefer the program's own name unless it is a generic interpreter such as /bin/bash.
            if let path = owners.first?.path, !SystemClassifier.isSystemLocation(path) {
                group.displayName = (path as NSString).lastPathComponent
            } else {
                group.displayName = job.label
            }
        } else {
            let path = String(group.id.dropFirst(4))
            group.displayName = (path as NSString).lastPathComponent
        }

        if group.requiresAdmin {
            group.kind = .systemDaemon
        } else if !group.appPIDs.isEmpty {
            group.kind = .app
        } else if !group.launchdJobs.isEmpty || group.bundlePath != nil {
            group.kind = .backgroundAgent
        } else {
            group.kind = .commandLine
        }
        return group
    }

    private static func displayName(ofBundle path: String) -> String {
        let name = FileManager.default.displayName(atPath: path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}
