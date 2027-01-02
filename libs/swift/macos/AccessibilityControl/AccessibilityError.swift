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

    var priority: TaskPriority {
        switch self {
        case .read: Task.currentPriority
        case .action: .high
        }
    }
}

@MemberwiseInit(.public) public struct AccessibilityStatus: StatusCode {
    public static let errorDomain = "AXError"

    @Init(label: "_") public let code: AXError

    public var name: String { code.disposition.name }
    public var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: name] }
}

@CasePathable @dynamicMemberLookup @DomainError public enum AccessibilityError: CancellableError, ClassifyingError, Equatable {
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

    public var isAbsent: Bool { traits.absent }
    public var isUnanswered: Bool { traits.unanswered }
    public var isUnsupportedWrite: Bool { traits.unsupportedWrite }

    private var traits: (absent: Bool, unanswered: Bool, unsupportedWrite: Bool) {
        switch self {
        case .accessibility(let status): (status.code.isAbsent, false, status.code.disposition.unsupportedWrite)
        case .absent, .missing, .null: (true, false, false)
        case .unsupported: (true, false, true)
        case .unanswered, .unansweredMayHaveRun, .unresponsive, .circuitOpen: (false, true, false)
        case .privacy, .system, .foundation, .malformed, .incomplete, .invalidValue, .notOpen, .noSuchProcess, .cancelled: (false, false, false)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXError {
    public var isRegistrationAccepted: Bool { self == .success || self == .notificationAlreadyRegistered }
    package var confirmsNotificationRemoval: Bool { self == .success || self == .notificationNotRegistered }

    package var isAbsent: Bool { disposition.absent }

    fileprivate var disposition: (name: String, absent: Bool, unsupportedWrite: Bool) {
        switch self {
        case .success: ("kAXErrorSuccess", false, false)
        case .failure: ("kAXErrorFailure", false, false)
        case .illegalArgument: ("kAXErrorIllegalArgument", false, false)
        case .invalidUIElement: ("kAXErrorInvalidUIElement", false, false)
        case .invalidUIElementObserver: ("kAXErrorInvalidUIElementObserver", false, false)
        case .cannotComplete: ("kAXErrorCannotComplete", false, false)
        case .attributeUnsupported: ("kAXErrorAttributeUnsupported", true, true)
        case .actionUnsupported: ("kAXErrorActionUnsupported", true, false)
        case .notificationUnsupported: ("kAXErrorNotificationUnsupported", false, false)
        case .notImplemented: ("kAXErrorNotImplemented", true, true)
        case .notificationAlreadyRegistered: ("kAXErrorNotificationAlreadyRegistered", false, false)
        case .notificationNotRegistered: ("kAXErrorNotificationNotRegistered", false, false)
        case .apiDisabled: ("kAXErrorAPIDisabled", false, false)
        case .noValue: ("kAXErrorNoValue", true, false)
        case .parameterizedAttributeUnsupported: ("kAXErrorParameterizedAttributeUnsupported", true, true)
        case .notEnoughPrecision: ("kAXErrorNotEnoughPrecision", false, false)
        @unknown default: (String(rawValue), false, false)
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
        case .failure(let error) where error == .notOpen || error.isAbsent: nil
        case .failure(let error): throw convert(error)
        }
    }
}
