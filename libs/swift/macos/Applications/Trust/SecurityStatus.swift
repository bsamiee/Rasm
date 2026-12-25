public import Encoding
public import Foundation
internal import MemberwiseInit
internal import Security

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SecurityStatus: StatusCode {
    public static let errorDomain = NSOSStatusErrorDomain

    @Init(label: "_") public let code: OSStatus

    public var name: String { (SecCopyErrorMessageString(code, nil) as String?) ?? String(code) }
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

@safe func copy<Value>(_ call: (UnsafeMutablePointer<Value?>) -> OSStatus) throws(ApplicationError) -> Value {
    switch copied(call) {
    case (errSecSuccess, let value?): value
    case (errSecSuccess, nil): throw .absent
    case (let status, _): throw .init(security: status)
    }
}

@safe func obtain<Value>(_ call: (UnsafeMutablePointer<Unmanaged<CFError>?>) -> Value?) throws(ApplicationError) -> Value? {
    switch reported(call) {
    case (nil, let failure?): throw .init(security: failure)
    case (let value, _): value
    }
}
