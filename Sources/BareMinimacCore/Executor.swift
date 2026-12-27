import AppKit
import Foundation

/// Stops the selected groups, least forceful method first, and measures the effect.
@MainActor
public final class Executor {
    public struct Options: Sendable {
        /// How long apps get to quit on their own (they may be saving, or asking the user about unsaved work).
        public var appQuitTimeout: Duration = .seconds(10)
        /// Force-quit apps that are still running after `appQuitTimeout`. Unsaved work in them is lost.
        public var forceQuitUnresponsiveApps = false
        /// Time between SIGTERM and SIGKILL for plain processes.
        public var terminateGrace: Duration = .seconds(3)
        /// Pause before measuring "after", so memory is reclaimed and counters settle.
        public var settleTime: Duration = .seconds(2)
        public var sampleWindow: Duration = .seconds(2)
        public var keepKeys: Set<String> = []
        /// Stop root-owned processes and system launchd jobs too. Asks for an administrator password once.
        public var useAdminRights = false

        public init() {}
    }

    public typealias Progress = @MainActor (String) -> Void

    private let options: Options
    private let progress: Progress
    private let myUID = getuid()

    public init(options: Options, progress: @escaping Progress = { _ in }) {
        self.options = options
        self.progress = progress
    }

    private struct Tracking {
        var group: TargetGroup
        var actions: [String] = []
        var failure: String?
        var skipped: String?
        var pendingApps: [NSRunningApplication] = []
    }

