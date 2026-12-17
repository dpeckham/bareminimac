import AppKit

@MainActor
public enum RunningApps {
    /// LaunchServices apps currently running, keyed by pid.
    public static func snapshot() -> [pid_t: AppInfo] {
        var result: [pid_t: AppInfo] = [:]
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            let policy = app.activationPolicy
            result[app.processIdentifier] = AppInfo(
                pid: app.processIdentifier,
                bundleID: app.bundleIdentifier,
                bundlePath: app.bundleURL?.path,
                name: app.localizedName,
                isRegular: policy == .regular,
                canQuitGracefully: app.bundleURL != nil && (policy == .regular || policy == .accessory)
            )
        }
        return result
    }
}
