public import ApplicationServices.HIServices
public import CasePaths
public import Concurrency
public import Encoding
public import Foundation
internal import MemberwiseInit
public import Privacy
package import Processes
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum AccessibilityCall: Sendable {
    case read
    case action
}

@MemberwiseInit(.public) public struct AccessibilityStatus: StatusCode {
    public static let errorDomain = "AXError"

    @Init(label: "_") public let code: AXError

    public var name: String {
        switch code {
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
        @unknown default: String(code.rawValue)
        }
    }

    public var recoverySuggestion: String? {
        switch code {
        case .failure: "Keep the values that succeeded. For a failed attribute, check the element’s attribute names and read that field separately."
        case .invalidUIElement: "Find the element again in its application before reading it."
        case .apiDisabled: "In System Settings, allow the inspecting app to access the target application."
        case .attributeUnsupported, .parameterizedAttributeUnsupported: "Choose an attribute advertised by this element."
        case .actionUnsupported: "Choose an action advertised by this element."
        case .noValue: "This attribute has no value in the current state."
        default: nil
        }
    }

    public var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: name, NSLocalizedRecoverySuggestionErrorKey: recoverySuggestion].compactMapValues(\.self) }
}

@CasePathable @DomainError public enum AccessibilityError: CancellableError, ClassifyingError, Equatable {
    case privacy(PrivacyError)
    case accessibility(AccessibilityStatus)
    case system(Errno)
    case foundation(NSError)
    case absent
    case malformed
    case missing
    case null
    case unsupported
    case incomplete(TraversalLimit)
    case invalidValue(AttributeScalar)
    case unanswered
    case unansweredMayHaveRun
    case notOpen
    case noSuchProcess
    case unresponsive(stall: Duration)
    case circuitOpen(retryAfter: Duration)
    case cancelled
    indirect case at(file: String, line: UInt, cause: Self)

    public init(classifying error: any Error) {
        self =
            switch error {
            case let value as Self: value
            case is CancellationError: .cancelled
            case let value as PrivacyError: .privacy(value)
            case let value as AccessibilityStatus: .accessibility(value)
            case let value as Errno: .system(value)
            default: .foundation(error as NSError)
            }
    }

    public init(_ error: AXError, process: pid_t? = nil, call: AccessibilityCall = .read) {
        self.init(error, call: call) { () throws(Self) in try process.map { pid throws(Self) in try ProcessInstance(resolving: pid) } }
    }

    package init(_ error: AXError, process: ProcessInstance, call: AccessibilityCall = .read) { self.init(error, call: call) { () throws(Self) in try process.requireLiving() } }

    fileprivate init(_ error: AXError, call: AccessibilityCall, confirmingReceiver confirm: () throws(Self) -> ProcessInstance?) {
        self =
            switch (error, call) {
            case (.cannotComplete, .action): .unansweredMayHaveRun
            case (.cannotComplete, .read): Result(catching: confirm).failure ?? .unanswered
            case (.invalidUIElement, _): Result(catching: confirm).failure ?? .notOpen
            default: .accessibility(AccessibilityStatus(error))
            }
    }

    public var cause: Self {
        switch self {
        case .at(_, _, let inner): inner.cause
        default: self
        }
    }

    public var isAbsent: Bool {
        switch cause {
        case .absent, .null, .missing, .unsupported: true
        case .accessibility(let status): status.code.isAbsent
        default: false
        }
    }

    public var isUnanswered: Bool {
        switch cause {
        case .unanswered, .unansweredMayHaveRun, .unresponsive, .circuitOpen: true
        default: false
        }
    }

    public var isUnsupportedWrite: Bool {
        switch cause {
        case .unsupported: true
        case .accessibility(let status): status.code == .attributeUnsupported || status.code == .parameterizedAttributeUnsupported || status.code == .notImplemented
        default: false
        }
    }

    package func located(file: StaticString, line: UInt) -> Self {
        switch self {
        case .at: self
        default: .at(file: file.description, line: line, cause: self)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXError {
    public var isRegistrationAccepted: Bool { self == .success || self == .notificationAlreadyRegistered }
    package var confirmsNotificationRemoval: Bool { self == .success || self == .notificationNotRegistered }

    package var isAbsent: Bool {
        switch self {
        case .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .actionUnsupported, .notImplemented: true
        default: false
        }
    }

    func responseError(call: AccessibilityCall = .read) -> AccessibilityError {
        AccessibilityError(self, call: call) { () throws(AccessibilityError) in
            try ProcessRequests.currentWorker.flatMap { worker throws(AccessibilityError) in try worker.identity?.requireLiving(through: worker.calls) }
        }
    }

    package func answered<Value>(_ value: Value?, call: AccessibilityCall = .read) throws(AccessibilityError) -> Value? {
        switch (self, call) {
        case (.success, _): try value.required(or: .missing)
        case (let absent, .read) where absent.isAbsent: nil
        default: throw responseError(call: call)
        }
    }

    package func check(call: AccessibilityCall = .read) throws(AccessibilityError) { try AccessibilityError.require(self == .success, responseError(call: call)) }
}

extension Result where Failure == AccessibilityError {
    public func available<Thrown: Error>(as convert: (AccessibilityError) -> Thrown = { (error: AccessibilityError) in error }) throws(Thrown) -> Success? {
        switch self {
        case .success(let value): value
        case .failure(let error) where error.cause == .notOpen || error.isAbsent: nil
        case .failure(let error): throw convert(error)
        }
    }
}