    public func run(groups selected: [TargetGroup], before: ResourceSnapshot) async -> RunReport {
        let startedAt = Date()
        // Never act on protected groups, whatever the caller passed in.
        var tracking = selected.filter(\.isSelectable).map { Tracking(group: $0) }
        var restoreItems: [RestoreItem] = []

        // 1. Unload third-party launchd jobs in the user domain first, so KeepAlive cannot respawn what we stop next.
        progress("Stopping background agents…")
        for index in tracking.indices {
            for job in tracking[index].group.launchdJobs where !job.isSystemDomain {
                let plist = await Task.detached { Launchd.plistPath(for: job) }.value
                let result = await Task.detached { Launchd.bootout(job) }.value
                if result.succeeded {
                    tracking[index].actions.append("Unloaded launchd job \(job.label)")
                    if let plist {
                        restoreItems.append(RestoreItem(kind: .launchAgent(domain: job.domain, label: job.label, plistPath: plist), displayName: job.label))
                    }
                } else {
                    let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    tracking[index].actions.append("Could not unload \(job.label): \(message.isEmpty ? "exit \(result.status)" : message)")
                }
            }
        }

        // 2. Ask apps to quit the normal way (same as ⌘Q), so they can save state.
        progress("Asking apps to quit…")
        for index in tracking.indices {
            for pid in tracking[index].group.appPIDs {
                guard let entry = tracking[index].group.processes.first(where: { $0.pid == pid }),
                      ProcessTable.isSameInstance(pid, startMicros: entry.startMicros),
                      let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { continue }
                if app.terminate() {
                    tracking[index].actions.append("Asked \(app.localizedName ?? entry.name) to quit")
                    tracking[index].pendingApps.append(app)
                    if let url = app.bundleURL, !restoreItems.contains(where: { $0.id == "app:\(url.path)" }) {
                        restoreItems.append(RestoreItem(kind: .app(bundlePath: url.path), displayName: app.localizedName ?? entry.name))
                    }
                }
            }
        }
        let deadline = ContinuousClock.now + options.appQuitTimeout
        while tracking.contains(where: { $0.pendingApps.contains { !$0.isTerminated } }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
        }
        for index in tracking.indices {
            tracking[index].pendingApps.removeAll(where: \.isTerminated)
        }
        if options.forceQuitUnresponsiveApps {
            for index in tracking.indices where !tracking[index].pendingApps.isEmpty {
                for app in tracking[index].pendingApps where app.forceTerminate() {
                    tracking[index].actions.append("Force quit \(app.localizedName ?? "app") after it did not quit")
                }
                tracking[index].pendingApps.removeAll()
            }
            try? await Task.sleep(for: .milliseconds(500))
        }

        // 3. Signal what is left. Leave alone anything inside an app that is still deciding whether to quit,
        //    since killing its helpers could lose the very work it is asking about.
        progress("Terminating remaining processes…")
        let waitingAppPIDs = Set(tracking.flatMap { $0.pendingApps.map(\.processIdentifier) })
        var terminated: [(index: Int, entry: ProcessEntry)] = []
        for index in tracking.indices where tracking[index].pendingApps.isEmpty {
            var count = 0
            for entry in tracking[index].group.processes where !entry.needsAdmin {
                guard ProcessTable.isSameInstance(entry.pid, startMicros: entry.startMicros),
                      !isDescendant(entry.pid, ofAnyOf: waitingAppPIDs) else { continue }
                if kill(entry.pid, SIGTERM) == 0 {
                    count += 1
                    terminated.append((index, entry))
                }
            }
            if count > 0 { tracking[index].actions.append("Sent SIGTERM to \(count) process\(count == 1 ? "" : "es")") }
        }
        if !terminated.isEmpty {
            let killDeadline = ContinuousClock.now + options.terminateGrace
            while terminated.contains(where: { ProcessTable.isSameInstance($0.entry.pid, startMicros: $0.entry.startMicros) }),
                  ContinuousClock.now < killDeadline {
                try? await Task.sleep(for: .milliseconds(200))
            }
            var killed: [Int: Int] = [:]
            for (index, entry) in terminated where ProcessTable.isSameInstance(entry.pid, startMicros: entry.startMicros) {
                if kill(entry.pid, SIGKILL) == 0 { killed[index, default: 0] += 1 }
            }
            for (index, count) in killed {
                tracking[index].actions.append("Sent SIGKILL to \(count) process\(count == 1 ? "" : "es") that ignored SIGTERM")
            }
        }

        // 4. Root-owned targets, all in one administrator prompt.
        if options.useAdminRights {
            await stopAdminTargets(&tracking)
        } else {
            for index in tracking.indices where tracking[index].group.adminPartCount > 0 {
                tracking[index].skipped = "Root-owned parts left running (administrator rights not used)"
            }
        }

        // 5. Measure again, and see what survived or came back.
        progress("Letting the system settle…")
        try? await Task.sleep(for: options.settleTime)
        progress("Measuring resources after…")
        let apps = RunningApps.snapshot()
        let scanOptions = Scanner.Options(keepKeys: options.keepKeys, sampleWindow: options.sampleWindow)
        let after = await Task.detached { await Scanner.scan(apps: apps, options: scanOptions) }.value

        let outcomes = tracking.map { outcome(for: $0, afterGroups: after.groups) }
        let succeededAppPaths = Set(outcomes.filter { $0.status.isSuccess || $0.status == .partial(remaining: 0) }.compactMap(\.bundlePath))
        // Only offer to reopen apps that actually quit.
        let restorable = restoreItems.filter { item in
            if case let .app(path) = item.kind { return succeededAppPaths.contains(path) }
            return true
        }
        return RunReport(
            startedAt: startedAt,
            finishedAt: Date(),
            before: before,
            after: after.snapshot,
            outcomes: outcomes,
            restoreItems: restorable,
            groupsAfter: after.groups
        )
    }

    /// Force quits apps that did not respond to a normal quit request, and then their leftover processes.
    public func forceQuit(groups: [TargetGroup]) async -> [String: OutcomeStatus] {
        var results: [String: OutcomeStatus] = [:]
        for group in groups where group.isSelectable {
            for pid in group.appPIDs {
                NSRunningApplication(processIdentifier: pid)?.forceTerminate()
            }
            for entry in group.processes where !entry.needsAdmin && ProcessTable.isSameInstance(entry.pid, startMicros: entry.startMicros) {
                kill(entry.pid, SIGKILL)
            }
        }
        try? await Task.sleep(for: .seconds(1))
        for group in groups {
            let remaining = group.processes.filter { ProcessTable.isSameInstance($0.pid, startMicros: $0.startMicros) }.count
            results[group.id] = remaining == 0 ? .stopped : .partial(remaining: remaining)
        }
        return results
    }

