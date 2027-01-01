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

extension Dictionary where Key == String, Value == Any {
    func securityAttribute<Attribute>(_ key: CFString) throws(ApplicationError) -> Attribute? {
        try self[key as String].map { value throws(ApplicationError) in try ApplicationError.require(value as? Attribute, or: .invalidData) }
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

func codeValidity(_ validity: (result: OSStatus, error: CFError?), mismatch: OSStatus) throws(ApplicationError) -> Bool {
    switch validity {
    case (errSecSuccess, _): true
    case (mismatch, _): false
    case (let status, let error): throw .init(security: status, error: error)
    }
}

@safe func copy<Value>(_ call: (UnsafeMutablePointer<Value?>) -> OSStatus) throws(ApplicationError) -> Value {
    let (status, value) = copied(call)
    try ApplicationError.require(status == errSecSuccess, .init(security: status))
    return try ApplicationError.require(value, or: .absent)
}

@safe func obtain<Value>(_ call: (UnsafeMutablePointer<Unmanaged<CFError>?>) -> Value?) throws(ApplicationError) -> Value? {
    switch reported(call) {
    case (nil, let failure?): throw .init(security: failure)
    case (let value, _): value
    }
}
