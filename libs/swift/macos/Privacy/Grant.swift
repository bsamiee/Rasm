import AppKit
@unsafe @preconcurrency import ApplicationServices
import Darwin
package import Foundation
import SPI

// --- [MODELS] --------------------------------------------------------------------------

package enum PrivacyPane: String, Sendable {
    case accessibility = "Privacy_Accessibility"
    case screenCapture = "Privacy_ScreenCapture"
    case automation = "Privacy_Automation"

    private static let privacySecurity: URL? = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")

    package var settings: URL? { Self.privacySecurity?.appending(queryItems: [URLQueryItem(name: rawValue, value: nil)]) }
}

package enum Grant: String, CaseIterable, Encodable, Sendable {
    case accessibility
    case screenCapture
    case postEvent

    package func isHeld(asking: Bool) -> Bool {
        switch (self, asking) {
            case (.accessibility, _): unsafe AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): asking] as CFDictionary)
            case (.screenCapture, false): CGPreflightScreenCaptureAccess()
            case (.screenCapture, true): CGRequestScreenCaptureAccess()
            case (.postEvent, false): CGPreflightPostEventAccess()
            case (.postEvent, true): CGRequestPostEventAccess()
        }
    }

    package var missing: PrivacyFailure? {
        guard !isHeld(asking: false) else { return nil }
        let process: pid_t = getpid()
        let responsible: pid_t = responsiblePID(process)
        let parent: String? = NSRunningApplication(processIdentifier: responsible)?.localizedName
        let pane: PrivacyPane =
            switch self {
                case .accessibility, .postEvent: .accessibility
                case .screenCapture: .screenCapture
            }
        let reason: PrivacyFailure.Reason = responsible == process ? .noGrant(settings: pane.settings) : .parentLacksGrant(parent: parent, settings: pane.settings)
        return PrivacyFailure(subject: ProcessInfo.processInfo.processName, reason: reason)
    }

    package func check() throws(PrivacyFailure) {
        if let missing { throw missing }
    }
}