    private func stopAdminTargets(_ tracking: inout [Tracking]) async {
        var labels: [String] = []
        var pids: [pid_t] = []
        var owners: [Int] = []
        for index in tracking.indices where tracking[index].pendingApps.isEmpty {
            let group = tracking[index].group
            let groupLabels = group.launchdJobs.filter(\.isSystemDomain).map(\.label)
            let groupPIDs = group.processes
                .filter { $0.needsAdmin && ProcessTable.isSameInstance($0.pid, startMicros: $0.startMicros) }
                .map(\.pid)
            guard !groupLabels.isEmpty || !groupPIDs.isEmpty else { continue }
            labels += groupLabels
            pids += groupPIDs
            owners.append(index)
        }
        guard !owners.isEmpty else { return }

        progress("Waiting for administrator approval…")
        let times = await Task.detached { AdminScript.startTimes(of: pids) }.value
        let targets = pids.compactMap { pid in times[pid].map { AdminScript.Target(pid: pid, startTime: $0) } }
        let script: String
        do {
            script = try AdminScript.shellScript(systemLabels: labels, processes: targets)
        } catch {
            for index in owners { tracking[index].failure = "Could not prepare the administrator command: \(error)" }
            return
        }
        let result = await Task.detached { AdminScript.run(script) }.value
        for index in owners {
            switch result {
            case .succeeded:
                tracking[index].actions.append("Stopped with administrator rights")
            case .cancelled:
                tracking[index].skipped = "Administrator approval was cancelled"
            case let .failed(message):
                tracking[index].failure = "Administrator command failed: \(message)"
            }
        }
    }

    private func outcome(for tracked: Tracking, afterGroups: [TargetGroup]) -> GroupOutcome {
        let group = tracked.group
        let survivors = group.processes.filter { ProcessTable.isSameInstance($0.pid, startMicros: $0.startMicros) }
        let originalIDs = Set(group.processes.map(\.id))
        let respawned = afterGroups.first(where: { $0.id == group.id })?.processes.filter { !originalIDs.contains($0.id) }.count ?? 0

        var actions = tracked.actions
        let status: OutcomeStatus
        if survivors.isEmpty {
            status = .stopped
        } else if tracked.pendingApps.contains(where: { !$0.isTerminated }) {
            status = .waitingForApp
        } else if let failure = tracked.failure {
            status = .failed(failure)
        } else if let skipped = tracked.skipped, group.requiresAdmin {
            status = .skipped(skipped)
        } else {
            if let skipped = tracked.skipped { actions.append(skipped) }
            status = .partial(remaining: survivors.count)
        }
        return GroupOutcome(
            id: group.id,
            displayName: group.displayName,
            kind: group.kind,
            bundlePath: group.bundlePath,
            processCount: group.processes.count,
            footprint: group.totalFootprint,
            footprintKnown: group.footprintKnown,
            cpuPercent: group.totalCPU,
            actions: actions,
            status: status,
            respawnedCount: respawned
        )
    }

    private func isDescendant(_ pid: pid_t, ofAnyOf ancestors: Set<pid_t>) -> Bool {
        guard !ancestors.isEmpty else { return false }
        var current = pid
        for _ in 0..<64 {
            if ancestors.contains(current) { return true }
            guard current > 1, let parent = ProcessTable.lookup(current)?.ppid else { return false }
            current = parent
        }
        return false
    }
}

/// Starts things a run stopped.
@MainActor
public enum Restorer {
    public struct Result: Sendable {
        public var restored: [RestoreItem]
        public var failed: [(item: RestoreItem, reason: String)]
    }

    public static func restore(_ items: [RestoreItem]) async -> Result {
        var restored: [RestoreItem] = []
        var failed: [(RestoreItem, String)] = []
        for item in items {
            switch item.kind {
            case let .launchAgent(domain, label, plistPath):
                guard Launchd.isSafeLabel(label), domain == Launchd.userDomain else {
                    failed.append((item, "Not a launch agent of this user"))
                    continue
                }
                let result = await Task.detached { Launchd.bootstrap(domain: domain, plistPath: plistPath) }.value
                // Status 5 / 37 mean it is already loaded, which is what we want.
                if result.succeeded || result.stderr.contains("already") || result.status == 37 {
                    restored.append(item)
                } else {
                    let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    failed.append((item, message.isEmpty ? "launchctl exit \(result.status)" : message))
                }
            case let .app(bundlePath):
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                do {
                    _ = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: bundlePath), configuration: configuration)
                    restored.append(item)
                } catch {
                    failed.append((item, error.localizedDescription))
                }
            }
        }
        return Result(restored: restored, failed: failed)
    }
}
