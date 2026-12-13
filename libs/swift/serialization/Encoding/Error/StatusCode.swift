public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol StatusCode: CustomNSError, Hashable, LocalizedError, Sendable {
    associatedtype Code: Hashable, Sendable

    var code: Code { get }
    var name: String { get }

    init(_ code: Code)
}

@attached(member, names: named(code), named(init), named(errorDomain), named(errorCode), named(errorDescription), named(errorUserInfo)) @attached(extension, conformances: StatusCode)
public macro DomainError<Code: FixedWidthInteger>(_ type: Code.Type, domain: String) = #externalMacro(module: "EncodingMacros", type: "DomainErrorMacro") where Code.Magnitude == UInt32

@attached(member, names: named(code), named(init), named(errorDomain), named(errorCode), named(errorDescription), named(errorUserInfo)) @attached(extension, conformances: StatusCode)
public macro DomainError<Code, Value: FixedWidthInteger>(_ type: Code.Type, value: KeyPath<Code, Value>, domain: String = String(reflecting: Code.self)) =
    #externalMacro(module: "EncodingMacros", type: "DomainErrorMacro") where Value.Magnitude == UInt32

@attached(member, names: named(code), named(init), named(errorDomain), named(errorCode), named(errorDescription), named(errorUserInfo)) public macro ErrorStorage<Code: FixedWidthInteger>(
    _ type: Code.Type, domain: String
) = #externalMacro(module: "EncodingMacros", type: "ErrorStorageMacro") where Code.Magnitude == UInt32

@attached(member, names: named(code), named(init), named(errorDomain), named(errorCode), named(errorDescription), named(errorUserInfo)) public macro ErrorStorage<Code, Value: FixedWidthInteger>(
    _ type: Code.Type, value: KeyPath<Code, Value>, domain: String = String(reflecting: Code.self)
) = #externalMacro(module: "EncodingMacros", type: "ErrorStorageMacro") where Value.Magnitude == UInt32
