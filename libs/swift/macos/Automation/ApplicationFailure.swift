package import AppleEvents
package import ApplicationServices
import Applications
package import CasePaths
package import Encoding
package import Foundation
package import Privacy
package import Processes
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct ApplicationFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case privacy(PrivacyFailure)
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
        case accessibility(AXError)
        case windowServer(CGError)
        case event(AppleEventFailure)
        case process(ProcessFailure)
        case attempts([ApplicationFailure])
        case system(Errno)
        case foundation(NSError)
        case cancelled
        case unmatched(Unmatched)
    }

    enum Call: Sendable {
        case read
        case action
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .event(let failure): [NSUnderlyingErrorKey: failure]
            case .process(let failure): [NSUnderlyingErrorKey: failure]
            case .attempts(let failures): [NSMultipleUnderlyingErrorsKey: failures]
            case .system(let error): [NSUnderlyingErrorKey: error]
            case .foundation(let error): [NSUnderlyingErrorKey: error]
            case .unmatched(let miss): [NSUnderlyingErrorKey: miss]
            case .privacy(let failure): [NSUnderlyingErrorKey: failure]
            case .undelivered(let routes): [NSMultipleUnderlyingErrorsKey: Array(routes.values)]
            case .alreadyRunning, .outsideClaim, .unanswered, .unansweredMayHaveRun, .notOpen, .disabled, .secureField, .readBack, .noChangeSeen, .refused,
                .systemShortcut, .frontElsewhere, .keyFocusElsewhere, .covered, .closedToCapture, .invalidValue, .pastReplyDeadline, .frontListHeld, .outsideWindow, .absent,
                .noBackingStore, .spansDisplays, .outsideDisplays, .noEncoder, .notOnConsole, .screenLocked, .displayAsleep, .accessibility, .windowServer, .cancelled:
                [:]
        }
    }
}

extension ApplicationFailure {
    init(_ error: ApplicationsFailure) {
        let reason: Reason =
            switch error.reason {
                case .absent: .absent
                case .alreadyRunning: .alreadyRunning
                case .notRunning: .system(.noSuchProcess)
                case .outsideScope: .outsideClaim
                case .refused: .refused
                case .unmatched(let miss): .unmatched(miss)
                case .system(let code): .system(code)
                case .foundation(let cause): .foundation(cause)
                case .codeSigning(let failure): .foundation(failure as NSError)
                case .file(let failure): .foundation(failure as NSError)
            }
        self.init(subject: error.subject, reason: reason)
    }

    init(subject: String, cause: any Error) {
        self.init(subject: subject, reason: (cause as? Errno).map(Reason.system) ?? .foundation(cause as NSError))
    }

    init(_ error: AXError, subject: String, process: pid_t?, instance: ProcessInstance? = nil, call: Call = .read, otherwise: (() -> Self)? = nil) {
        let classified: Bool = error == .cannotComplete || error == .invalidUIElement
        let exited: Bool
        if classified {
            if let instance {
                exited = instance.hasExited
            } else if let process {
                let probed: Result<ProcessInstance, Errno> = Result { () throws(Errno) in try ProcessInstance(of: process) }
                exited = probed == .failure(.noSuchProcess)
            } else {
                exited = false
            }
        } else {
            exited = false
        }
        let refused: () -> Self = otherwise ?? { Self(subject: subject, reason: .accessibility(error)) }
        self =
            switch (error, exited, call) {
                case (.apiDisabled, _, _): Permission.accessibility.missing.map { (missing: PrivacyFailure) -> Self in Self(subject: subject, reason: .privacy(missing)) } ?? refused()
                case (.cannotComplete, true, _), (.invalidUIElement, true, _): Self(subject: subject, reason: .system(.noSuchProcess))
                case (.cannotComplete, false, .action): Self(subject: subject, reason: .unansweredMayHaveRun)
                case (.cannotComplete, false, .read): Self(subject: subject, reason: .unanswered)
                case (.invalidUIElement, false, _): Self(subject: subject, reason: .notOpen(nearest: []))
                case (_, _, _): refused()
            }
    }
}

extension AXError: StatusCode {
    package var name: String {
        switch self {
            case .success: "kAXErrorSuccess"
            case .failure: "kAXErrorFailure"
            case .illegalArgument: "kAXErrorIllegalArgument"
            case .invalidUIElement: "kAXErrorInvalidUIElement"
            case .invalidUIElementObserver: "kAXErrorInvalidUIElementObserver"
            case .cannotComplete: "kAXErrorCannotComplete"
            case .attributeUnsupported: "kAXErrorAttributeUnsupported"
            case .actionUnsupported: "kAXErrorActionUnsupported"
            case .notificationUnsupported: "kAXErrorNotificationUnsupported"
            case .notImplemented: "kAXErrorNotImplemented"
            case .notificationAlreadyRegistered: "kAXErrorNotificationAlreadyRegistered"
            case .notificationNotRegistered: "kAXErrorNotificationNotRegistered"
            case .apiDisabled: "kAXErrorAPIDisabled"
            case .noValue: "kAXErrorNoValue"
            case .parameterizedAttributeUnsupported: "kAXErrorParameterizedAttributeUnsupported"
            case .notEnoughPrecision: "kAXErrorNotEnoughPrecision"
            @unknown default: String(rawValue)
        }
    }
}

extension CGError: StatusCode {
    package var name: String {
        switch self {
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
            @unknown default: String(rawValue)
        }
    }
}
