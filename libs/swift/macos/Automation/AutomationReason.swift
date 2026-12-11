package import AppleEvents
internal import ApplicationServices.HIServices
internal import Applications
package import CasePaths
internal import CoreGraphics
package import Desktop
package import Errors
package import Foundation
internal import Imaging
internal import KeyLayout
package import Privacy
package import Processes
package import System
package import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable
@ErrorReason
package enum AutomationReason {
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

    package static var errorTag: String { "AutomationError" }

    package func recoverySuggestion(for _: String) -> String? {
        switch self {
            case .privacy(let error): error.recoverySuggestion
            case .event(let error): error.recoverySuggestion
            case .noBackingStore: "Bring the window onto an active display or Space before capturing it."
            case .frontElsewhere(let owner):
                owner.map { name in "Bring the target application in front of \(name) before sending system input." }
                    ?? "Bring the target application to the front before sending system input."
            case .alreadyRunning: "Attach to the running instance or request a new instance when launching."
            case .notOnConsole: "Switch the macOS session back to the active console."
            case .screenLocked: "Unlock the macOS screen before running desktop automation."
            case .displayAsleep: "Wake the display before running desktop automation."
            case .closedToCapture: "Allow screen recording for the window or choose an eligible capture source."
            case .spansDisplays: "Move the window onto a single display or capture a single-display region."
            case .outsideClaim, .unanswered, .unansweredMayHaveRun, .notOpen, .disabled, .secureField, .readBack,
                .noChangeSeen, .refused, .undelivered, .systemShortcut, .keyFocusElsewhere, .covered, .invalidValue,
                .pastReplyDeadline, .frontListHeld, .outsideWindow, .absent, .outsideDisplays, .noEncoder,
                .accessibility, .windowServer, .process, .attempts, .system, .foundation, .cancelled, .unmatched:
                nil
        }
    }
}

enum AccessibilityCall: Equatable, Sendable {
    case read
    case action
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DomainError where Reason == AutomationReason {
    static func mapping<Value>(_ body: @autoclosure () throws(DomainError<WindowServerReason>) -> Value) throws(Self) -> Value {
        do throws(DomainError<WindowServerReason>) {
            return try body()
        } catch {
            throw Self(error)
        }
    }

    static func mapping<Value>(imaging body: @autoclosure () throws(DomainError<ImagingReason>) -> Value) throws(Self) -> Value {
        do throws(DomainError<ImagingReason>) {
            return try body()
        } catch {
            throw Self(error)
        }
    }

    init(_ error: DomainError<ApplicationReason>) {
        let reason: Reason =
            switch error.reason {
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
                case .requiresApproval, .registrationStatus: .foundation(error as NSError)
            }
        self.init(subject: error.subject, reason: reason)
    }

    init(_ error: DomainError<WindowServerReason>) {
        let reason: Reason =
            switch error.reason {
                case .privacy(let cause): .privacy(cause)
                case .accessibility(let status): .accessibility(status)
                case .windowServer(let status): .windowServer(status)
                case .system(let code): .system(code)
                case .foundation(let cause): .foundation(cause)
                case .imaging(let cause): Self(cause).reason
                case .absent: .absent
                case .closedToCapture: .closedToCapture
                case .outsideWindow: .outsideWindow
                case .invalidValue(let value): .invalidValue(value)
                case .unanswered, .unresponsive: .unanswered
                case .unansweredMayHaveRun: .unansweredMayHaveRun
                case .notOpen: .notOpen(nearest: [])
                case .refused: .refused
                case .readBack(let value): .readBack(value)
                case .attempts(let errors): .attempts(errors.map(Self.init))
                case .noSuchProcess: .system(.noSuchProcess)
                case .noBackingStore: .noBackingStore
                case .cancelled: .cancelled
            }
        self.init(subject: error.subject, reason: reason)
    }

    init(_ error: DomainError<ImagingReason>) {
        let reason: Reason =
            switch error.reason {
                case .cancelled: .cancelled
                case .exportFailed(nil): .noEncoder(extensions: [])
                case .exportFailed(let cause?): .foundation(cause)
                case .renderFailed(let cause?): .foundation(cause)
                case .unreadableImage, .renderFailed(nil): .absent
                case .metalPipeline, .colorSpaceUnavailable, .invalidInput, .allocationFailed:
                    .foundation(error as NSError)
            }
        self.init(subject: error.subject, reason: reason)
    }

    init(subject: String, cause: any Error) {
        self =
            switch cause {
                case let error as Self: error
                case let error as DomainError<WindowServerReason>: Self(error)
                case let error as DomainError<ImagingReason>: Self(error)
                case let error as DomainError<ApplicationReason>: Self(error)
                case let error as DomainError<KeyLayoutReason>: Self(error)
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(cause as NSError))
            }
    }

    init(_ error: DomainError<KeyLayoutReason>) {
        let reason: Reason =
            switch error.reason {
                case .absent: .absent
                case .corrupt(let cause): .foundation(cause)
                case .carbon: .foundation(error as NSError)
            }
        self.init(subject: error.subject, reason: reason)
    }

    init(_ status: CGError, subject: String) {
        self.init(subject: subject, reason: .windowServer(GraphicsStatus(status)))
    }

    init(_ error: AXError, subject: String, process: pid_t?, instance: ProcessInstance? = nil, call: AccessibilityCall = .read, otherwise: (() -> Self)? = nil) {
        let classified: Bool = error == .cannotComplete || error == .invalidUIElement
        let exited: Bool =
            switch (classified, instance, process) {
                case (true, let held?, _): held.hasExited
                case (true, nil, let pid?): Result { () throws(Errno) in try ProcessInstance(of: pid) } == .failure(.noSuchProcess)
                default: false
            }
        let classifiedError = DomainError<WindowServerReason>(
            error,
            subject: subject,
            processExited: exited,
            isAction: call == .action,
            missingAccessibility: error == .apiDisabled ? Permission.accessibility.missing : nil,
        )
        self =
            switch (classifiedError.reason, otherwise) {
                case (.accessibility, let fallback?): fallback()
                case (_, _): Self(classifiedError)
            }
    }
}
