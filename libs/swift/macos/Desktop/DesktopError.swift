public import CasePaths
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

@ErrorStorage public struct DesktopError: DomainError, Equatable {
    public enum Call: String, Equatable, Sendable {
        case activeDisplays = "CGGetActiveDisplayList"
        case onlineDisplays = "CGGetOnlineDisplayList"
        case displaysAtPoint = "CGGetDisplaysWithPoint"
        case displaysInRect = "CGGetDisplaysWithRect"
        case reconfigurationCallback = "CGDisplayRegisterReconfigurationCallback"
    }

    @CasePathable @ErrorReason public enum Reason: Equatable {
        case graphics(Call, GraphicsStatus)
        case size(Call, expected: Int, read: Int)
    }
}
