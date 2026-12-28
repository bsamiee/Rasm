public import CasePaths
public import Concurrency
internal import CoreServices.AE
public import Encoding
public import Files
public import Foundation
public import LightweightCodeRequirements
internal import Privacy
public import Processes
public import Search
internal import Security
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum ApplicationError: AggregateError, CancellableError, ClassifyingError, Equatable {
    case absent
    case alreadyRunning
    case multipleInstancesProhibited(running: ProcessInstance)
    case launchTimedOut
    case notRunning
    case refused
    case unsupportedOpenParameters
    case noExecutable
    case cancelled
    case undeclared
    case invalidDefinition
    case encodingFailed
    case activating
    case deadlineExpired
    case invalidReply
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
    case aggregate([Self])

    public var recoverySuggestion: String? {
        switch self {
        case .notPermitted: "Let this app control the target application in System Settings, under \(String(localized: Permission.appleEvents.title))."
        default: underlyingRecoverySuggestion
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.reason == rhs.reason }

    public init(classifying error: any Error) {
        let native = error as NSError
        self =
            switch (error, native.domain, Int32(exactly: native.code)) {
            case (is CancellationError, _, _): .cancelled
            case (let value as SearchError, _, _): .unmatched(value)
            case (let value as FileError, _, _): .file(value)
            case (let value as ProcessError, _, _): .process(value)
            case (let value as ConstraintError, _, _): .constraint(value)
            case (_, NSOSStatusErrorDomain, let code?): Self(AppleEventStatus(code, cause: native.userInfo.isEmpty ? nil : native))
            case (_, NSPOSIXErrorDomain, let code?): .system(Errno(rawValue: code))
            default: .foundation(native)
            }
    }

    private init(_ status: AppleEventStatus) {
        self =
            switch status.code {
            case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent): .notPermitted(status)
            case OSStatus(procNotFound), OSStatus(errAETargetAddressNotPermitted): .undelivered(status)
            case OSStatus(errAEWaitCanceled), OSStatus(errAETimeout), OSStatus(connectionInvalid): .unanswered(status)
            default: .osa(status)
            }
    }

    init(security error: any Error) {
        let native = error as NSError
        self =
            switch (native.domain, Int32(exactly: native.code)) {
            case (NSOSStatusErrorDomain, let status?): Self(security: status, error: native)
            default: Self(error)
            }
    }

    init(security status: OSStatus, error: (any Error)? = nil) {
        self =
            switch status {
            case errSecItemNotFound: .itemNotFound
            case errSecDuplicateItem: .duplicateItem
            case errSecAuthFailed: .authenticationFailed
            case errSecUserCanceled: .userCanceled
            case errSecInteractionNotAllowed: .interactionNotAllowed
            default: .security(SecurityStatus(status), error.map { failure in failure as NSError })
            }
    }
}
