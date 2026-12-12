public import CoreGraphics
public import Encoding

// --- [ERRORS] --------------------------------------------------------------------------

public struct GraphicsStatus: StatusCode {
    public let code: CGError

    public init(_ code: CGError) { self.code = code }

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

@ErrorReason public enum DesktopReason {
    case graphics(GraphicsStatus)
    case size(expected: Int, read: Int)
}
