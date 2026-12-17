import AppKit
import BareMinimacCore
import SwiftUI

struct MainView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            switch model.phase {
            case .idle:
                IdleView(model: model)
            case .scanning:
                BusyView(message: "Finding everything that is not part of macOS and measuring resource use…")
            case let .review(result):
                ReviewView(model: model, result: result)
            case let .running(message):
                BusyView(message: message)
            case let .results(report):
                ResultsView(model: model, report: report)
            }
        }
        .frame(minWidth: 620, minHeight: 560)
    }
}

// MARK: Idle

struct IdleView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "leaf.circle.fill").font(.system(size: 44)).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Bare Minimac").font(.title.bold())
                    Text("Stop every app, agent, login item and process that is not part of macOS, to free memory, CPU and network for something demanding.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Nothing is stopped until you review the list and confirm. Apps are asked to quit normally first, so they can save your work.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button { model.scan() } label: {
                    Label("Scan", systemImage: "magnifyingglass").frame(minWidth: 120)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                if model.lastReport != nil {
                    Button("Show Last Results") { model.showLastResults() }.controlSize(.large)
                }
            }
            if let notice = model.notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            RestoreSection(model: model)
            KeepListSection(model: model)
            Spacer()
        }
        .padding(24)
    }
}

struct RestoreSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if !model.restoreItems.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Stopped earlier").font(.headline)
                Text(model.restoreItems.map(\.displayName).joined(separator: ", "))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(3)
                HStack {
                    Button("Restart All") { model.restoreAll() }
                    Button("Forget") { model.forgetRestoreItems() }
                }
                Text("Launch agents are also reloaded automatically the next time you log in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct KeepListSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Always keep running").font(.headline)
            if model.keepList.isEmpty {
                Text("Nothing yet. Use “Keep” on an item in the review list to add it.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.keepList) { entry in
                            HStack {
                                Text(entry.name)
                                Spacer()
                                Button("Remove") { model.unkeep(entry.id) }.buttonStyle(.link)
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
        }
    }
}

struct BusyView: View {
    let message: String

    var body: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Review

struct ReviewView: View {
    @ObservedObject var model: AppModel
    let result: ScanResult

    private var sections: [(title: String, groups: [TargetGroup])] {
        var sections: [(String, [TargetGroup])] = []
        for kind in GroupKind.allCases {
            let groups = result.groups.filter { $0.kind == kind && $0.origin == .nonSystem }
            if !groups.isEmpty { sections.append((kind.title, groups)) }
        }
        let apple = result.groups.filter { $0.origin == .appleApp }
        if !apple.isEmpty { sections.append(("Apple apps (part of macOS, off by default)", apple)) }
        return sections
    }

    private var selectedGroups: [TargetGroup] { result.groups.filter { model.selection.contains($0.id) } }
    private var adminParts: Int { selectedGroups.reduce(0) { $0 + $1.adminPartCount } }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Review what will be stopped").font(.title2.bold())
                SnapshotLine(snapshot: result.snapshot)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 12)

            List {
                if result.groups.isEmpty {
                    Text("Nothing is running outside macOS.").foregroundStyle(.secondary)
                }
                ForEach(sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.groups) { group in
                            GroupRow(model: model, group: group, result: result)
                        }
                    }
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Force quit apps that have not quit after 10 seconds (unsaved work in them is lost)", isOn: $model.forceQuitUnresponsiveApps)
                if adminParts > 0 {
                    Toggle("Also stop \(adminParts) root-owned process\(adminParts == 1 ? "" : "es") (asks for an administrator password)", isOn: $model.useAdminRights)
                }
                Toggle("Always keep the items I unchecked", isOn: $model.rememberUnchecked)
                HStack {
                    let memory = selectedGroups.reduce(UInt64(0)) { $0 + $1.totalFootprint }
                    Text("\(selectedGroups.count) selected · about \(Format.bytes(memory)) of memory")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { model.reset() }.keyboardShortcut(.cancelAction)
                    Button("Stop \(selectedGroups.count) Item\(selectedGroups.count == 1 ? "" : "s")") { model.run(result) }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(selectedGroups.isEmpty)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
    }
}

