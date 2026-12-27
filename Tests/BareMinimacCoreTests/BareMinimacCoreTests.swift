import Testing
import Foundation
@testable import BareMinimacCore

@Suite struct SystemClassifierTests {
    @Test(arguments: [
        "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
        "/usr/libexec/trustd",
        "/usr/sbin/cfprefsd",
        "/bin/zsh",
        "/sbin/launchd",
        "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari",
        "/Library/Apple/usr/libexec/oah/RosettaLinux",
    ])
    func systemLocations(path: String) {
        #expect(SystemClassifier.isSystemLocation(path))
    }

    @Test(arguments: [
        "/usr/local/bin/node",
        "/opt/homebrew/bin/redis-server",
        "/Applications/Slack.app/Contents/MacOS/Slack",
        "/System/Volumes/Data/Applications/Slack.app/Contents/MacOS/Slack",
        "/Library/PrivilegedHelperTools/com.docker.vmnetd",
        "/Users/me/.local/bin/tool",
        "/Applications/Xcode.app/Contents/MacOS/Xcode",
        "/Library/Developer/CommandLineTools/usr/bin/git",
    ])
    func nonSystemLocations(path: String) {
        #expect(!SystemClassifier.isSystemLocation(path))
    }

    @Test func sealedLocationsExcludeDataVolumeApplePaths() {
        #expect(SystemClassifier.isSealedLocation("/usr/libexec/trustd"))
        #expect(!SystemClassifier.isSealedLocation("/Library/Apple/usr/libexec/oah/RosettaLinux"))
        #expect(!SystemClassifier.isSealedLocation("/usr/local/bin/x"))
    }

    @Test func unknownPathIsTreatedAsSystem() {
        #expect(SystemClassifier.origin(path: nil, appleSigned: nil, isRegularApp: false, bundleID: nil) == .system)
    }

    @Test func appleAppsAreDistinguishedFromCoreSystem() {
        let safari = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari"
        #expect(SystemClassifier.origin(path: safari, appleSigned: true, isRegularApp: true, bundleID: "com.apple.Safari") == .appleApp)
        let finder = "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"
        #expect(SystemClassifier.origin(path: finder, appleSigned: true, isRegularApp: true, bundleID: "com.apple.finder") == .system)
        #expect(SystemClassifier.origin(path: "/usr/libexec/trustd", appleSigned: true, isRegularApp: false, bundleID: nil) == .system)
    }

    @Test func appleSignedOutsideSystemIsNotPartOfMacOS() {
        #expect(SystemClassifier.origin(path: "/Applications/Xcode.app/Contents/MacOS/Xcode", appleSigned: true, isRegularApp: true, bundleID: "com.apple.dt.Xcode") == .nonSystem)
    }

    @Test func outermostBundle() {
        #expect(SystemClassifier.outermostAppBundle(of: "/Applications/Foo.app/Contents/Frameworks/Foo Helper.app/Contents/MacOS/Foo Helper") == "/Applications/Foo.app")
        #expect(SystemClassifier.outermostAppBundle(of: "/opt/homebrew/bin/node") == nil)
    }

    @Test func cautions() {
        #expect(SystemClassifier.caution(path: "/Library/SystemExtensions/X/y.systemextension/Contents/MacOS/y", launchdLabel: nil) != nil)
        #expect(SystemClassifier.caution(path: "/x", launchdLabel: "NetworkExtension.com.example.vpn") != nil)
        #expect(SystemClassifier.caution(path: "/Applications/Slack.app/Contents/MacOS/Slack", launchdLabel: nil) == nil)
    }
}

@Suite struct LaunchdTests {
    @Test func parsesListSkippingStoppedAndLaunchServicesApps() {
        let output = """
        PID\tStatus\tLabel
        -\t0\tcom.apple.SafariHistoryServiceAgent
        1239\t0\tcom.apple.progressd
        1379\t0\tapplication.com.example.editor.12345678.12345679
        831\t0\tcom.example.agent
        """
        let jobs = Launchd.parseList(output, domain: "gui/501")
        #expect(jobs.map(\.label) == ["com.apple.progressd", "com.example.agent"])
        #expect(jobs.last?.pid == 831)
        #expect(jobs.last?.serviceTarget == "gui/501/com.example.agent")
    }

    @Test func parsesSystemServicesBlockOnly() {
        let output = """
        system = {
        \ttype = system
        \tservices = {
        \t\t       0      - \tcom.vix.cron
        \t\t   30574      - \tcom.example.updater
        \t\t     575      - \tcom.docker.vmnetd
        \t}
        \tdisabled services = {
        \t\t"com.docker.socket" => enabled
        \t}
        }
        """
        let jobs = Launchd.parseSystemServices(output)
        #expect(jobs.map(\.label) == ["com.example.updater", "com.docker.vmnetd"])
        #expect(jobs.allSatisfy { $0.isSystemDomain })
    }

