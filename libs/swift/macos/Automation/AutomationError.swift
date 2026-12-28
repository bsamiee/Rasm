public import AccessibilityControl
internal import ApplicationServices.HIServices
public import Applications
public import CasePaths
public import Concurrency
internal import CoreGraphics
public import Desktop
public import Encoding
public import Files
public import Foundation
public import Keyboard
internal import MemberwiseInit
public import Privacy
public import Processes
public import Rendering
public import Search
public import System
public import UniformTypeIdentifiers
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct NearestContainer: Codable, CustomStringConvertible, Hashable, Sendable {
    public let kind: Container.Kind
    public var title: String? = nil

    public var description: String { title ?? kind.rawValue }
}

@CasePathable @DomainError public enum AutomationError: AggregateError, CancellableError, ClassifyingError, Equatable {
    case privacy(PrivacyError)
    case alreadyRunning
    case outsideClaim
    case unanswered
    case unansweredMayHaveRun
    case unresponsive(stall: Duration)
    case circuitOpen(retryAfter: Duration)
    case notOpen(nearest: NearestContainer?)
    case disabled
    case secureField
    case readBack(AttributeScalar?)
    case noChangeSeen
    case refused
    case undelivered(routes: [ActionStep.StepOutcome.Attempt])
    case frontKept(String?)
    case covered(by: String?)
    case closedToCapture
    case invalidValue(AttributeScalar)
    case invalidStep(field: ActionStep.Field, rules: [ActionStep.Rule])
    case pastReplyDeadline(Duration)
    case frontListHeld(entries: Int)
    case outsideWindow
    case startsWindowDrag
    case dropRefused
    case hardwareButtonHeld
    case foregroundRequired
    case absent
    case noBackingStore
    case spansDisplays
    case outsideDisplays
    case noEncoder(URL, supportedTypes: [UTType])
    case notOnConsole
    case screenLocked
    case displayAsleep
    case accessibility(AccessibilityStatus)
    case accessibilityResponse(AccessibilityError)
    case windowServer(GraphicsStatus)
    case event(ApplicationError)
    case process(ProcessError)
    case rendering(RenderingError)
    case aggregate([Self])
    case decoding(DecodingError)
    case encoding(EncodingError)
    case coding(CodingError)
    case file(FileError)
    case system(Errno)
    case foundation(NSError)
    case cancelled
    case unmatched(SearchError)

    public var recoverySuggestion: String? {
        switch self {
        case .noBackingStore: "Bring the window onto an active display or Space before capturing it."
        case .notOpen: "Read the nearest open container or application again. Resolve the current window or control before acting."
        case .unanswered: "Narrow the read to the affected window or control and check whether the application is responding."
        case .unansweredMayHaveRun, .noChangeSeen: "The input may have taken effect. Read the affected value or window before repeating the action."
        case .outsideWindow: "Aim at a point inside a window the target draws, or press the element by reference."
        case .startsWindowDrag:
            "The point lies on a title bar, toolbar background, or window edge, where a press starts the window server's own drag; move or size the window by pressing it with to [[x, y], [width, height]], or press a control by reference."
        case .dropRefused: "The place under the pointer does not take what was dragged. Drop on a control that takes it, or copy it and paste it there."
        case .hardwareButtonHeld: "A pointer button is held on the hardware, and a press posted now would join that drag; repeat the step once the button is released."
        case .foregroundRequired:
            "The step needs the application in front, as a menu bar opens for the front application alone; repeat it observing the foreground, which brings the application forward and puts the earlier one back."
        case .frontKept(let owner):
            owner.map { name in "Close or answer the window the step opened, then bring \(name) back in front, as its window hides once the target leaves the front." }
                ?? "Close or answer the window the step opened before bringing another application in front, as its window hides once the target leaves the front."
        case .unresponsive: "The application has taken no input for that long. Wait until it does, or quit it."
        case .circuitOpen: "The application left several calls in a row unanswered, so each further one is refused until that time has passed. Wait that long before the next call."
        case .alreadyRunning: "Attach to the running instance or request a new instance when launching."
        case .notOnConsole: "Switch the macOS session back to the active console."
        case .screenLocked: "Unlock the macOS screen before running desktop automation."
        case .displayAsleep: "Wake the display before running desktop automation."
        case .closedToCapture: "Allow screen recording for the window or choose an eligible capture source."
        case .spansDisplays: "Move the window onto a single display or capture a single-display region."
        default: underlyingRecoverySuggestion
        }
    }

    public var underlyingErrors: [any Error] {
        switch self {
        case .undelivered(let routes): routes.map(\.failure)
        default: reason.underlyingErrors
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.reason == rhs.reason }

    public init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let value as PrivacyError: .privacy(value)
            case let value as AccessibilityError: Self(value)
            case let value as AccessibilityStatus: .accessibility(value)
            case let value as ApplicationError: Self(value)
            case let value as WindowServerError: Self(value)
            case let value as DesktopError: Self(value)
            case let value as RenderingError: Self(value)
            case let value as KeyboardError: Self(value)
            case let value as ProcessError: .process(value)
            case let value as FileError: .file(value)
            case let value as SearchError: .unmatched(value)
            case let value as CodingError: .coding(value)
            case let value as DecodingError: .decoding(value)
            case let value as EncodingError: .encoding(value)
            case let value as Errno: .system(value)
            default: .foundation(error as NSError)
            }
    }
}

