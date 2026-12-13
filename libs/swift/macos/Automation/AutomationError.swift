public import Applications
internal import ApplicationServices.HIServices
public import CasePaths
internal import CoreGraphics
public import Desktop
public import Keyboard
public import Encoding
public import Foundation
public import Rendering
public import WindowServer
public import Processes
public import System
public import Search

// --- [TYPES] ---------------------------------------------------------------------------

protocol AutomationLiftable: ModuleError { var automationReason: AutomationError.Reason { get } }

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct AutomationError: ClassifyingError {
    @CasePathable @ErrorReason public enum Reason {
        case privacy(PrivacyError)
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
        case undelivered(routes: [ActionStep.StepOutcome.Attempt])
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
        case event(AppleEventError)
        case process(ProcessError)
        case imaging(ImagingError)
        case attempts([AutomationError])
        case system(Errno)
        case foundation(NSError)
        case cancelled
        case unmatched(SearchError)

        public func recoverySuggestion(for _: String) -> String? {
            switch self {
            case .privacy(let error): error.recoverySuggestion
            case .event(let error): error.recoverySuggestion
            case .imaging(let error): error.recoverySuggestion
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

    private var owner: (any AutomationLiftable)?

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.subject == rhs.subject && lhs.reason == rhs.reason }

    public var encodedValues: [String]? {
        switch reason {
        case .undelivered(let routes):
            let failures = Dictionary(routes.map { attempt in (attempt.route, attempt.failure.reason) }, uniquingKeysWith: { _, last in last })
            return [failures.formattedFact()].compactMap(\.self)
        default: return nil
        }
    }

    public var underlyingErrors: [any Error] {
        switch (owner, reason) {
        case (let source?, _): [source]
        case (nil, .undelivered(let routes)): routes.map(\.failure)
        case (nil, _): reason.underlyingErrors
        }
    }

    public init(subject: String, classifying error: any Error) {
        switch error {
        case let failure as any AutomationLiftable: self.init(failure)
        default:
            let reason: Reason =
                switch error {
                case is CancellationError: .cancelled
                case let value as PrivacyError: .privacy(value)
                case let value as AccessibilityStatus: .accessibility(value)
                case let value as GraphicsStatus: .windowServer(value)
                case let value as AppleEventError: .event(value)
                case let value as ProcessError: .process(value)
                case let value as Errno: .system(value)
                case let value as SearchError: .unmatched(value)
                default: .foundation(error as NSError)
                }
            self.init(subject: subject, reason: reason)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationError: AutomationLiftable {
    var automationReason: AutomationError.Reason {
        switch reason {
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
        case .requiresApproval, .registrationStatus: .foundation(self as NSError)
        }
    }
}

extension WindowServerError: AutomationLiftable {
    var automationReason: AutomationError.Reason {
        switch reason {
        case .privacy(let cause): .privacy(cause)
        case .accessibility(let status): .accessibility(status)
        case .windowServer(let status): .windowServer(status)
        case .system(let code): .system(code)
        case .foundation(let cause): .foundation(cause)
        case .imaging(let cause): cause.automationReason
        case .absent: .absent
        case .invalidValue(let value): .invalidValue(value)
        case .unanswered, .unresponsive: .unanswered
        case .unansweredMayHaveRun: .unansweredMayHaveRun
        case .notOpen: .notOpen(nearest: [])
        case .refused: .refused
        case .readBack(let value): .readBack(value)
        case .attempts(let errors): .attempts(errors.map(AutomationError.init))
        case .noSuchProcess: .system(.noSuchProcess)
        case .noBackingStore: .noBackingStore
        case .cancelled: .cancelled
        }
    }
}

extension ImagingError: AutomationLiftable {
    var automationReason: AutomationError.Reason {
        switch reason {
        case .cancelled: .cancelled
        default: .imaging(self)
        }
    }
}

extension KeyboardError: AutomationLiftable {
    var automationReason: AutomationError.Reason {
        switch reason {
        case .absent: .absent
        case .corrupt(let cause): .foundation(cause)
        case .mismatchedLayout, .carbon, .ioKit: .foundation(self as NSError)
        }
    }
}

extension AutomationError {
    init(_ error: some AutomationLiftable) {
        self.init(subject: error.subject, reason: error.automationReason)
        owner = error
    }

    init(_ code: CGError, subject: String) { self.init(WindowServerError(code, subject: subject)) }

    init(_ error: AXError, subject: String, process: pid_t?, call: AccessibilityCall = .read, unclassified: (AccessibilityStatus) -> Self? = { _ in nil }) {
        let lifted = Self(WindowServerError(error, subject: subject, process: process, call: call))
        self = lifted.reason[case: \.accessibility].flatMap(unclassified) ?? lifted
    }

    init(_ error: AXError, subject: String, process: ProcessInstance, call: AccessibilityCall = .read, unclassified: (AccessibilityStatus) -> Self? = { _ in nil }) {
        self =
            switch error {
            case .cannotComplete where process.hasExited, .invalidUIElement where process.hasExited: Self(WindowServerError(subject: subject, reason: .noSuchProcess))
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
