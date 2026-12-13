package import CasePaths
package import Encoding
package import Foundation
package import LightweightCodeRequirements
package import Processes
internal import Security
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage(OSStatus.self, domain: NSOSStatusErrorDomain) package struct SecurityStatus: StatusCode { package var name: String { (SecCopyErrorMessageString(code, nil) as String?) ?? String(code) } }

@ErrorStorage package struct TrustError: ClassifyingError {
    @CasePathable @ErrorReason package enum Reason {
        case absent
        case itemNotFound
        case duplicateItem
        case authenticationFailed
        case userCanceled
        case interactionNotAllowed
        case invalidData
        case security(SecurityStatus, NSError?)
        case constraint(ConstraintError)
        case process(ProcessError)
        case system(Errno)
        case foundation(NSError)
    }

    private var native: NSError?

    package var underlyingErrors: [any Error] { native.map { [$0] } ?? reason.underlyingErrors }

    package init(subject: String, classifying error: any Error) {
        let failure = error as NSError
        switch (failure.domain, Int32(exactly: failure.code)) {
        case (NSPOSIXErrorDomain, let code?):
            self.init(subject: subject, reason: .system(Errno(rawValue: code)))
            native = failure.userInfo.isEmpty ? nil : failure
        case (NSOSStatusErrorDomain, let status?): self.init(subject: subject, status: status, error: failure)
        default:
            let reason: Reason =
                switch error {
                case let value as ConstraintError: .constraint(value)
                case let value as ProcessError: .process(value)
                case let value as Errno: .system(value)
                default: .foundation(failure)
                }
            self.init(subject: subject, reason: reason)
        }
    }
}

extension TrustError {
    init(subject: String, status: OSStatus, error: (any Error)? = nil) {
        let reason: TrustError.Reason =
            switch status {
            case errSecItemNotFound: .itemNotFound
            case errSecDuplicateItem: .duplicateItem
            case errSecAuthFailed: .authenticationFailed
            case errSecUserCanceled: .userCanceled
            case errSecInteractionNotAllowed: .interactionNotAllowed
            default: .security(SecurityStatus(status), error.map { failure in failure as NSError })
            }
        self.init(subject: subject, reason: reason)
        native = reason.is(\.security) ? nil : error.map { failure in failure as NSError }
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

@safe func copy<Value>(_ subject: String, _ call: (UnsafeMutablePointer<Value?>) -> OSStatus) throws(TrustError) -> Value {
    switch copied(call) {
    case (errSecSuccess, let value?): value
    case (errSecSuccess, nil): throw .init(subject: subject, reason: .absent)
    case let (status, _): throw .init(subject: subject, status: status)
    }
}

@safe func obtain<Value>(_ subject: String, _ call: (UnsafeMutablePointer<Unmanaged<CFError>?>) -> Value?) throws(TrustError) -> Value? {
    switch reported(call) {
    case (nil, let failure?): throw .init(subject: subject, failure)
    case (let value, _): value
    }
}
