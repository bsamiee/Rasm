package import CoreGraphics
package import Foundation
import Security

// --- [TYPES] ---------------------------------------------------------------------------

package protocol StatusCode {
    var name: String { get }
}

extension StatusCode {
    package static func constant(of status: OSStatus) -> String {
        let stated: Any? = NSError.userInfoValueProvider(forDomain: NSOSStatusErrorDomain)?(NSError(domain: NSOSStatusErrorDomain, code: Int(status)), NSDebugDescriptionErrorKey)
        return (stated as? String)?.split(separator: ":", maxSplits: 1).first.map { constant in constant.trimmingCharacters(in: .whitespaces) } ?? String(status)
    }
}

extension CGError: StatusCode {
    package var name: String {
        switch self {
            case .success: "kCGErrorSuccess"
            case .failure: "kCGErrorFailure"
            case .illegalArgument: "kCGErrorIllegalArgument"
            case .invalidConnection: "kCGErrorInvalidConnection"
            case .invalidContext: "kCGErrorInvalidContext"
            case .cannotComplete: "kCGErrorCannotComplete"
            case .notImplemented: "kCGErrorNotImplemented"
            case .rangeCheck: "kCGErrorRangeCheck"
            case .typeCheck: "kCGErrorTypeCheck"
            case .invalidOperation: "kCGErrorInvalidOperation"
            case .noneAvailable: "kCGErrorNoneAvailable"
            @unknown default: String(rawValue)
        }
    }

    package var error: NSError {
        NSError(domain: String(reflecting: Self.self), code: Int(rawValue), userInfo: [NSLocalizedDescriptionKey: name])
    }
}

// --- [MODELS] --------------------------------------------------------------------------

package struct SecurityStatus: Equatable, Sendable, StatusCode {
    private let code: OSStatus
    package let name: String

    package init(_ code: OSStatus) {
        (self.code, name) = (code, SecCopyErrorMessageString(code, nil) as String? ?? Self.constant(of: code))
    }

    package var error: NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: name])
    }
}
