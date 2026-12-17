import AppKit
import BareMinimacCore
import Foundation

@MainActor
final class AppModel: ObservableObject {
    enum Phase {
        case idle
        case scanning
        case review(ScanResult)
        case running(String)
        case results(RunReport)
    }

    @Published var phase: Phase = .idle
    @Published var selection: Set<String> = []
    @Published var rememberUnchecked = false
    @Published var useAdminRights = false
    @Published var forceQuitUnresponsiveApps = Settings.forceQuitUnresponsiveApps {
        didSet { Settings.forceQuitUnresponsiveApps = forceQuitUnresponsiveApps }
    }
    @Published private(set) var keepList: [KeepEntry] = Settings.keepList
    @Published private(set) var restoreItems: [RestoreItem] = []
    @Published private(set) var lastReport: RunReport?
    @Published var notice: String?

    /// Groups from the run that produced `lastReport`, for "force quit the stragglers".
    private var lastRunGroups: [TargetGroup] = []
    private let restoreStore = RestoreStore()

    init() {
        restoreItems = restoreStore.load()
    }

    var isBusy: Bool {
        switch phase {
        case .scanning, .running: true
        default: false
        }
    }

    // MARK: Scan

    func scan() {
        guard !isBusy else { return }
        notice = nil
        phase = .scanning
        let apps = RunningApps.snapshot()
        let options = Scanner.Options(keepKeys: Set(keepList.map(\.id)))
        Task {
            let result = await Task.detached { await Scanner.scan(apps: apps, options: options) }.value
            selection = Set(result.groups.filter(\.defaultSelected).map(\.id))
            useAdminRights = result.groups.contains { selection.contains($0.id) && $0.requiresAdmin }
            phase = .review(result)
        }
    }

    func setSelected(_ group: TargetGroup, _ selected: Bool, in result: ScanResult) {
        guard group.isSelectable else { return }
        if selected { selection.insert(group.id) } else { selection.remove(group.id) }
        // Choosing something that only runs as root implies using administrator rights.
        if selected && group.requiresAdmin { useAdminRights = true }
        if !result.groups.contains(where: { selection.contains($0.id) && $0.adminPartCount > 0 }) {
            useAdminRights = false
        }
    }

    // MARK: Run

    func run(_ result: ScanResult) {
        guard !isBusy else { return }
        let selected = result.groups.filter { selection.contains($0.id) && $0.isSelectable }
        guard !selected.isEmpty else { return }

        if rememberUnchecked {
            var keep = keepList
            for group in result.groups where group.isSelectable && !selection.contains(group.id) && !keep.contains(where: { $0.id == group.id }) {
                keep.append(KeepEntry(id: group.id, name: group.displayName))
            }
            updateKeepList(keep)
        }

        var options = Executor.Options()
        options.forceQuitUnresponsiveApps = forceQuitUnresponsiveApps
        options.useAdminRights = useAdminRights
        options.keepKeys = Set(keepList.map(\.id))
        phase = .running("Starting…")
        let executor = Executor(options: options) { [weak self] message in
            self?.phase = .running(message)
        }
        Task {
            let report = await executor.run(groups: selected, before: result.snapshot)
            lastRunGroups = selected
            recordRestoreItems(report.restoreItems)
            lastReport = report
            phase = .results(report)
            bringToFront?()
        }
    }

    func forceQuitWaitingApps() {
        guard var report = lastReport, !isBusy else { return }
        let waitingIDs = Set(report.outcomes.filter { $0.status == .waitingForApp }.map(\.id))
        let groups = lastRunGroups.filter { waitingIDs.contains($0.id) }
        phase = .running("Force quitting…")
        Task {
            let executor = Executor(options: Executor.Options())
            let statuses = await executor.forceQuit(groups: groups)
            for index in report.outcomes.indices {
                if let status = statuses[report.outcomes[index].id] {
                    report.outcomes[index].status = status
                    report.outcomes[index].actions.append("Force quit")
                }
            }
            lastReport = report
            phase = .results(report)
        }
    }

    // MARK: Restore

    func restoreAll() {
        let items = restoreItems
        guard !items.isEmpty else { return }
        Task {
            let result = await Restorer.restore(items)
            let failed = result.failed.map(\.item)
            restoreItems = failed
            try? restoreStore.save(failed)
            if result.failed.isEmpty {
                notice = "Restarted \(result.restored.count) item\(result.restored.count == 1 ? "" : "s")."
            } else {
                notice = "Restarted \(result.restored.count); could not restart: "
                    + result.failed.map { "\($0.item.displayName) (\($0.reason))" }.joined(separator: ", ")
            }
        }
    }

    func forgetRestoreItems() {
        restoreItems = []
        try? restoreStore.save([])
    }

    private func recordRestoreItems(_ items: [RestoreItem]) {
        try? restoreStore.merge(items)
        restoreItems = restoreStore.load()
    }

    // MARK: Keep list

    func keep(_ group: TargetGroup) {
        guard !keepList.contains(where: { $0.id == group.id }) else { return }
        updateKeepList(keepList + [KeepEntry(id: group.id, name: group.displayName)])
        selection.remove(group.id)
        if case var .review(result) = phase, let index = result.groups.firstIndex(where: { $0.id == group.id }) {
            result.groups[index].kept = true
            phase = .review(result)
        }
    }

    func unkeep(_ id: String) {
        updateKeepList(keepList.filter { $0.id != id })
        if case var .review(result) = phase, let index = result.groups.firstIndex(where: { $0.id == id }) {
            result.groups[index].kept = false
            phase = .review(result)
        }
    }

    private func updateKeepList(_ list: [KeepEntry]) {
        Settings.keepList = list
        keepList = Settings.keepList
    }

    func showLastResults() {
        if let lastReport, !isBusy { phase = .results(lastReport) }
    }

    func reset() {
        if !isBusy { phase = .idle }
    }

    /// Set by the app delegate so results can pull the window forward after other apps quit.
    var bringToFront: (() -> Void)?
}
