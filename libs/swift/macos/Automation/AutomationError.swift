internal import ApplicationServices.HIServices
public import Applications
public import CasePaths
internal import CoreGraphics
public import Desktop
public import Encoding
public import Files
public import Foundation
public import Keyboard
public import Privacy
public import Processes
public import Rendering
public import Search
public import System
public import UniformTypeIdentifiers
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct NearestContainer: Codable, CustomStringConvertible, Hashable, Sendable {
    public let kind: Container.Kind
    public let title: String?

    public init(kind: Container.Kind, title: String? = nil) { (self.kind, self.title) = (kind, title) }

    public var description: String { title ?? kind.rawValue }
}

@ErrorStorage public struct AutomationError: DomainError, Equatable {
    @CasePathable @ErrorReason public enum Reason: Equatable {
        case privacy(PrivacyError)
        case alreadyRunning
        case outsideClaim
        case unanswered
        case unansweredMayHaveRun
        case notOpen(nearest: NearestContainer?)
        case disabled
        case secureField
        case readBack(AttributeValue.Scalar?)
        case noChangeSeen
        case refused
        case undelivered(routes: [ActionStep.StepOutcome.Attempt])
        case frontKept(String?)
        case covered(by: String?)
        case closedToCapture
        case invalidValue(AttributeValue.Scalar)
        case invalidStep(field: ActionStep.Field, rules: [ActionStep.Rule])
        case pastReplyDeadline(Duration)
        case frontListHeld(entries: Int)
        case outsideWindow
        case startsWindowDrag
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
        case windowServer(GraphicsStatus)
        case event(ApplicationError)
        case process(ProcessError)
        case rendering(RenderingError)
        case attempts([AutomationError])
        case decoding(DecodingError)
        case encoding(EncodingError)
        case coding(CodingError)
        case file(FileError)
        case system(Errno)
        case foundation(NSError)
        case cancelled
        case unmatched(SearchError)

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.wireCase == rhs.wireCase }

        public var recoverySuggestion: String? {
            switch self {
            case .privacy(let error): error.recoverySuggestion
            case .event(let error): error.recoverySuggestion
            case .rendering(let error): error.recoverySuggestion
            case .noBackingStore: "Bring the window onto an active display or Space before capturing it."
            case .noChangeSeen: "No interface change was observed after posting the input. Press the element by reference or use the application’s scripting interface."
            case .outsideWindow: "Aim at a point inside a window the target draws, or press the element by reference."
            case .startsWindowDrag:
                "The point lies on a title bar, toolbar background, or window edge, where a press starts the window server's own drag; move or size the window by pressing it with to [[x, y], [width, height]], or press a control by reference."
            case .hardwareButtonHeld: "A pointer button is held on the hardware, and a press posted now would join that drag; repeat the step once the button is released."
            case .foregroundRequired:
                "The step needs the application in front, as a menu bar opens for the front application alone; repeat it observing the foreground, which brings the application forward and puts the earlier one back."
            case .frontKept(let owner):
                owner.map { name in "Close or answer the window the step opened, then bring \(name) back in front, as its window hides once the target leaves the front." }
                    ?? "Close or answer the window the step opened before bringing another application in front, as its window hides once the target leaves the front."
            case .alreadyRunning: "Attach to the running instance or request a new instance when launching."
            case .notOnConsole: "Switch the macOS session back to the active console."
            case .screenLocked: "Unlock the macOS screen before running desktop automation."
            case .displayAsleep: "Wake the display before running desktop automation."
            case .closedToCapture: "Allow screen recording for the window or choose an eligible capture source."
            case .spansDisplays: "Move the window onto a single display or capture a single-display region."
            case .outsideClaim, .unanswered, .unansweredMayHaveRun, .notOpen, .disabled, .secureField, .readBack, .refused, .undelivered, .covered, .invalidValue, .invalidStep, .pastReplyDeadline,
                .frontListHeld, .absent, .outsideDisplays, .noEncoder, .accessibility, .windowServer, .process, .attempts, .decoding, .encoding, .coding, .file, .system, .foundation, .cancelled,
                .unmatched:
                nil
            }
        }
    }

    public var underlyingErrors: [any Error] {
        switch reason {
        case .undelivered(let routes): routes.map(\.failure)
        default: reason.underlyingErrors
        }
    }
}

extension AutomationError.Reason {
    public init(_ error: PrivacyError) { self = .privacy(error) }

