package import Carbon.OpenScripting
package import CasePaths
import CoreServices.AE
package import Errors
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct AppleEventError: ModuleError, Equatable {
    package struct Status: Error, Equatable, Hashable, Sendable, StatusCode, CustomNSError, LocalizedError {
        package let code: OSStatus

        package init(_ code: OSStatus) { self.code = code }

        package static var errorDomain: String { NSOSStatusErrorDomain }

        package var errorCode: Int { Int(code) }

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

    @CasePathable
    @ErrorReason
    package enum Reason {
        case undeclared
        case osa(Status)
        case foundation(NSError)
        case unmatched(SearchError)
        case encodingFailed
        case activating
        case notPermitted(Status, settings: URL)
        case undelivered(Status)
        case unanswered(Status)
        case replied(Status, message: String?, offending: String?)
        case cancelled
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package var recoverySuggestion: String? {
        switch reason {
            case .notPermitted(_, let settings):
                "Allow Automation access for \(subject) in System Settings (\(settings.absoluteString))."
            case .undeclared, .osa, .foundation, .unmatched, .encodingFailed, .activating, .undelivered, .unanswered, .replied, .cancelled:
                nil
        }
    }
}
