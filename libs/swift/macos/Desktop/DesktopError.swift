public import CoreGraphics
public import Encoding
internal import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage(CGError.self, value: \.rawValue) public struct GraphicsStatus: StatusCode {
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
}

@ErrorStorage public struct DesktopError: DomainError {
    @ErrorReason public enum Reason {
        case graphics(GraphicsStatus)
        case size(expected: Int, read: Int)
    }
}
