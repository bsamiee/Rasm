internal import AppKit
public import ApplicationServices.HIServices
public import CasePaths
public import Desktop
public import Encoding
public import Foundation
public import Host
public import Rendering
internal import Processes
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum AccessibilityCall: Sendable { case read, action }

// --- [ERRORS] --------------------------------------------------------------------------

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
        case privacy(Permission.Denial)
        case notificationUnavailable(Permission)
        case notify(NotifyStatus)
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
        case unresponsive
        case noBackingStore
        case cancelled

        public var recoverySuggestion: String? {
            switch self {
            case .privacy(let denial): denial.recoverySuggestion
            case .rendering(let error): error.recoverySuggestion
            case .notificationUnavailable, .notify, .accessibility, .windowServer, .system, .foundation, .absent, .invalidValue, .unanswered, .unansweredMayHaveRun, .notOpen, .refused, .readBack,
                .attempts, .noSuchProcess, .unresponsive, .noBackingStore, .cancelled:
                nil
            }
        }
    }

    public static func reason(classifying error: any Error) -> Reason {
        switch error {
        case is CancellationError: .cancelled
        case let value as AccessibilityStatus: .accessibility(value)
        case let value as GraphicsStatus: .windowServer(value)
        case let value as NotifyStatus: .notify(value)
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
        let reason: WindowServerError.Reason =
            switch (error, call) {
            case (.apiDisabled, _):
                Permission.accessibility.missing(for: Permission.accessibilityStatus(for: process.flatMap { pid in NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }))?.reason
                    ?? .accessibility(AccessibilityStatus(error))
            case (.cannotComplete, _) where exited(), (.invalidUIElement, _) where exited(): .noSuchProcess
            case (.cannotComplete, .action): .unansweredMayHaveRun
            case (.cannotComplete, .read): .unanswered
            case (.invalidUIElement, _): .notOpen
            default: .accessibility(AccessibilityStatus(error))
            }
        self.init(reason)
    }

    static func check(_ code: CGError) throws(Self) {
        switch code {
        case .success: ()
        case let failure: throw Self(failure)
        }
    }
}
