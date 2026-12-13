public import CasePaths
internal import CoreServices.AE
public import Encoding
public import Files
public import Foundation
public import LightweightCodeRequirements
public import Processes
internal import Security
public import System
public import Search

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct ApplicationError: ClassifyingError, Equatable {
    @CasePathable @ErrorReason public enum Reason {
        case absent
        case alreadyRunning
        case notRunning
        case outsideScope
        case refused
        case noExecutable
        case cancelled
        case undeclared
        case invalidDefinition
        case encodingFailed
        case activating
        case osa(AppleEventStatus)
        case notPermitted(AppleEventStatus)
        case undelivered(AppleEventStatus)
        case unanswered(AppleEventStatus)
        case replied(AppleEventStatus, message: String?, offending: String?)
        case itemNotFound
        case duplicateItem
        case authenticationFailed
        case userCanceled
        case interactionNotAllowed
        case invalidData
        case security(SecurityStatus, NSError?)
        case constraint(ConstraintError)
        case process(ProcessError)
        case unmatched(SearchError)
        case file(FileError)
        case system(Errno)
        case foundation(NSError)

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.wireCase == rhs.wireCase }

        package static let automationSettings =
            URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation") ?? URL(filePath: "/System/Applications/System Settings.app")

        public var recoverySuggestion: String? {
            switch self {
            case .notPermitted: "Allow Automation access for the target application in System Settings (\(Self.automationSettings.absoluteString))."
            case .absent, .alreadyRunning, .notRunning, .outsideScope, .refused, .noExecutable, .cancelled, .undeclared, .invalidDefinition, .encodingFailed, .activating, .osa, .undelivered,
                .unanswered, .replied, .itemNotFound, .duplicateItem, .authenticationFailed, .userCanceled, .interactionNotAllowed, .invalidData, .security, .constraint, .process, .unmatched, .file,
                .system, .foundation:
                nil
            }
        }
    }

    private var native: NSError?

    public var underlyingErrors: [any Error] { native.map { [$0] } ?? reason.underlyingErrors }

    public static func reason(classifying error: any Error) -> Reason {
        switch error {
        case is CancellationError: .cancelled
        case let value as SearchError: .unmatched(value)
        case let value as FileError: .file(value)
        case let value as ProcessError: .process(value)
        case let value as ConstraintError: .constraint(value)
        case let value as Errno: .system(value)
        default: .foundation(error as NSError)
        }
    }

    public init(_ error: any Error) {
        let native = error as NSError
        switch (error as? Self, native.domain, Int32(exactly: native.code)) {
        case (let own?, _, _): self = own
        case (nil, NSOSStatusErrorDomain, let code?):
            let status = AppleEventStatus(code)
            let reason: Reason =
                switch code {
                case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent): .notPermitted(status)
                case OSStatus(procNotFound), OSStatus(errAETargetAddressNotPermitted): .undelivered(status)
                case OSStatus(errAEWaitCanceled), OSStatus(errAETimeout), OSStatus(connectionInvalid): .unanswered(status)
                default: .osa(status)
                }
            self.init(reason)
            self.native = native.userInfo.isEmpty ? nil : native
        case (nil, NSPOSIXErrorDomain, let code?):
            self.init(.system(Errno(rawValue: code)))
            self.native = native.userInfo.isEmpty ? nil : native
        case (nil, _, _): self.init(Self.reason(classifying: error))
        }
    }

    package init(security error: any Error) {
        let native = error as NSError
        switch (native.domain, Int32(exactly: native.code)) {
        case (NSOSStatusErrorDomain, let status?): self.init(security: status, error: native)
        default: self.init(error)
        }
    }

    package init(security status: OSStatus, error: (any Error)? = nil) {
        let reason: Reason =
            switch status {
            case errSecItemNotFound: .itemNotFound
            case errSecDuplicateItem: .duplicateItem
            case errSecAuthFailed: .authenticationFailed
            case errSecUserCanceled: .userCanceled
            case errSecInteractionNotAllowed: .interactionNotAllowed
            default: .security(SecurityStatus(status), error.map { failure in failure as NSError })
            }
        self.init(reason)
        native = reason.is(\.security) ? nil : error.map { failure in failure as NSError }
    }
}
