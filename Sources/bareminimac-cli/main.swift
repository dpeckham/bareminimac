import AppKit
import BareMinimacCore

/// Command-line front end to the same engine the menu bar app uses.
/// `stop` only ever acts on groups named explicitly; there is deliberately no "stop everything" flag here.
@MainActor
enum CLI {
    static let usage = """
    usage:
      bareminimac scan [--all]            list non-system targets (--all: include each process)
      bareminimac stop <group-id>...      stop the named groups (ids as printed by scan)
          [--force-quit]                       force quit apps that do not quit within 10 s
      bareminimac restore                 restart agents and apps stopped by earlier runs
      bareminimac --version
    """

    static func main() async -> Int32 {
        var args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else { print(usage); return 64 }
        args.removeFirst()
        switch command {
        case "scan": return await scan(verbose: args.contains("--all"))
        case "stop": return await stop(args)
        case "restore": return await restore()
        case "--version", "version": print(AppVersion.current); return 0
        case "--help", "-h", "help": print(usage); return 0
        default: print(usage); return 64
        }
    }

    static func scan(verbose: Bool) async -> Int32 {
        let result = await Scanner.scan(apps: RunningApps.snapshot(), options: .init())
        printSnapshot("Now", result.snapshot)
        print("")
        for kind in GroupKind.allCases {
            let groups = result.groups.filter { $0.kind == kind }
            guard !groups.isEmpty else { continue }
            print("== \(kind.title) ==")
            for group in groups {
                var flags: [String] = []
                if group.origin == .appleApp { flags.append("apple-app") }
                if group.requiresAdmin { flags.append("admin") }
                if group.kept { flags.append("kept") }
                if let reason = group.protectedReason { flags.append("PROTECTED: \(reason)") }
                if let caution = group.caution { flags.append("caution: \(caution)") }
                if group.defaultSelected { flags.append("selected") }
                let memory = group.footprintKnown ? Format.bytes(group.totalFootprint) : "?"
                print("  \(group.displayName)  [\(group.processes.count) proc, \(memory), cpu \(Format.cpu(group.totalCPU))]  id=\(group.id)  \(flags.joined(separator: ", "))")
                if verbose {
                    for p in group.processes {
                        let memory = p.footprint.map(Format.bytes) ?? "?"
                        print("      pid \(p.pid) uid \(p.realUID) \(memory) \(p.isSystemBinaryChild ? "(system child) " : "")\(p.path ?? p.name)")
                    }
                }
            }
        }
        return 0
    }

    static func stop(_ args: [String]) async -> Int32 {
        let ids = Set(args.filter { !$0.hasPrefix("--") })
        guard !ids.isEmpty else { print(usage); return 64 }
        print("Measuring before…")
        let scan = await Scanner.scan(apps: RunningApps.snapshot(), options: .init())
        let selected = scan.groups.filter { ids.contains($0.id) }
        let missing = ids.subtracting(selected.map(\.id))
        if !missing.isEmpty { print("Not found (not running or part of macOS): \(missing.sorted().joined(separator: ", "))") }
        for group in selected where !group.isSelectable {
            print("Refusing to stop \(group.displayName): \(group.protectedReason ?? "")")
        }
        guard selected.contains(where: \.isSelectable) else { return 1 }

        var options = Executor.Options()
        options.forceQuitUnresponsiveApps = args.contains("--force-quit")
        let executor = Executor(options: options) { print($0) }
        let report = await executor.run(groups: selected, before: scan.snapshot)
        try? RestoreStore().merge(report.restoreItems)

        print("")
        printSnapshot("Before", report.before)
        printSnapshot("After ", report.after)
        print("")
        for outcome in report.outcomes {
            print("\(outcome.displayName): \(outcome.status)\(outcome.respawnedCount > 0 ? " (\(outcome.respawnedCount) respawned)" : "")")
            for action in outcome.actions { print("    \(action)") }
        }
        return report.outcomes.allSatisfy(\.status.isSuccess) ? 0 : 2
    }

    static func restore() async -> Int32 {
        let store = RestoreStore()
        let items = store.load()
        guard !items.isEmpty else { print("Nothing to restore."); return 0 }
        let result = await Restorer.restore(items)
        for item in result.restored { print("Restored \(item.displayName)") }
        for (item, reason) in result.failed { print("Failed \(item.displayName): \(reason)") }
        try? store.save(result.failed.map(\.item))
        return result.failed.isEmpty ? 0 : 2
    }

    static func printSnapshot(_ title: String, _ s: ResourceSnapshot) {
        print("\(title): memory used \(Format.bytes(s.memoryUsed)) of \(Format.bytes(s.memoryTotal)) (available \(Format.bytes(s.memoryAvailable)), pressure \(s.pressureDescription), swap \(Format.bytes(s.swapUsed))) | CPU \(Format.percent(s.cpuUsage)), load \(String(format: "%.2f", s.loadAverage1m)) | net ↓\(Format.rate(s.networkInBytesPerSecond)) ↑\(Format.rate(s.networkOutBytesPerSecond)) | processes \(s.processCount) (\(s.nonSystemProcessCount) non-system)")
    }
}

// NSRunningApplication state updates are delivered through the main run loop.
_ = NSApplication.shared
Task { @MainActor in
    exit(await CLI.main())
}
RunLoop.main.run()
