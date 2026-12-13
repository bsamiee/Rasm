internal import AppKit
public import ApplicationServices.HIServices
public import CasePaths
public import Desktop
public import Encoding
public import Foundation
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

@ErrorStorage public struct WindowServerError: ClassifyingError {
    @CasePathable @ErrorReason public enum Reason {
        case privacy(PrivacyError)
        case accessibility(AccessibilityStatus)
        case windowServer(GraphicsStatus)
        case system(Errno)
        case foundation(NSError)
        case imaging(ImagingError)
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
    }

    public init(subject: String, classifying error: any Error) {
        self.subject = subject
        self.reason =
            switch error {
            case is CancellationError: .cancelled
            case let value as PrivacyError: .privacy(value)
            case let value as AccessibilityStatus: .accessibility(value)
            case let value as GraphicsStatus: .windowServer(value)
            case let value as Errno: .system(value)
            case let value as ImagingError: .imaging(value)
            default: .foundation(error as NSError)
            }
    }
}

extension WindowServerError {
    public init(_ code: CGError, subject: String) { self.init(subject: subject, reason: .windowServer(GraphicsStatus(code))) }

    public init(_ error: AXError, subject: String, process: pid_t? = nil, call: AccessibilityCall = .read) {
        let exited = { process.map { pid in Result { () throws(Errno) in try ProcessInstance(of: pid) } == .failure(.noSuchProcess) } ?? false }
        let reason: WindowServerError.Reason =
            switch (error, call) {
            case (.apiDisabled, _):
                Permission.accessibility.missing(for: Permission.accessibilityStatus(for: process.flatMap { pid in NSRunningApplication(processIdentifier: pid)?.bundleIdentifier })).map(
                    Self.Reason.privacy) ?? .accessibility(AccessibilityStatus(error))
            case (.cannotComplete, _) where exited(), (.invalidUIElement, _) where exited(): .noSuchProcess
            case (.cannotComplete, .action): .unansweredMayHaveRun
            case (.cannotComplete, .read): .unanswered
            case (.invalidUIElement, _): .notOpen
            default: .accessibility(AccessibilityStatus(error))
            }
        self.init(subject: subject, reason: reason)
    }

    static func check(_ code: CGError, subject: @autoclosure () -> String) throws(Self) { try (code == .success ? .success(()) : Result<Void, Self>.failure(Self(code, subject: subject()))).get() }
}
