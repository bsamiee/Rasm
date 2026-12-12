package import CasePaths
internal import CoreServices.AE
package import Errors
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct AppleEventStatus: StatusCode {
    package let code: OSStatus

    package init(_ code: OSStatus) { self.code = code }

    package static var errorDomain: String { NSOSStatusErrorDomain }

    package var name: String {
        switch code {
        case noErr: "noErr"
        case OSStatus(resNotFound): "resNotFound"
        case OSStatus(procNotFound): "procNotFound"
        case OSStatus(connectionInvalid): "connectionInvalid"
        case OSStatus(errAECoercionFail): "errAECoercionFail"
        case OSStatus(errAEDescNotFound): "errAEDescNotFound"
        case OSStatus(errAEWrongDataType): "errAEWrongDataType"
        case OSStatus(errAENotAEDesc): "errAENotAEDesc"
        case OSStatus(errAEEventNotHandled): "errAEEventNotHandled"
        case OSStatus(errAEWaitCanceled): "errAEWaitCanceled"
        case OSStatus(errAETimeout): "errAETimeout"
        case OSStatus(errAEParamMissed): "errAEParamMissed"
        case OSStatus(errAEEventNotPermitted): "errAEEventNotPermitted"
        case OSStatus(errAEEventWouldRequireUserConsent): "errAEEventWouldRequireUserConsent"
        case OSStatus(errAETargetAddressNotPermitted): "errAETargetAddressNotPermitted"
        default: String(code)
        }
    }
}

@CasePathable @ErrorReason package enum AppleEventReason {
    case undeclared
    case osa(AppleEventStatus)
    case foundation(NSError)
    case unmatched(SearchError)
    case encodingFailed
    case activating
    case notPermitted(AppleEventStatus, settings: URL)
    case undelivered(AppleEventStatus)
    case unanswered(AppleEventStatus)
    case replied(AppleEventStatus, message: String?, offending: String?)
    case cancelled

    static let automationSettings =
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation") ?? URL(filePath: "/System/Applications/System Settings.app")

    package func recoverySuggestion(for subject: String) -> String? {
        switch self {
        case .notPermitted(_, let settings): "Allow Automation access for \(subject) in System Settings (\(settings.absoluteString))."
        case .undeclared, .osa, .foundation, .unmatched, .encodingFailed, .activating, .undelivered, .unanswered, .replied, .cancelled: nil
        }
    }
}
