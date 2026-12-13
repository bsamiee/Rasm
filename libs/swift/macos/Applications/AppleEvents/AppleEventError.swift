public import CasePaths
public import CoreServices.AE
public import Encoding
public import Foundation
public import Search

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage(OSStatus.self, domain: NSOSStatusErrorDomain) public struct AppleEventStatus: StatusCode {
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

@ErrorStorage public struct AppleEventError: ClassifyingError {
    @CasePathable @ErrorReason public enum Reason {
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

        static let automationSettings =
            URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation") ?? URL(filePath: "/System/Applications/System Settings.app")

        public func recoverySuggestion(for subject: String) -> String? {
            switch self {
            case .notPermitted(_, let settings): "Allow Automation access for \(subject) in System Settings (\(settings.absoluteString))."
            case .undeclared, .invalidDefinition, .osa, .foundation, .unmatched, .encodingFailed, .activating, .undelivered, .unanswered, .replied, .cancelled: nil
            }
        }
    }

    private var native: NSError?

    public var underlyingErrors: [any Error] { native.map { [$0] } ?? reason.underlyingErrors }

    public init(subject: String, classifying error: any Error) {
        let native = error as NSError
        switch (native.domain, OSStatus(exactly: native.code)) {
        case (NSOSStatusErrorDomain, let code?):
            let status = AppleEventStatus(code)
            let reason: Reason =
                switch code {
                case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent): .notPermitted(status, settings: Reason.automationSettings)
                case OSStatus(procNotFound), OSStatus(errAETargetAddressNotPermitted): .undelivered(status)
                case OSStatus(errAEWaitCanceled), OSStatus(errAETimeout), OSStatus(connectionInvalid): .unanswered(status)
                default: .osa(status)
                }
            self.init(subject: subject, reason: reason)
            self.native = native.userInfo.isEmpty ? nil : native
        default:
            let reason: Reason =
                switch error {
                case is CancellationError: .cancelled
                case let value as SearchError: .unmatched(value)
                default: .foundation(native)
                }
            self.init(subject: subject, reason: reason)
        }
    }
}
