public import CasePaths
public import CoreGraphics
public import Desktop
public import Errors
public import Foundation
public import KeyLayout

// --- [ERRORS] --------------------------------------------------------------------------

public struct DesktopInputError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    public enum Reason {
        case privacy(NSError)
        case keyLayout(KeyLayoutError)
        case graphics(GraphicsStatus)
        case foundation(NSError)
        case eventTapCreationFailed
        case eventTapDisabled
        case reservedShortcut(SystemShortcut)
        case duplicateBinding(SystemShortcut)
        case multitouchUnavailable
        case deviceStartFailed(UInt64)
        case secureInputActive
        case cancelled
    }

    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    public init(_ status: GraphicsStatus, subject: String) {
        self.init(subject: subject, reason: .graphics(status))
    }

    public init(_ code: CGError, subject: String) {
        self.init(GraphicsStatus(code), subject: subject)
    }

    public init(_ keyLayoutError: KeyLayoutError, subject: String? = nil) {
        self.init(subject: subject ?? keyLayoutError.subject, reason: .keyLayout(keyLayoutError))
    }
}
