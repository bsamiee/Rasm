public import AccessibilityControl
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
    case desktop(DesktopError)
    case keyLayout(KeyboardError)
    case pasteboardWriteRefused(preparation: Int)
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

    public init(classifying error: any Error) {
        self =
            switch error {
            case let value as Self: value
            case is CancellationError, ProcessError.cancelled, FileError.cancelled: .cancelled
            case let value as PrivacyError: Self(value)
            case let value as AccessibilityError: Self(value)
            case let value as AccessibilityStatus: .accessibility(value)
            case let value as ApplicationError: Self(value)
            case is AppleEventStatus, is SecurityStatus: Self(ApplicationError(error))
            case let value as WindowServerError: Self(value)
            case let value as GraphicsStatus: .windowServer(value)
            case let value as DesktopError: Self(value)
            case let value as RenderingError: Self(value)
            case let value as KeyboardError: Self(value)
            case let value as ProcessError: .process(value)
            case let value as MachStatus: .process(.mach(value))
            case let value as FileError: .file(value)
            case let value as SearchError: .unmatched(value)
            case let value as CodingError: .coding(value)
            case let value as DecodingError: .decoding(value)
            case let value as EncodingError: .encoding(value)
            case let value as Errno: value == .canceled ? .cancelled : .system(value)
            case let value as POSIXError: Self(Errno(rawValue: value.code.rawValue))
            default: .foundation(error as NSError)
            }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .noBackingStore: "Bring the window onto an active display or Space before capturing it."
        case .notOpen: "Read the nearest open container or application again. Resolve the current window or control before acting."
        case .unanswered: "Narrow the read to the affected window or control and check whether the application is responding."
        case .unansweredMayHaveRun, .noChangeSeen: "The input may have taken effect. Read the affected value or window before repeating the action."
        case .outsideWindow: "Aim at a point inside a window the target draws, or press the element by reference."
        case .startsWindowDrag: "Press the control by reference to avoid dragging the window. To move or resize the window, set its frame directly."
        case .dropRefused: "Drop on a control that accepts this content, or copy and paste it there."
        case .hardwareButtonHeld: "Wait for the physical pointer button to be released before pressing again."
        case .foregroundRequired: "Repeat the step with foreground observation enabled so the application can open its menu bar."
        case .frontKept(let owner): "Close or answer the new window before bringing \(owner ?? "another application") back to the front. Switching applications will hide it."
        case .unresponsive(let stall): "The application has not responded for \(stall.formatted()). Wait for it to respond before sending more input."
        case .circuitOpen(let delay): "Wait \(delay.formatted()) before calling the unresponsive application again."
        case .alreadyRunning: "Attach to the running instance or request a new instance when launching."
        case .notOnConsole: "Switch the macOS session back to the active console."
        case .screenLocked: "Unlock the macOS screen before running desktop automation."
        case .pasteboardWriteRefused: "The pasteboard was cleared for this write and took none of its content. Read it before writing again."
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
}

extension AutomationError {
    public init(_ error: PrivacyError) { self = error == .cancelled ? .cancelled : .privacy(error) }

    public init(_ error: AccessibilityError) {
        self =
            switch WindowServerError(error.cause) {
            case .accessibilityResponse: .accessibilityResponse(error)
            case let failure: Self(failure)
            }
    }

    public init(_ error: WindowServerError) {
        self =
            switch error {
            case .privacy(let cause): Self(cause)
            case .accessibility(let status): .accessibility(status)
            case .accessibilityResponse(let failure): Self(failure)
            case .windowServer(let status): .windowServer(status)
            case .system(let code): Self(code)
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
            default: .keyLayout(error)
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
            case .system(let code): Self(code)
            case .foundation(let cause): .foundation(cause)
            case .file(let failure): Self(failure)
            case .process(let failure): Self(failure)
            case .aggregate(let errors): .aggregate(errors.map { error in Self(error) })
            case .launchTimedOut, .terminationTimedOut, .unsupportedOpenParameters, .undeclared, .invalidDefinition, .encodingFailed, .activating, .deadlineExpired, .invalidReply, .osa, .notPermitted,
                .undelivered, .unanswered, .replied, .itemNotFound, .duplicateItem, .authenticationFailed, .userCanceled, .interactionNotAllowed, .invalidData, .security, .constraint:
                .event(error)
            }
    }

    init(_ error: DesktopError) {
        self =
            switch error {
            case .cancelled: .cancelled
            case .notOnConsole: .notOnConsole
            case .screenLocked: .screenLocked
            case .displayAsleep: .displayAsleep
            default: .desktop(error)
            }
    }

    init(_ code: CGError) { self.init(WindowServerError(code)) }

    var isUnanswered: Bool { accessibilityFailure?.isUnanswered == true }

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

    static func notOpen(near container: Container?) -> Self { .notOpen(nearest: container.map { NearestContainer(kind: $0.kind, title: $0.title) }) }
}

@MemberwiseInit(.public) public struct NearestContainer: Codable, CustomStringConvertible, Hashable, Sendable {
    public let kind: Container.Kind
    public var title: String? = nil

    public var description: String { title ?? kind.rawValue }
}
