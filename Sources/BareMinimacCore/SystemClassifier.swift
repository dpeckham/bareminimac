import Foundation

/// Pure rules describing what counts as "part of macOS". Kept free of system calls so they can be unit tested.
public enum SystemClassifier {
    /// Locations that live on the sealed, read-only system volume or the OS cryptexes.
    static let systemPrefixes = [
        "/System/",
        "/usr/",
        "/bin/",
        "/sbin/",
        "/Library/Apple/",
        "/private/var/db/com.apple.",
        "/System/Volumes/Preboot/Cryptexes/",
    ]
    /// Writable locations that sit under a system prefix but hold user- or third-party-installed code.
    static let nonSystemPrefixes = [
        "/usr/local/",
        "/System/Volumes/Data/",
    ]

    /// Locations on the cryptographically sealed system volume (or OS cryptexes); nothing there can be modified.
    public static func isSealedLocation(_ path: String) -> Bool {
        if path.hasPrefix("/System/Volumes/Preboot/Cryptexes/") { return true }
        if nonSystemPrefixes.contains(where: path.hasPrefix) { return false }
        return ["/System/", "/usr/", "/bin/", "/sbin/"].contains(where: path.hasPrefix)
    }

    public static func isSystemLocation(_ path: String) -> Bool {
        if path.hasPrefix("/System/Volumes/Preboot/Cryptexes/") { return true }
        if nonSystemPrefixes.contains(where: path.hasPrefix) { return false }
        return systemPrefixes.contains(where: path.hasPrefix)
    }

    public enum Origin: String, Sendable, Codable {
        /// Part of macOS. Never touched.
        case system
        /// A regular app that ships with macOS (Safari, Mail, Music…). Offered, unselected by default.
        case appleApp
        /// Everything else: third-party apps, agents, daemons, CLIs, Homebrew, Xcode, etc.
        case nonSystem
    }

    /// Apple apps that must stay running even if the user opts into quitting Apple apps.
    public static let essentialAppleBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.loginwindow",
        "com.apple.systemuiserver",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.WindowManager",
        "com.apple.Spotlight",
    ]

    /// - Parameters:
    ///   - path: executable path, if known
    ///   - appleSigned: whether the code satisfies `anchor apple`; nil when it could not be determined
    ///   - isRegularApp: whether the process is a Dock-visible app
    public static func origin(path: String?, appleSigned: Bool?, isRegularApp: Bool, bundleID: String?) -> Origin {
        // When we cannot tell what something is, leave it alone.
        guard let path else { return .system }
        let inSystemLocation = isSystemLocation(path)
        if inSystemLocation {
            // Code on the sealed system volume is Apple's. If the signature check positively failed
            // something is odd, but killing unknown OS-volume code is not worth the risk.
            if isRegularApp, let bundleID, !essentialAppleBundleIDs.contains(bundleID), appleSigned != false {
                return .appleApp
            }
            return .system
        }
        // Outside the system volume nothing is part of macOS, even Apple-signed code (e.g. Xcode).
        return .nonSystem
    }

    /// A reason to leave a target unselected by default because stopping it can have side effects.
    public static func caution(path: String?, launchdLabel: String?) -> String? {
        if let launchdLabel, launchdLabel.hasPrefix("NetworkExtension.") || launchdLabel.hasPrefix("com.apple.networkextension") {
            return "Network extension (VPN, filter, proxy). Stopping it can interrupt networking."
        }
        guard let path else { return nil }
        if path.hasPrefix("/Library/SystemExtensions/") {
            return "System extension (network, security or driver). Stopping it can interrupt networking or devices."
        }
        if path.contains("/Input Methods/") {
            return "Input method. Stopping it can change how keyboard input works."
        }
        return nil
    }

    /// The outermost `.app` bundle containing `path`, e.g. the app that owns a helper process.
    public static func outermostAppBundle(of path: String) -> String? {
        guard let range = path.range(of: ".app/") else {
            return path.hasSuffix(".app") ? path : nil
        }
        return String(path[path.startIndex..<range.lowerBound]) + ".app"
    }
}
