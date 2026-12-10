public import Darwin
public import Errors
public import Foundation
internal import Security

// --- [ERRORS] --------------------------------------------------------------------------

public struct SecurityStatus: Error, Equatable, Hashable, Sendable, StatusCode, CustomNSError, LocalizedError {
    public let code: OSStatus

    public init(_ code: OSStatus) {
        self.code = code
    }

    public static var errorDomain: String { NSOSStatusErrorDomain }

    public var errorCode: Int { Int(code) }

    public var name: String {
        (SecCopyErrorMessageString(code, nil) as String?) ?? String(code)
    }

    public var errorDescription: String? { name }
}
