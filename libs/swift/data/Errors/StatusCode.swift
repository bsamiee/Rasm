public import Darwin
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol StatusCode {
    var name: String { get }
}

extension StatusCode where Self: LocalizedError {
    public var errorDescription: String? { name }
}

extension StatusCode where Self: CustomNSError {
    public var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: name] }
}

// --- [ERRORS] --------------------------------------------------------------------------

public struct MachStatus: Error, Equatable, Sendable, StatusCode, CustomNSError, LocalizedError {
    public let code: kern_return_t

    public init(_ code: kern_return_t) {
        self.code = code
    }

    public static var errorDomain: String { NSMachErrorDomain }

    public var errorCode: Int { Int(code) }

    public var name: String {
        unsafe mach_error_string(code).map { message in unsafe String(cString: message) } ?? String(code)
    }
}
