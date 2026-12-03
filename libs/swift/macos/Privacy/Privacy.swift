import CAutomation
package import CasePaths
import Configuration
import CoreGraphics
import Darwin
package import Encoding
package import Foundation
package import Telemetry

// --- [CONSTANTS] -----------------------------------------------------------------------

private let privacySettingsBase = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?"

// --- [MODELS] --------------------------------------------------------------------------

package enum Permission: String, CaseIterable, Encodable, Sendable {
    case accessibility
    case screenCapture
    case postEvent

    package static let automationSettingsURI: String = privacySettingsBase + "Privacy_Automation"

    package var settingsURI: String {
        switch self {
            case .accessibility, .postEvent: privacySettingsBase + "Privacy_Accessibility"
            case .screenCapture: privacySettingsBase + "Privacy_ScreenCapture"
        }
    }

    package func isHeld(asking: Bool) -> Bool {
        switch (self, asking) {
            case (.accessibility, _): privacyAccessibilityTrusted(prompt: asking)
            case (.screenCapture, false): CGPreflightScreenCaptureAccess()
            case (.screenCapture, true): CGRequestScreenCaptureAccess()
            case (.postEvent, false): CGPreflightPostEventAccess()
            case (.postEvent, true): CGRequestPostEventAccess()
        }
    }

    package var missing: PrivacyFailure? {
        guard !isHeld(asking: false) else { return nil }
        let process: pid_t = getpid()
        let responsible: pid_t = processResponsiblePID(process)
        let parent: String? = responsible == process ? nil : processName(of: responsible)
        return PrivacyFailure(subject: rawValue, reason: .denied(responsible: parent, settings: settingsURI))
    }

    package func check() throws(PrivacyFailure) {
        if let missing { throw missing }
    }

    package static func requestMissing(for identity: ProgramIdentity) throws(AggregateError<PrivacyFailure>) {
        let missing = allCases.filter { permission in !permission.isHeld(asking: false) }
        guard !missing.isEmpty else { return }
        let process: pid_t = getpid()
        var signingError: PrivacyFailure?
        if processResponsiblePID(process) == process {
            var requirement: Data?
            let status = codeSelfSignature { req, _ in requirement = req }
            if status == errSecSuccess, let requirement {
                for permission in missing {
                    let key: ConfigKey = ["grants", "requested", permission.rawValue]
                    guard identity.settings.bytes(forKey: key).map(Data.init) != requirement else { continue }
                    _ = permission.isHeld(asking: true)
                    identity.store(requirement, forKey: key)
                }
            } else {
                signingError = PrivacyFailure(subject: identity.identifier, reason: .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(status))))
            }
        }
        let failures: [PrivacyFailure] = [signingError].compactMap(\.self) + missing.compactMap(\.missing)
        if let aggregated = AggregateError(failures) { throw aggregated }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

package struct PrivacyFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case denied(responsible: String?, settings: String)
        case foundation(NSError)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .denied: [:]
            case .foundation(let error): [NSUnderlyingErrorKey: error]
        }
    }
}
