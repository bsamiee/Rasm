package import CasePaths
package import Encoding
package import Foundation
package import LightweightCodeRequirements
package import Processes
internal import Security
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct SecurityStatus: StatusCode {
    package let code: OSStatus

    package init(_ code: OSStatus) { self.code = code }

    package static var errorDomain: String { NSOSStatusErrorDomain }

    package var name: String { (SecCopyErrorMessageString(code, nil) as String?) ?? String(code) }
}

@CasePathable @ErrorReason package enum TrustReason: ClassifyingReason {
    case absent
    case itemNotFound
    case duplicateItem
    case authenticationFailed
    case userCanceled
    case interactionNotAllowed
    case invalidData
    case security(SecurityStatus, NSError?)
    case constraint(ConstraintError)
    case process(DomainError<ProcessReason>)
    case system(Errno)
    case foundation(NSError)

    package init(classifying error: any Error) {
        self = switch error {
        case let value as ConstraintError: .constraint(value)
        case let value as DomainError<ProcessReason>: .process(value)
        case let value as Errno: .system(value)
        default: .foundation(error as NSError)
        }
    }

    package static func lifting(_ error: any Error, subject: String) -> DomainError<Self>? {
        let failure = error as NSError
        return switch failure.domain {
        case NSPOSIXErrorDomain: DomainError(subject: subject, reason: .system(Errno(rawValue: Int32(truncatingIfNeeded: failure.code))))
        case NSOSStatusErrorDomain: DomainError(subject: subject, status: OSStatus(truncatingIfNeeded: failure.code), error: failure)
        default: nil
        }
    }
}

extension DomainError where Reason == TrustReason {
    init(subject: String, status: OSStatus, error: (any Error)? = nil) {
        let reason: TrustReason =
            switch status {
            case errSecItemNotFound: .itemNotFound
            case errSecDuplicateItem: .duplicateItem
            case errSecAuthFailed: .authenticationFailed
            case errSecUserCanceled: .userCanceled
            case errSecInteractionNotAllowed: .interactionNotAllowed
            default: .security(SecurityStatus(status), error.map { failure in failure as NSError })
            }
        self.init(subject: subject, reason: reason)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@safe func copied<Result, Value>(_ call: (UnsafeMutablePointer<Value?>) -> Result) -> (result: Result, value: Value?) {
    var value: Value?
    let result = unsafe call(&value)
    return (result, value)
}

@safe func reported<Value>(_ call: (UnsafeMutablePointer<Unmanaged<CFError>?>) -> Value) -> (result: Value, error: CFError?) {
    let (value, error) = copied(call)
    return (value, unsafe error?.takeRetainedValue())
}

@safe func copy<Value>(_ subject: String, _ call: (UnsafeMutablePointer<Value?>) -> OSStatus) throws(DomainError<TrustReason>) -> Value {
    switch copied(call) {
    case (errSecSuccess, let value?): value
    case (errSecSuccess, nil): throw .init(subject: subject, reason: .absent)
    case let (status, _): throw .init(subject: subject, status: status)
    }
}

@safe func obtain<Value>(_ subject: String, _ call: (UnsafeMutablePointer<Unmanaged<CFError>?>) -> Value?) throws(DomainError<TrustReason>) -> Value? {
    switch reported(call) {
    case (nil, let failure?): throw .init(subject: subject, failure)
    case (let value, _): value
    }
}