    init(_ error: ApplicationError) {
        self =
            switch error.reason {
            case .absent, .noExecutable: .absent
            case .alreadyRunning: .alreadyRunning
            case .notRunning: .system(.noSuchProcess)
            case .outsideScope: .outsideClaim
            case .refused: .refused
            case .cancelled: .cancelled
            case .unmatched(let miss): .unmatched(miss)
            case .system(let code): .system(code)
            case .foundation(let cause): .foundation(cause)
            case .file(let failure): .file(failure)
            case .process(let failure): .process(failure)
            case .attempts(let errors): .attempts(errors.map(AutomationError.init))
            case .undeclared, .invalidDefinition, .encodingFailed, .activating, .osa, .notPermitted, .undelivered, .unanswered, .replied: .event(error)
            case .itemNotFound, .duplicateItem, .authenticationFailed, .userCanceled, .interactionNotAllowed, .invalidData, .security, .constraint: .foundation(error as NSError)
            }
    }

    public init(_ error: WindowServerError) {
        self =
            switch error.reason {
            case .privacy(let cause): .privacy(cause)
            case .accessibility(let status): .accessibility(status)
            case .windowServer(let status): .windowServer(status)
            case .system(let code): .system(code)
            case .foundation(let cause): .foundation(cause)
            case .rendering(let cause): Self(cause)
            case .absent: .absent
            case .invalidValue(let value): .invalidValue(value)
            case .unanswered, .unresponsive, .circuitOpen: .unanswered
            case .unansweredMayHaveRun: .unansweredMayHaveRun
            case .notOpen: .notOpen(nearest: nil)
            case .refused: .refused
            case .readBack(let value): .readBack(value)
            case .attempts(let errors): .attempts(errors.map(AutomationError.init))
            case .noSuchProcess: .system(.noSuchProcess)
            case .noBackingStore: .noBackingStore
            case .cancelled: .cancelled
            }
    }

    init(_ error: DesktopError) {
        self =
            switch error.reason {
            case .graphics(_, let status): .windowServer(status)
            case .size: .foundation(error as NSError)
            }
    }

    public init(_ error: RenderingError) {
        self =
            switch error.reason {
            case .cancelled: .cancelled
            default: .rendering(error)
            }
    }

    public init(_ error: KeyboardError) {
        self =
            switch error.reason {
            case .unmapped, .noInputSource, .keyboardServices, .keyboardService: .absent
            case .corruptLayout(_, let cause), .corruptSymbolicHotKeys(let cause): .decoding(cause)
            case .mismatchedDeadKey, .translation, .symbolicHotKeys, .eventHandler, .hotKeyRegistration, .hotKeyRemoval, .sharingConflict, .bufferCapacity, .mappingConflict, .malformedMapping,
                .mappingReplacement:
                .foundation(error as NSError)
            }
    }
}

extension AutomationError {
    public init(_ error: PrivacyError) { self.init(Reason(error)) }

    init(_ error: ApplicationError) { self.init(Reason(error)) }

    public init(_ error: WindowServerError) { self.init(Reason(error)) }

    init(_ error: DesktopError) { self.init(Reason(error)) }

    public init(_ error: RenderingError) { self.init(Reason(error)) }

    public init(_ error: KeyboardError) { self.init(Reason(error)) }

    init(_ code: CGError) { self.init(WindowServerError(code)) }

    init(_ error: AXError, process: pid_t?, call: AccessibilityCall = .read, unclassified: (AccessibilityStatus) -> Self? = { _ in nil }) {
        let lifted = Self(WindowServerError(error, process: process, call: call))
        self = lifted.reason[case: \.accessibility].flatMap(unclassified) ?? lifted
    }

    init(_ error: AXError, process: ProcessInstance, call: AccessibilityCall = .read, unclassified: (AccessibilityStatus) -> Self? = { _ in nil }) {
        self =
            switch error {
            case .cannotComplete where process.hasExited, .invalidUIElement where process.hasExited: Self(.system(.noSuchProcess))
            default: Self(error, process: process.pid, call: call, unclassified: unclassified)
            }
    }

    static func joined(_ failures: [Self?]) -> Self? {
        let found = failures.compactMap(\.self)
        return found.count > 1 ? Self(.attempts(found)) : found.first
    }

    static func foundation<Value: ~Copyable>(_ body: () throws(any Error) -> Value) throws(Self) -> Value { try catching(as: { (error: any Error) in .foundation(error as NSError) }, body) }

    static func foundation<Value: ~Copyable>(_ body: () async throws(any Error) -> Value) async throws(Self) -> Value {
        try await catching(as: { (error: any Error) in .foundation(error as NSError) }, body)
    }

    static func system<Value: ~Copyable>(_ body: () throws(any Error) -> Value) throws(Self) -> Value {
        try catching(as: { (error: any Error) in .system(Errno(rawValue: CInt(truncatingIfNeeded: (error as NSError).code))) }, body)
    }

    static func checkCancellation() throws(Self) { try catching(as: { (_: any Error) in .cancelled }, Task.checkCancellation) }
}
