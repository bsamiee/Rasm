public import CasePaths
public import Concurrency
public import Encoding
public import Foundation
public import LightweightCodeRequirements
internal import LocalAuthentication
internal import MemberwiseInit
public import Processes
internal import Security
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SecurityStatus: StatusCode {
    public static let errorDomain = NSOSStatusErrorDomain

    @Init(label: "_") public let code: OSStatus

    public var name: String { (SecCopyErrorMessageString(code, nil) as String?) ?? String(code) }
}

@CasePathable @DomainError @dynamicMemberLookup public enum SecurityError: CancellableError, ClassifyingError, Equatable {
    case cancelled
    case itemNotFound
    case duplicateItem
    case authenticationFailed
    case userCanceled
    case interactionNotAllowed
    case invalidData
    case status(SecurityStatus, NSError?)
    case constraint(ConstraintError)
    case process(ProcessError)
    case system(Errno)
    case foundation(NSError)

    public init(classifying error: any Error) {
        self =
            switch error {
            case _ where error.isCancellation: .cancelled
            case let code as Errno: .system(code)
            case ProcessError.system(let code): .system(code)
            case let failure as ProcessError: .process(failure)
            case let failure as ConstraintError: .constraint(failure)
            case let status as SecurityStatus: Self(status.code)
            case LAError.authenticationFailed: .authenticationFailed
            case LAError.userCancel: .userCanceled
            case LAError.notInteractive: .interactionNotAllowed
            default: (error as NSError).classified(system: Self.system, status: { Self($0, cause: $1) }, other: Self.foundation)
            }
    }

    private static let failures: [OSStatus: Self] = [
        errSecItemNotFound: .itemNotFound, errSecDuplicateItem: .duplicateItem, errSecAuthFailed: .authenticationFailed, errSecUserCanceled: .userCanceled,
        errSecInteractionNotAllowed: .interactionNotAllowed, errSecCSNoSuchCode: .system(.noSuchProcess)
    ]

    init(_ status: OSStatus, cause: (any Error)? = nil) {
        let failure = Self.failures[status]
        self =
            switch (failure, status) {
            case (let known?, _): known
            case (nil, errSecErrnoBase...errSecErrnoLimit): .system(Errno(rawValue: status - errSecErrnoBase))
            case (nil, _): .status(SecurityStatus(status), cause.map { $0 as NSError })
            }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.reason == rhs.reason }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSError {
    func classified<Failure: Error>(system: (Errno) -> Failure, status: (OSStatus, NSError) -> Failure, other: (NSError) -> Failure) -> Failure {
        switch (domain, OSStatus(exactly: code)) {
        case (NSPOSIXErrorDomain, let code?): system(Errno(rawValue: code))
        case (NSOSStatusErrorDomain, let code?): status(code, self)
        default: other(self)
        }
    }
}

extension Dictionary where Key == String, Value == Any {
    func securityAttribute<Attribute>(_ key: CFString) throws(SecurityError) -> Attribute? {
        try self[key as String].map { value throws(SecurityError) in try SecurityError.require(decodedProperty(value, as: Attribute.self, allowingFloatingPointIntegers: false), or: .invalidData) }
    }
}

@safe func copied<Result, Value>(_ call: (UnsafeMutablePointer<Value?>) -> Result) -> (result: Result, value: Value?) {
    var value: Value?
    let result = unsafe call(&value)
    return (result, value)
}

@safe func reported<Value>(_ call: (UnsafeMutablePointer<Unmanaged<CFError>?>) -> Value) -> (result: Value, error: CFError?) {
    let (value, error) = copied(call)
    return (value, unsafe error?.takeRetainedValue())
}

@safe func copy<Value>(_ call: (UnsafeMutablePointer<Value?>) -> OSStatus) throws(SecurityError) -> Value {
    let (status, value) = copied(call)
    try SecurityError.require(status == errSecSuccess, SecurityError(status))
    return try SecurityError.require(value, or: .invalidData)
}

@safe func obtain<Value>(_ call: (UnsafeMutablePointer<Unmanaged<CFError>?>) -> Value?) throws(SecurityError) -> Value? {
    switch reported(call) {
    case (nil, let failure?): throw SecurityError(failure)
    case (let value, _): value
    }
}
