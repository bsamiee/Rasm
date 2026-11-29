import AppKit
@unsafe @preconcurrency import ApplicationServices
import Darwin
import Foundation
import SPI

// --- [CONSTANTS] -----------------------------------------------------------------------

package let privacySettings: String = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"

// --- [MODELS] --------------------------------------------------------------------------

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
        let (process, responsible) = (getpid(), responsiblePID(getpid()))
        let parent: String? = NSRunningApplication(processIdentifier: responsible)?.localizedName
        let pane: String =
            switch self {
                case .accessibility, .postEvent: "Accessibility"
                case .screenCapture: "ScreenCapture"
            }
        let settings: String = "\(privacySettings)?Privacy_\(pane)"
        let reason: PrivacyFailure.Reason =
            responsible == process ? .noGrant(pane: pane, settings: settings) : .parentLacksGrant(pane: pane, parent: parent, settings: settings)
        return PrivacyFailure(subject: ProcessInfo.processInfo.processName, reason: reason)
    }

    package func check() throws(PrivacyFailure) {
        if let missing { throw missing }
    }
}
