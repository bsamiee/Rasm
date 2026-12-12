public import CasePaths
public import CoreServices.AE
public import Encoding
public import Foundation
public import Search

// --- [ERRORS] --------------------------------------------------------------------------

public struct AppleEventStatus: StatusCode {
    public let code: OSStatus

    public init(_ code: OSStatus) { self.code = code }

    public static var errorDomain: String { NSOSStatusErrorDomain }

    public var name: String {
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

@CasePathable @ErrorReason public enum AppleEventReason: ClassifyingReason {
    case undeclared
    case invalidDefinition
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

    public init(classifying error: any Error) {
        self = switch error {
        case is CancellationError: .cancelled
        case let value as SearchError: .unmatched(value)
        default: .foundation(error as NSError)
        }
    }

    static let automationSettings =
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation") ?? URL(filePath: "/System/Applications/System Settings.app")

    public func recoverySuggestion(for subject: String) -> String? {
        switch self {
        case .notPermitted(_, let settings): "Allow Automation access for \(subject) in System Settings (\(settings.absoluteString))."
        case .undeclared, .invalidDefinition, .osa, .foundation, .unmatched, .encodingFailed, .activating, .undelivered, .unanswered, .replied, .cancelled: nil
        }
    }
}
