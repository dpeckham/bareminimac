import AppKit
import BareMinimacCore

/// Command-line front end to the same engine the menu bar app uses.
/// `stop` only acts on groups named explicitly; `--all` acts on the groups the app would pre-select.
@MainActor
enum CLI {
    static let usage = """
    usage:
      bareminimac --ui                    open the menu bar app
      bareminimac --all [--force-quit]    stop everything recommended ("selected" in scan), without asking
      bareminimac scan [--all]            list non-system targets (--all: include each process)
      bareminimac stop <group-id>...      stop the named groups (ids as printed by scan)
          [--force-quit]                  force quit apps that do not quit within 10 s (loses unsaved work)
      bareminimac restore                 restart agents and apps stopped by earlier runs
      bareminimac --version
    """

    static func main() async -> Int32 {
        var args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else { print(usage); return 64 }
        args.removeFirst()
        switch command {
        case "--ui": return await openApp(args)
        case "--all": return await stopRecommended(args)
        case "scan": return await scan(verbose: args.contains("--all"))
        case "stop": return await stop(args)
        case "restore": return await restore()
        case "--version", "version": print(AppVersion.current); return 0
        case "--help", "-h", "help": print(usage); return 0
        default: print(usage); return 64
        }
    }

    /// Opens the app bundle this tool ships in (Contents/Helpers/bareminimac), or the copy already running.
    static func openApp(_ args: [String]) async -> Int32 {
        guard args.isEmpty else { print(usage); return 64 }
        // Homebrew puts a symlink on PATH, so resolve it before looking for the enclosing bundle.
        let app = Bundle.main.executableURL?.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard let app, app.pathExtension == "app" else {
            fputs("Could not find Bare Minimac.app: this copy of bareminimac is not inside it.\n", stderr)
            return 1
        }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: .init())
        } catch {
            fputs("Could not open \(app.path): \(error.localizedDescription)\n", stderr)
            return 1
        }
        print("Bare Minimac is running. Click the leaf in the menu bar.")
        return 0
    }

    /// The app's Always Keep list, or nil (after explaining why) if it cannot be read.
    static func keepKeys() -> Set<String>? {
        do {
            return Set(try KeepList.load().map(\.id))
        } catch {
            fputs("Could not read the Always Keep list: \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    static func scan(verbose: Bool) async -> Int32 {
        guard let keepKeys = keepKeys() else { return 1 }
        let result = await Scanner.scan(apps: RunningApps.snapshot(), options: .init(keepKeys: keepKeys))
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

    static func stopRecommended(_ args: [String]) async -> Int32 {
        // This stops a lot at once, so refuse anything unexpected instead of ignoring it.
        guard args.allSatisfy({ $0 == "--force-quit" }) else { print(usage); return 64 }
        guard let keepKeys = keepKeys() else { return 1 }
        print("Measuring before…")
        let scan = await Scanner.scan(apps: RunningApps.snapshot(), options: .init(keepKeys: keepKeys))
        let selected = scan.recommended
        guard !selected.isEmpty else {
            print("Nothing to stop.")
            printLeftovers(Leftover.list(groups: scan.groups, outcomes: []))
            return 0
        }
        print("Stopping \(selected.count) item\(selected.count == 1 ? "" : "s"): \(selected.map(\.displayName).joined(separator: ", "))")
        let report = await run(selected, before: scan.snapshot, forceQuit: args.contains("--force-quit"), keepKeys: keepKeys)
        printLeftovers(report.leftovers)
        return exitStatus(report)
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

        return exitStatus(await run(selected, before: scan.snapshot, forceQuit: args.contains("--force-quit")))
    }

    static func run(_ selected: [TargetGroup], before: ResourceSnapshot, forceQuit: Bool, keepKeys: Set<String> = []) async -> RunReport {
        var options = Executor.Options()
        options.forceQuitUnresponsiveApps = forceQuit
        options.keepKeys = keepKeys
        let executor = Executor(options: options) { print($0) }
        let report = await executor.run(groups: selected, before: before)
        try? RestoreStore().merge(report.restoreItems)

        print("")
        printSnapshot("Before", report.before)
        printSnapshot("After ", report.after)
        print("")
        for outcome in report.outcomes {
            print("\(outcome.displayName): \(outcome.status)\(outcome.respawnedCount > 0 ? " (\(outcome.respawnedCount) respawned)" : "")")
            for action in outcome.actions { print("    \(action)") }
        }
        return report
    }

    static func exitStatus(_ report: RunReport) -> Int32 {
        report.outcomes.allSatisfy(\.status.isSuccess) ? 0 : 2
    }

    static func printLeftovers(_ leftovers: [Leftover]) {
        print("")
        guard !leftovers.isEmpty else { print("Nothing else is running that is not part of macOS."); return }
        print("Still running, not part of macOS (\(leftovers.count)):")
        for item in leftovers {
            let memory = item.group.footprintKnown ? Format.bytes(item.group.totalFootprint) : "?"
            print("  \(item.group.displayName)  [\(item.group.processes.count) proc, \(memory)]  id=\(item.id)")
            print("      \(item.reason)")
        }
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
