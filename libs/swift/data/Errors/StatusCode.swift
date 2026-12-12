public import Darwin
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol StatusCode: CustomNSError, Hashable, LocalizedError, Sendable {
    associatedtype Code: Hashable, Sendable

    var code: Code { get }
    var name: String { get }

    init(_ code: Code)
}

extension StatusCode {
    public static var errorDomain: String { String(reflecting: Code.self) }

    public var errorDescription: String? { name }

    public var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: name] }
}

extension StatusCode where Code: BinaryInteger { public var errorCode: Int { Int(code) } }

extension StatusCode where Code: RawRepresentable, Code.RawValue: BinaryInteger { public var errorCode: Int { Int(code.rawValue) } }

// --- [ERRORS] --------------------------------------------------------------------------

public struct MachStatus: StatusCode {
    public let code: kern_return_t

    public init(_ code: kern_return_t) { self.code = code }

    public static var errorDomain: String { NSMachErrorDomain }

    public var name: String { unsafe mach_error_string(code).map { message in unsafe String(cString: message) } ?? String(code) }
}
