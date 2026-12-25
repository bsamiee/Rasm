internal import AppKit
public import ApplicationServices.HIServices
public import CasePaths
public import Desktop
public import Encoding
public import Foundation
public import Privacy
internal import Processes
public import Rendering
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum AccessibilityCall: Sendable {
    case read
    case action
}

@ErrorStorage(AXError.self, value: \.rawValue) public struct AccessibilityStatus: StatusCode {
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
}

@ErrorStorage public struct WindowServerError: ClassifyingError, Equatable {
    @CasePathable @ErrorReason public enum Reason: Equatable {
        case privacy(PrivacyError)
        case accessibility(AccessibilityStatus)
        case windowServer(GraphicsStatus)
        case system(Errno)
        case foundation(NSError)
        case rendering(RenderingError)
        case absent
        case invalidValue(AttributeValue.Scalar)
        case unanswered
        case unansweredMayHaveRun
        case notOpen
        case refused
        case readBack(AttributeValue.Scalar?)
        case attempts([WindowServerError])
        case noSuchProcess
        case unresponsive(stall: Duration)
        case circuitOpen(retryAfter: Duration)
        case noBackingStore
        case cancelled

        public var recoverySuggestion: String? {
            switch self {
            case .privacy(let error): error.recoverySuggestion
            case .rendering(let error): error.recoverySuggestion
            case .accessibility, .windowServer, .system, .foundation, .absent, .invalidValue, .unanswered, .unansweredMayHaveRun, .notOpen, .refused, .readBack, .attempts, .noSuchProcess,
                .unresponsive, .circuitOpen, .noBackingStore, .cancelled:
                nil
            }
        }
    }

    public static func reason(classifying error: any Error) -> Reason {
        switch error {
        case is CancellationError: .cancelled
        case let value as PrivacyError: .privacy(value)
        case let value as AccessibilityStatus: .accessibility(value)
        case let value as GraphicsStatus: .windowServer(value)
        case let value as Errno: .system(value)
        case let value as RenderingError: .rendering(value)
        default: .foundation(error as NSError)
        }
    }
}

extension WindowServerError {
    public init(_ code: CGError) { self.init(.windowServer(GraphicsStatus(code))) }

    public init(_ error: AXError, process: pid_t? = nil, call: AccessibilityCall = .read) {
        let exited = { process.map { pid in Result { () throws(Errno) in try ProcessInstance(of: pid) } == .failure(.noSuchProcess) } ?? false }
        let trust = { (application: String?) in application.map { application in Permission.accessibilityStatus(for: application) } ?? Permission.accessibilityStatus() }
        let reason: WindowServerError.Reason =
            switch (error, call) {
            case (.apiDisabled, _):
                Permission.accessibility.missing(for: trust(in: process.flatMap { pid in NSRunningApplication(processIdentifier: pid)?.bundleIdentifier })).map(Reason.privacy)
                    ?? .accessibility(AccessibilityStatus(error))
            case (.cannotComplete, _) where exited(), (.invalidUIElement, _) where exited(): .noSuchProcess
            case (.cannotComplete, .action): .unansweredMayHaveRun
            case (.cannotComplete, .read): .unanswered
            case (.invalidUIElement, _): .notOpen
            default: .accessibility(AccessibilityStatus(error))
            }
        self.init(reason)
    }

    package static func check(_ code: CGError) throws(Self) {
        switch code {
        case .success: ()
        case let failure: throw Self(failure)
        }
    }
}

extension WindowServerError.Reason {
    package var isUnanswered: Bool {
        switch self {
        case .unanswered, .unansweredMayHaveRun, .unresponsive, .circuitOpen: true
        case .privacy, .accessibility, .windowServer, .system, .foundation, .rendering, .absent, .invalidValue, .notOpen, .refused, .readBack, .attempts, .noSuchProcess, .noBackingStore, .cancelled:
            false
        }
    }

    package var isAbsent: Bool { self[case: \.accessibility]?.code.isAbsent == true }
}
