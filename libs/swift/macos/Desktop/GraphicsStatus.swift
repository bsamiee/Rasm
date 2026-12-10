public import CoreGraphics
public import Errors
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct GraphicsStatus: Error, Equatable, Hashable, Sendable, StatusCode, CustomNSError, LocalizedError {
    public let code: CGError

    public init(_ code: CGError) {
        self.code = code
    }

    public static var errorDomain: String { String(reflecting: CGError.self) }

    public var errorCode: Int { Int(code.rawValue) }

    public var name: String {
        switch code {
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
            @unknown default: String(code.rawValue)
        }
    }

    public var errorDescription: String? { name }
}