    @Test func parsesPlistPath() {
        #expect(Launchd.parsePlistPath("gui/501/x = {\n\tactive count = 4\n\tpath = /Users/me/Library/LaunchAgents/x.plist\n\ttype = LaunchAgent\n") == "/Users/me/Library/LaunchAgents/x.plist")
        #expect(Launchd.parsePlistPath("x = {\n\tpath = (submitted by smd.348)\n") == nil)
    }

    @Test func rejectsUnsafeLabels() {
        #expect(Launchd.isSafeLabel("NetworkExtension.com.example.vpn.network-extension.1.2.3"))
        #expect(Launchd.isSafeLabel("ABCDE12345.com.example.browser-helper"))
        #expect(!Launchd.isSafeLabel("evil'; rm -rf / #"))
        #expect(!Launchd.isSafeLabel("a b"))
        #expect(!Launchd.isSafeLabel("a/b"))
        #expect(!Launchd.isSafeLabel(""))
        #expect(!Launchd.isSafeLabel("é"))
    }
}

@Suite struct AdminScriptTests {
    @Test func buildsGuardedScript() throws {
        let script = try AdminScript.shellScript(
            systemLabels: ["com.docker.vmnetd"],
            processes: [.init(pid: 575, startTime: "Wed Dec 17 06:54:01 2026")],
            grace: 2
        )
        #expect(script.contains("/bin/launchctl bootout 'system/com.docker.vmnetd'"))
        #expect(script.contains("same 575 'Wed Dec 17 06:54:01 2026' && /bin/kill -TERM 575"))
        #expect(script.contains("same 575 'Wed Dec 17 06:54:01 2026' && /bin/kill -KILL 575"))
        #expect(script.contains("/bin/sleep 2"))
    }

    @Test func rejectsInjection() {
        #expect(throws: AdminScript.BuildError.unsafeLabel("x'; reboot; '")) {
            try AdminScript.shellScript(systemLabels: ["x'; reboot; '"], processes: [])
        }
        #expect(throws: AdminScript.BuildError.unsafeStartTime("Wed'$(reboot)'")) {
            try AdminScript.shellScript(systemLabels: [], processes: [.init(pid: 10, startTime: "Wed'$(reboot)'")])
        }
        #expect(throws: AdminScript.BuildError.invalidPID(1)) {
            try AdminScript.shellScript(systemLabels: [], processes: [.init(pid: 1, startTime: "Wed")])
        }
    }

    @Test func appleScriptEscaping() {
        let wrapped = AdminScript.appleScript(for: #"echo "a\b""#)
        #expect(wrapped == #"do shell script "echo \"a\\b\"" with administrator privileges"#)
    }

    @Test func normalizesStartTime() {
        #expect(AdminScript.normalizeStartTime(" Wed Dec  7 06:54:01 2026 ") == "Wed Dec 7 06:54:01 2026")
    }

    /// Runs the generated script without privileges against processes we own: the guard must
    /// spare a process whose start time does not match and kill (TERM, then KILL) one that does.
    @Test func generatedScriptKillsOnlyMatchingInstances() throws {
        func spawnTermIgnoringSleeper() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "trap '' TERM; exec /bin/sleep 60"]
            try process.run()
            return process
        }
        let target = try spawnTermIgnoringSleeper()
        let bystander = try spawnTermIgnoringSleeper()
        defer { bystander.terminate(); kill(bystander.processIdentifier, SIGKILL) }
        Thread.sleep(forTimeInterval: 0.3)

        let times = AdminScript.startTimes(of: [target.processIdentifier])
        let targetTime = try #require(times[target.processIdentifier])
        let script = try AdminScript.shellScript(systemLabels: [], processes: [
            .init(pid: target.processIdentifier, startTime: targetTime),
            .init(pid: bystander.processIdentifier, startTime: "Mon Jan 1 00:00:00 2001"),
        ], grace: 1)
        let result = Command.run("/bin/sh", ["-c", script])
        #expect(result.succeeded)
        target.waitUntilExit()
        #expect(target.terminationReason == .uncaughtSignal && target.terminationStatus == SIGKILL)
        #expect(bystander.isRunning)
    }

    @Test func startTimesMatchWhatTheScriptCompares() throws {
        // The script compares normalised live `ps` output with what we captured; both must agree.
        let pid = getpid()
        let times = AdminScript.startTimes(of: [pid])
        let captured = try #require(times[pid])
        let live = Command.run("/bin/sh", ["-c", "LC_ALL=C /bin/ps -o lstart= -p \(pid) | /usr/bin/tr -s ' ' | /usr/bin/sed 's/^ //;s/ $//'"])
        #expect(live.stdout.trimmingCharacters(in: .newlines) == captured)
        #expect(AdminScript.isSafeStartTime(captured))
    }
}

