public import ApplicationServices.HIServices
public import CasePaths
public import Desktop
public import Errors
public import Foundation
public import Imaging
public import Privacy
public import System

// --- [ERRORS] --------------------------------------------------------------------------

public struct AccessibilityStatus: StatusCode {
    public let code: AXError

    public init(_ code: AXError) { self.code = code }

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

@CasePathable @ErrorReason public enum WindowServerReason {
    case privacy(DomainError<PrivacyReason>)
    case accessibility(AccessibilityStatus)
    case windowServer(GraphicsStatus)
    case system(Errno)
    case foundation(NSError)
    case imaging(DomainError<ImagingReason>)
    case absent
    case closedToCapture
    case outsideWindow
    case invalidValue(AttributeValue.Scalar)
    case unanswered
    case unansweredMayHaveRun
    case notOpen
    case refused
    case readBack(AttributeValue.Scalar?)
    case attempts([DomainError<Self>])
    case noSuchProcess
    case unresponsive
    case noBackingStore
    case cancelled
}

extension DomainError where Reason == WindowServerReason {
    public init(_ status: GraphicsStatus, subject: String) { self.init(subject: subject, reason: .windowServer(status)) }

    public init(_ code: CGError, subject: String) { self.init(GraphicsStatus(code), subject: subject) }

    static func check(_ code: CGError, subject: @autoclosure () -> String) throws(Self) {
        switch code {
        case .success: ()
        default: throw Self(code, subject: subject())
        }
    }

    public init(_ error: AXError, subject: String, processExited: Bool = false, isAction: Bool = false, missingAccessibility: DomainError<PrivacyReason>? = nil, otherwise: (() -> Self)? = nil) {
        let fallback: () -> Self = otherwise ?? { Self(subject: subject, reason: .accessibility(AccessibilityStatus(error))) }
        self =
            switch (error, processExited, isAction) {
            case (.apiDisabled, _, _): missingAccessibility.map { missing in Self(subject: subject, reason: .privacy(missing)) } ?? fallback()
            case (.cannotComplete, true, _), (.invalidUIElement, true, _): Self(subject: subject, reason: .noSuchProcess)
            case (.cannotComplete, false, true): Self(subject: subject, reason: .unansweredMayHaveRun)
            case (.cannotComplete, false, false): Self(subject: subject, reason: .unanswered)
            case (.invalidUIElement, false, _): Self(subject: subject, reason: .notOpen)
            default: fallback()
            }
    }
}
