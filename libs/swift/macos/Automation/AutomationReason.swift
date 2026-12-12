public import Applications
internal import ApplicationServices.HIServices
public import CasePaths
internal import CoreGraphics
public import Desktop
public import Keyboard
public import Encoding
public import Foundation
internal import Rendering
public import WindowServer
public import Processes
public import System
public import Search

// --- [TYPES] ---------------------------------------------------------------------------

protocol AutomationLiftable: ErrorReason, Sendable { func lifted(_ error: NSError) -> AutomationReason }

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason public enum AutomationReason: ClassifyingReason {
    case privacy(DomainError<PrivacyReason>)
    case alreadyRunning
    case outsideClaim
    case unanswered
    case unansweredMayHaveRun
    case notOpen(nearest: [String])
    case disabled
    case secureField
    case readBack(AttributeValue.Scalar?)
    case noChangeSeen
    case refused
    case undelivered(routes: [InputRoute.Kind: Self])
    case systemShortcut
    case frontElsewhere(String?)
    case keyFocusElsewhere(String?)
    case covered(by: String?)
    case closedToCapture
    case invalidValue(AttributeValue.Scalar)
    case invalidStep(field: ActionStep.Field, rules: [String])
    case pastReplyDeadline(Duration)
    case frontListHeld(entries: Int)
    case outsideWindow
    case absent
    case noBackingStore
    case spansDisplays
    case outsideDisplays
    case noEncoder(extensions: [String])
    case notOnConsole
    case screenLocked
    case displayAsleep
    case accessibility(AccessibilityStatus)
    case windowServer(GraphicsStatus)
    case event(DomainError<AppleEventReason>)
    case process(DomainError<ProcessReason>)
    case attempts([DomainError<Self>])
    case system(Errno)
    case foundation(NSError)
    case cancelled
    case unmatched(SearchError)

    public init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let value as DomainError<PrivacyReason>: .privacy(value)
            case let value as AccessibilityStatus: .accessibility(value)
            case let value as GraphicsStatus: .windowServer(value)
            case let value as DomainError<AppleEventReason>: .event(value)
            case let value as DomainError<ProcessReason>: .process(value)
            case let value as Errno: .system(value)
            case let value as SearchError: .unmatched(value)
            default: .foundation(error as NSError)
            }
    }

    public static func lifting(_ error: any Error, subject _: String) -> DomainError<Self>? {
        (error as? any ModuleError).flatMap { failure in (failure.reason as? any AutomationLiftable).map { reason in DomainError(subject: failure.subject, reason: reason.lifted(error as NSError)) } }
    }

    public func recoverySuggestion(for _: String) -> String? {
        switch self {
        case .privacy(let error): error.recoverySuggestion
        case .event(let error): error.recoverySuggestion
        case .noBackingStore: "Bring the window onto an active display or Space before capturing it."
        case .frontElsewhere(let owner):
            owner.map { name in "Bring the target application in front of \(name) before sending system input." } ?? "Bring the target application to the front before sending system input."
        case .alreadyRunning: "Attach to the running instance or request a new instance when launching."
        case .notOnConsole: "Switch the macOS session back to the active console."
        case .screenLocked: "Unlock the macOS screen before running desktop automation."
        case .displayAsleep: "Wake the display before running desktop automation."
        case .closedToCapture: "Allow screen recording for the window or choose an eligible capture source."
        case .spansDisplays: "Move the window onto a single display or capture a single-display region."
        case .outsideClaim, .unanswered, .unansweredMayHaveRun, .notOpen, .disabled, .secureField, .readBack, .noChangeSeen, .refused, .undelivered, .systemShortcut, .keyFocusElsewhere, .covered,
            .invalidValue, .invalidStep, .pastReplyDeadline, .frontListHeld, .outsideWindow, .absent, .outsideDisplays, .noEncoder, .accessibility, .windowServer, .process, .attempts, .system,
            .foundation, .cancelled, .unmatched:
            nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationReason: AutomationLiftable {
    func lifted(_ error: NSError) -> AutomationReason {
        switch self {
        case .absent, .noExecutable: .absent
        case .alreadyRunning: .alreadyRunning
        case .notRunning: .system(.noSuchProcess)
        case .outsideScope: .outsideClaim
        case .refused: .refused
        case .unmatched(let miss): .unmatched(miss)
        case .system(let code): .system(code)
        case .foundation(let cause): .foundation(cause)
        case .trust(let failure): .foundation(failure as NSError)
        case .file(let failure): .foundation(failure as NSError)
        case .requiresApproval, .registrationStatus: .foundation(error)
        }
    }
}

extension WindowServerReason: AutomationLiftable {
    func lifted(_: NSError) -> AutomationReason {
        switch self {
        case .privacy(let cause): .privacy(cause)
        case .accessibility(let status): .accessibility(status)
        case .windowServer(let status): .windowServer(status)
        case .system(let code): .system(code)
        case .foundation(let cause): .foundation(cause)
        case .imaging(let cause): cause.reason.lifted(cause as NSError)
        case .absent: .absent
        case .invalidValue(let value): .invalidValue(value)
        case .unanswered, .unresponsive: .unanswered
        case .unansweredMayHaveRun: .unansweredMayHaveRun
        case .notOpen: .notOpen(nearest: [])
        case .refused: .refused
        case .readBack(let value): .readBack(value)
        case .attempts(let errors): .attempts(errors.map(DomainError<AutomationReason>.init))
        case .noSuchProcess: .system(.noSuchProcess)
        case .noBackingStore: .noBackingStore
        case .cancelled: .cancelled
        }
    }
}

extension ImagingReason: AutomationLiftable {
    func lifted(_ error: NSError) -> AutomationReason {
        switch self {
        case .cancelled: .cancelled
        case .exportFailed(nil): .noEncoder(extensions: [])
        case .exportFailed(let cause?), .renderFailed(let cause?): .foundation(cause)
        case .unreadableImage, .renderFailed(nil): .absent
        case .metalPipeline, .colorSpaceUnavailable, .invalidInput, .allocationFailed: .foundation(error)
        }
    }
}

extension KeyboardReason: AutomationLiftable {
    func lifted(_ error: NSError) -> AutomationReason {
        switch self {
        case .absent: .absent
        case .corrupt(let cause): .foundation(cause)
        case .mismatchedLayout, .carbon, .ioKit: .foundation(error)
        }
    }
}

extension DomainError where Reason == AutomationReason {
    init(_ error: DomainError<some AutomationLiftable>) { self.init(subject: error.subject, reason: error.reason.lifted(error as NSError)) }

    init(_ code: CGError, subject: String) { self.init(DomainError<WindowServerReason>(code, subject: subject)) }

    init(_ error: AXError, subject: String, process: pid_t?, call: AccessibilityCall = .read, unclassified: (AccessibilityStatus) -> Self? = { _ in nil }) {
        let lifted = Self(DomainError<WindowServerReason>(error, subject: subject, process: process, call: call))
        self = lifted.reason[case: \.accessibility].flatMap(unclassified) ?? lifted
    }

    init(_ error: AXError, subject: String, process: ProcessInstance, call: AccessibilityCall = .read, unclassified: (AccessibilityStatus) -> Self? = { _ in nil }) {
        self =
            switch error {
            case .cannotComplete where process.hasExited, .invalidUIElement where process.hasExited: Self(DomainError<WindowServerReason>(subject: subject, reason: .noSuchProcess))
            default: Self(error, subject: subject, process: process.pid, call: call, unclassified: unclassified)
            }
    }

    static func joined(_ failures: [Self?], subject: @autoclosure () -> String) -> Self? {
        let found = failures.compactMap(\.self)
        return found.count > 1 ? Self(subject: subject(), reason: .attempts(found)) : found.first
    }
}

extension Result {
    var error: Failure? {
        switch self {
        case .success: nil
        case .failure(let error): error
        }
    }
}