extension AutomationError {
    var isUnanswered: Bool { accessibilityFailure?.isUnanswered == true }

    public init(_ error: PrivacyError) { self = .privacy(error) }

    public init(_ error: AccessibilityError) {
        self =
            switch error.cause {
            case .at(_, _, let cause): Self(cause)
            case .privacy(let cause): .privacy(cause)
            case .accessibility(let status): .accessibility(status)
            case .system(let code): .system(code)
            case .foundation(let cause): .foundation(cause)
            case .absent: .absent
            case .missing, .null, .malformed, .incomplete, .unsupported: .accessibilityResponse(error)
            case .invalidValue(let value): .invalidValue(value)
            case .unanswered: .unanswered
            case .unansweredMayHaveRun: .unansweredMayHaveRun
            case .notOpen: .notOpen(nearest: nil)
            case .noSuchProcess: .system(.noSuchProcess)
            case .unresponsive(let stall): .unresponsive(stall: stall)
            case .circuitOpen(let delay): .circuitOpen(retryAfter: delay)
            case .cancelled: .cancelled
            }
    }

    var accessibilityFailure: AccessibilityError? {
        switch self {
        case .accessibility(let status): AccessibilityError.accessibility(status)
        case .accessibilityResponse(let error): error
        case .unanswered: .unanswered
        case .unansweredMayHaveRun: .unansweredMayHaveRun
        case .unresponsive(let stall): .unresponsive(stall: stall)
        case .circuitOpen(let wait): .circuitOpen(retryAfter: wait)
        case .cancelled: .cancelled
        case .aggregate(let errors): errors.lazy.compactMap(\.accessibilityFailure).first(where: \.isUnanswered)
        case .undelivered(let routes): routes.lazy.compactMap(\.failure.accessibilityFailure).first(where: \.isUnanswered)
        default: nil
        }
    }

    init(_ error: ApplicationError) {
        self =
            switch error {
            case .absent, .noExecutable: .absent
            case .alreadyRunning, .multipleInstancesProhibited: .alreadyRunning
            case .notRunning: .system(.noSuchProcess)
            case .refused: .refused
            case .cancelled: .cancelled
            case .unmatched(let miss): .unmatched(miss)
            case .system(let code): .system(code)
            case .foundation(let cause): .foundation(cause)
            case .file(let failure): .file(failure)
            case .process(let failure): .process(failure)
            case .aggregate(let errors): .aggregate(errors.map { error in Self(error) })
            case .launchTimedOut, .unsupportedOpenParameters, .undeclared, .invalidDefinition, .encodingFailed, .activating, .deadlineExpired, .invalidReply, .osa, .notPermitted, .undelivered,
                .unanswered, .replied:
                .event(error)
            case .itemNotFound, .duplicateItem, .authenticationFailed, .userCanceled, .interactionNotAllowed, .invalidData, .security, .constraint: .foundation(error as NSError)
            }
    }

    public init(_ error: WindowServerError) {
        self =
            switch error {
            case .privacy(let cause): .privacy(cause)
            case .accessibility(let status): .accessibility(status)
            case .accessibilityResponse(let failure): Self(failure)
            case .windowServer(let status): .windowServer(status)
            case .system(let code): .system(code)
            case .foundation(let cause): .foundation(cause)
            case .rendering(let cause): Self(cause)
            case .absent: .absent
            case .invalidValue(let value): .invalidValue(value)
            case .unanswered: .unanswered
            case .unresponsive(let stall): .unresponsive(stall: stall)
            case .circuitOpen(let wait): .circuitOpen(retryAfter: wait)
            case .unansweredMayHaveRun: .unansweredMayHaveRun
            case .notOpen: .notOpen(nearest: nil)
            case .refused: .refused
            case .readBack(let value): .readBack(value)
            case .aggregate(let errors), .recoveryPending(let errors): .aggregate(errors.map { error in Self(error) })
            case .noSuchProcess: .system(.noSuchProcess)
            case .noBackingStore: .noBackingStore
            case .cancelled: .cancelled
            }
    }

    init(_ error: DesktopError) {
        self =
            switch error {
            case .graphics(_, let status): .windowServer(status)
            case .size, .unsupported: .foundation(error as NSError)
            }
    }

    public init(_ error: RenderingError) {
        self =
            switch error {
            case .cancelled: .cancelled
            default: .rendering(error)
            }
    }

    public init(_ error: KeyboardError) {
        self =
            switch error {
            case .unmapped, .keyboards, .keyboard: .absent
            case .inputSource, .symbolicHotKeys, .eventHandler, .hotKeyRegistration, .sharingConflict, .mappingConflict, .malformedMapping, .mappingRefused: .foundation(error as NSError)
            }
    }

    init(_ code: CGError) { self.init(WindowServerError(code)) }

    init(_ error: AXError, process: pid_t?, call: AccessibilityCall = .read) { self.init(AccessibilityError(error, process: process, call: call)) }

    init(_ error: AXError, process: ProcessInstance, call: AccessibilityCall = .read) {
        let failure = AccessibilityError(error, process: process.pid, call: call)
        self =
            switch failure {
            case .unanswered where process.hasExited, .notOpen where process.hasExited: .system(.noSuchProcess)
            default: Self(failure)
            }
    }
}