@Suite struct ProcessTableTests {
    @Test func seesSelfWithStableIdentity() throws {
        let me = try #require(ProcessTable.lookup(getpid()))
        #expect(me.realUID == getuid())
        #expect(ProcessTable.isSameInstance(getpid(), startMicros: me.startMicros))
        #expect(!ProcessTable.isSameInstance(getpid(), startMicros: me.startMicros + 1))
        #expect(ProcessTable.all().contains { $0.pid == getpid() })
        #expect(ProcessTable.usage(getpid()) != nil)
    }

    @Test func samplerReportsPlausibleNumbers() async {
        let (snapshot, _) = await ResourceSampler.measure(window: .milliseconds(300))
        #expect(snapshot.memoryTotal > 0)
        #expect(snapshot.memoryUsed > 0 && snapshot.memoryUsed <= snapshot.memoryTotal)
        #expect((0...1).contains(snapshot.cpuUsage))
        #expect(snapshot.processCount > 10)
    }
}

@Suite struct RestoreStoreTests {
    @Test func mergeDeduplicates() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bm-restore-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = RestoreStore(fileURL: url)
        let agent = RestoreItem(kind: .launchAgent(domain: "gui/501", label: "a", plistPath: "/x.plist"), displayName: "a")
        let app = RestoreItem(kind: .app(bundlePath: "/Applications/X.app"), displayName: "X")
        try store.merge([agent])
        try store.merge([agent, app])
        #expect(store.load() == [agent, app])
    }
}

@Suite struct RecommendationTests {
    private func group(_ id: String, _ change: (inout TargetGroup) -> Void = { _ in }) -> TargetGroup {
        var group = TargetGroup(
            id: id, displayName: id, kind: .app, origin: .nonSystem, bundlePath: nil, bundleID: nil, processes: [],
            launchdJobs: [], appPIDs: [], requiresAdmin: false, caution: nil, protectedReason: nil, kept: false
        )
        change(&group)
        return group
    }

    @Test func recommendsOnlyPlainUserItems() async {
        let (snapshot, _) = await ResourceSampler.measure(window: .milliseconds(50))
        let result = ScanResult(snapshot: snapshot, groups: [
            group("plain"),
            group("kept") { $0.kept = true },
            group("apple") { $0.origin = .appleApp },
            group("admin") { $0.requiresAdmin = true },
            group("caution") { $0.caution = "VPN" },
            group("protected") { $0.protectedReason = "host" },
        ])
        #expect(result.recommended.map(\.id) == ["plain"])
    }

    @Test func leftoversExplainEverythingExceptAppleAppsAndSelf() {
        func process(_ pid: pid_t) -> ProcessEntry {
            ProcessEntry(pid: pid, ppid: 1, realUID: getuid(), startMicros: 1, name: "p", path: nil, isSystemBinaryChild: false)
        }
        func outcome(_ id: String, _ status: OutcomeStatus) -> GroupOutcome {
            GroupOutcome(id: id, displayName: id, kind: .app, processCount: 1, footprint: 0, footprintKnown: false,
                         cpuPercent: 0, actions: [], status: status, respawnedCount: 0)
        }
        let groups = [
            group("self") { $0.processes = [process(99)]; $0.protectedReason = "self" },
            group("apple") { $0.processes = [process(2)]; $0.origin = .appleApp },
            group("terminal") { $0.processes = [process(3)]; $0.protectedReason = "host" },
            group("kept") { $0.processes = [process(4)]; $0.kept = true },
            group("vpn") { $0.processes = [process(5)]; $0.caution = "VPN"; $0.requiresAdmin = true },
            group("daemon") { $0.processes = [process(6)]; $0.requiresAdmin = true },
            group("unsaved") { $0.processes = [process(7)] },
            group("respawned") { $0.processes = [process(8)] },
            group("new") { $0.processes = [process(9)] },
        ]
        let left = Leftover.list(groups: groups, outcomes: [outcome("unsaved", .waitingForApp), outcome("respawned", .stopped)], ownPID: 99)
        #expect(left.map(\.id) == ["terminal", "kept", "vpn", "daemon", "unsaved", "respawned", "new"])
        #expect(left.map(\.reason) == [
            "host", "On your Always Keep list.", "VPN", "Root-owned; needs administrator rights to stop.",
            "Has not quit yet; it may be asking about unsaved changes.", "Started again after it was stopped.",
            "Not there when the run began.",
        ])
    }

    @Test func keepListReadsAppPreferencesAndRejectsGarbage() throws {
        let domain = "io.github.dpeckham.BareMinimac.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        #expect(try KeepList.load(domain: domain).isEmpty)
        let entries = [KeepEntry(id: "app:com.example.editor", name: "Editor")]
        defaults.set(try JSONEncoder().encode(entries), forKey: KeepList.defaultsKey)
        #expect(try KeepList.load(domain: domain) == entries)
        defaults.set(Data("nope".utf8), forKey: KeepList.defaultsKey)
        #expect(throws: (any Error).self) { try KeepList.load(domain: domain) }
    }
}