struct GroupRow: View {
    @ObservedObject var model: AppModel
    let group: TargetGroup
    let result: ScanResult
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { model.selection.contains(group.id) },
                    set: { model.setSelected(group, $0, in: result) }
                ))
                .labelsHidden()
                .disabled(!group.isSelectable)
                GroupIcon(bundlePath: group.bundlePath, kind: group.kind)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(group.displayName).fontWeight(.medium).lineLimit(1)
                        badges
                    }
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(group.footprintKnown ? Format.bytes(group.totalFootprint) : "—").monospacedDigit()
                    Text("CPU \(Format.cpu(group.totalCPU))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Menu {
                    Button(expanded ? "Hide Processes" : "Show Processes") { expanded.toggle() }
                    if group.isSelectable {
                        if group.kept {
                            Button("Stop Keeping") { model.unkeep(group.id) }
                        } else {
                            Button("Always Keep") { model.keep(group) }
                        }
                    }
                    if let path = group.bundlePath ?? group.processes.first?.path {
                        Button("Show in Finder") { NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "") }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            if let note = group.protectedReason ?? group.caution {
                Text(note).font(.caption).foregroundStyle(.orange).padding(.leading, 62)
            }
            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(group.processes) { process in
                        HStack {
                            Text("\(process.pid)").monospacedDigit().frame(width: 56, alignment: .trailing)
                            Text(process.path ?? process.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if process.needsAdmin { Text("root").foregroundStyle(.orange) }
                            Text(process.footprint.map(Format.bytes) ?? "—").monospacedDigit()
                        }
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 30)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        var parts = ["\(group.processes.count) process\(group.processes.count == 1 ? "" : "es")"]
        if !group.launchdJobs.isEmpty { parts.append("launchd: \(group.launchdJobs.map(\.label).joined(separator: ", "))") }
        else if let id = group.bundleID { parts.append(id) }
        else if let path = group.processes.first?.path { parts.append(path) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var badges: some View {
        if group.protectedReason != nil { Badge(text: "Protected", color: .gray) }
        if group.kept { Badge(text: "Kept", color: .blue) }
        if group.requiresAdmin { Badge(text: "Admin", color: .orange) }
        else if group.adminPartCount > 0 { Badge(text: "\(group.adminPartCount) root", color: .orange) }
        if group.caution != nil { Badge(text: "Caution", color: .orange) }
    }
}

struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}

struct GroupIcon: View {
    let bundlePath: String?
    let kind: GroupKind

    var body: some View {
        if let bundlePath {
            Image(nsImage: NSWorkspace.shared.icon(forFile: bundlePath)).resizable().frame(width: 24, height: 24)
        } else {
            Image(systemName: symbol).font(.system(size: 16)).frame(width: 24, height: 24).foregroundStyle(.secondary)
        }
    }

    private var symbol: String {
        switch kind {
        case .app: "app"
        case .backgroundAgent: "gearshape.2"
        case .commandLine: "terminal"
        case .systemDaemon: "lock.shield"
        }
    }
}

struct SnapshotLine: View {
    let snapshot: ResourceSnapshot

    var body: some View {
        Text("Memory \(Format.bytes(snapshot.memoryUsed)) used of \(Format.bytes(snapshot.memoryTotal)) · CPU \(Format.percent(snapshot.cpuUsage)) · Network ↓\(Format.rate(snapshot.networkInBytesPerSecond)) ↑\(Format.rate(snapshot.networkOutBytesPerSecond)) · \(snapshot.nonSystemProcessCount) non-system processes")
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

// MARK: Results

struct ResultsView: View {
    @ObservedObject var model: AppModel
    let report: RunReport

    private var waitingCount: Int { report.outcomes.filter { $0.status == .waitingForApp }.count }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    ComparisonTable(before: report.before, after: report.after)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("What was stopped").font(.headline)
                        ForEach(report.outcomes) { outcome in
                            OutcomeRow(outcome: outcome)
                            Divider()
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                if !model.restoreItems.isEmpty {
                    Button("Restart Stopped Items") { model.restoreAll() }
                }
                if let notice = model.notice {
                    Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                if waitingCount > 0 {
                    Button("Force Quit \(waitingCount) App\(waitingCount == 1 ? "" : "s")") { model.forceQuitWaitingApps() }
                }
                Button("Done") { model.reset() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
    }

    private var header: some View {
        let stopped = report.outcomes.filter(\.status.isSuccess).count
        let freed = Int64(report.before.memoryUsed) - Int64(report.after.memoryUsed)
        return VStack(alignment: .leading, spacing: 4) {
            Text(freed > 0 ? "Freed \(Format.bytes(UInt64(freed))) of memory" : "Done").font(.title2.bold())
            Text("Stopped \(stopped) of \(report.outcomes.count) items in \(String(format: "%.0f", report.finishedAt.timeIntervalSince(report.startedAt))) s, finished \(report.finishedAt.formatted(date: .omitted, time: .shortened)).")
                .foregroundStyle(.secondary)
            if waitingCount > 0 {
                Text("\(waitingCount) app\(waitingCount == 1 ? " has" : "s have") not quit yet, probably because \(waitingCount == 1 ? "it is" : "they are") asking about unsaved changes. Switch to \(waitingCount == 1 ? "it" : "them") to answer, or force quit.")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ComparisonTable: View {
    let before: ResourceSnapshot
    let after: ResourceSnapshot

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
            GridRow {
                Text("").gridColumnAlignment(.leading)
                Text("Before").font(.caption.weight(.semibold)).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                Text("After").font(.caption.weight(.semibold)).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                Text("Change").font(.caption.weight(.semibold)).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            }
            Divider().gridCellColumns(4)
            row("Memory used", Format.bytes(before.memoryUsed), Format.bytes(after.memoryUsed),
                bytesChange(before.memoryUsed, after.memoryUsed), improved: after.memoryUsed < before.memoryUsed)
            row("Memory available", Format.bytes(before.memoryAvailable), Format.bytes(after.memoryAvailable),
                bytesChange(before.memoryAvailable, after.memoryAvailable), improved: after.memoryAvailable > before.memoryAvailable)
            row("Compressed", Format.bytes(before.memoryCompressed), Format.bytes(after.memoryCompressed),
                bytesChange(before.memoryCompressed, after.memoryCompressed), improved: after.memoryCompressed < before.memoryCompressed)
            row("Swap used", Format.bytes(before.swapUsed), Format.bytes(after.swapUsed),
                bytesChange(before.swapUsed, after.swapUsed), improved: after.swapUsed < before.swapUsed)
            row("Memory pressure", before.pressureDescription, after.pressureDescription, "",
                improved: after.memoryPressureLevel < before.memoryPressureLevel)
            row("CPU in use", Format.percent(before.cpuUsage), Format.percent(after.cpuUsage),
                String(format: "%+.0f pts", (after.cpuUsage - before.cpuUsage) * 100), improved: after.cpuUsage < before.cpuUsage)
            row("Load average (1 min)", String(format: "%.2f", before.loadAverage1m), String(format: "%.2f", after.loadAverage1m),
                String(format: "%+.2f", after.loadAverage1m - before.loadAverage1m), improved: after.loadAverage1m < before.loadAverage1m)
            row("Network in", Format.rate(before.networkInBytesPerSecond), Format.rate(after.networkInBytesPerSecond),
                "", improved: after.networkInBytesPerSecond < before.networkInBytesPerSecond)
            row("Network out", Format.rate(before.networkOutBytesPerSecond), Format.rate(after.networkOutBytesPerSecond),
                "", improved: after.networkOutBytesPerSecond < before.networkOutBytesPerSecond)
            row("Processes", "\(before.processCount)", "\(after.processCount)",
                String(format: "%+d", after.processCount - before.processCount), improved: after.processCount < before.processCount)
            row("Non-system processes", "\(before.nonSystemProcessCount)", "\(after.nonSystemProcessCount)",
                String(format: "%+d", after.nonSystemProcessCount - before.nonSystemProcessCount),
                improved: after.nonSystemProcessCount < before.nonSystemProcessCount)
        }
        .padding(14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    private func bytesChange(_ before: UInt64, _ after: UInt64) -> String {
        Format.signedBytes(Int64(after) - Int64(before))
    }

    @ViewBuilder
    private func row(_ title: String, _ before: String, _ after: String, _ change: String, improved: Bool) -> some View {
        GridRow {
            Text(title)
            Text(before).monospacedDigit()
            Text(after).monospacedDigit().fontWeight(.medium)
            Text(change).monospacedDigit().foregroundStyle(improved ? .green : .secondary)
        }
    }
}

struct OutcomeRow: View {
    let outcome: GroupOutcome
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                GroupIcon(bundlePath: outcome.bundlePath, kind: outcome.kind)
                VStack(alignment: .leading, spacing: 2) {
                    Text(outcome.displayName).fontWeight(.medium)
                    Text("\(outcome.processCount) process\(outcome.processCount == 1 ? "" : "es") · \(outcome.footprintKnown ? Format.bytes(outcome.footprint) : "memory unknown") · CPU \(Format.cpu(outcome.cpuPercent))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                StatusLabel(status: outcome.status)
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.borderless)
            }
            if outcome.respawnedCount > 0 {
                Text("\(outcome.respawnedCount) process\(outcome.respawnedCount == 1 ? "" : "es") from this item started again after it was stopped.")
                    .font(.caption).foregroundStyle(.orange).padding(.leading, 34)
            }
            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(outcome.actions.enumerated()), id: \.offset) { _, action in
                        Text("• \(action)").font(.caption).foregroundStyle(.secondary)
                    }
                    if outcome.actions.isEmpty {
                        Text("• Already gone").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 34)
            }
        }
    }
}

struct StatusLabel: View {
    let status: OutcomeStatus

    var body: some View {
        switch status {
        case .stopped: Label("Stopped", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case let .partial(remaining): Label("\(remaining) still running", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .waitingForApp: Label("Not quit yet", systemImage: "hourglass").foregroundStyle(.orange)
        case let .failed(reason): Label("Failed", systemImage: "xmark.circle.fill").foregroundStyle(.red).help(reason)
        case let .skipped(reason): Label("Skipped", systemImage: "minus.circle.fill").foregroundStyle(.secondary).help(reason)
        }
    }
}
