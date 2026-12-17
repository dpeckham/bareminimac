import Foundation
import Security

/// Answers "is this running code signed by Apple as part of the OS?".
/// Not thread-safe; create one per scan.
final class CodeSignatureChecker {
    enum Verdict { case apple, notApple, unknown }

    /// `anchor apple` is satisfied only by Apple's own code (OS binaries, Apple-built apps),
    /// never by Developer ID or Mac App Store third-party signatures.
    private let appleAnchor: SecRequirement?

    init() {
        var requirement: SecRequirement?
        SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement)
        appleAnchor = requirement
    }

    func verdict(pid: pid_t, path: String?) -> Verdict {
        guard let appleAnchor else { return .unknown }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: pid] as CFDictionary
        if SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code {
            switch SecCodeCheckValidity(code, [], appleAnchor) {
            case errSecSuccess: return .apple
            case errSecCSReqFailed, errSecCSUnsigned: return .notApple
            default: break // fall through to the on-disk check
            }
        }
        guard let path else { return .unknown }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return .unknown }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources)
        switch SecStaticCodeCheckValidity(staticCode, flags, appleAnchor) {
        case errSecSuccess: return .apple
        case errSecCSReqFailed, errSecCSUnsigned: return .notApple
        default: return .unknown
        }
    }
}
