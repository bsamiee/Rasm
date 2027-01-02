public import CasePaths
public import Concurrency
public import CoreGraphics
public import Encoding
public import Host
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GraphicsStatus: StatusCode {
    public static let errorDomain = "CGError"

    @Init(label: "_") public let code: CGError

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

@CasePathable @DomainError public enum DesktopError: CancellableError, Hashable {
    public enum Call: String, Equatable, Sendable {
        case activeDisplays = "CGGetActiveDisplayList"
        case onlineDisplays = "CGGetOnlineDisplayList"
        case displaysAtPoint = "CGGetDisplaysWithPoint"
        case displaysInRect = "CGGetDisplaysWithRect"
        case displayModes = "CGDisplayCopyAllDisplayModes"
        case reconfigurationCallback = "CGDisplayRegisterReconfigurationCallback"
        case beginConfiguration = "CGBeginDisplayConfiguration"
        case configureFade = "CGConfigureDisplayFadeEffect"
        case configureMode = "CGConfigureDisplayWithDisplayMode"
        case configureOrigin = "CGConfigureDisplayOrigin"
        case configureStereo = "CGConfigureDisplayStereoOperation"
        case acquireFade = "CGAcquireDisplayFadeReservation"
        case displayFade = "CGDisplayFade"
        case releaseFade = "CGReleaseDisplayFadeReservation"
        case configureMirror = "CGConfigureDisplayMirrorOfDisplay"
        case completeConfiguration = "CGCompleteDisplayConfiguration"
    }

    case graphics(Call, GraphicsStatus)
    case size(Call, expected: Int, read: Int)
    case invalidDisplay(Display.ID)
    case unsupported(Display.Mode, on: Display.ID)
    indirect case cancellationFailed(DesktopError, GraphicsStatus)
    case notOnConsole
    case screenLocked
    case displayAsleep
    case host(HostError)
    case cancelled
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGError { func checked(_ call: DesktopError.Call) throws(DesktopError) { try DesktopError.require(self == .success, .graphics(call, GraphicsStatus(self))) } }
