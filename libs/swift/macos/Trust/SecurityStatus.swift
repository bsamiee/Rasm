public import Darwin
public import Errors
internal import Foundation
internal import Security

// --- [ERRORS] --------------------------------------------------------------------------

public struct SecurityStatus: StatusCode {
    public let code: OSStatus

    public init(_ code: OSStatus) { self.code = code }

    public static var errorDomain: String { NSOSStatusErrorDomain }

    public var name: String { (SecCopyErrorMessageString(code, nil) as String?) ?? String(code) }
}
