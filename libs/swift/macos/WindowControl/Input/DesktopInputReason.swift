public import CasePaths
public import CoreGraphics
public import Desktop
public import Errors
public import Foundation
public import KeyLayout
public import Privacy
public import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable
@ErrorReason
public enum DesktopInputReason {
    case privacy(DomainError<PrivacyReason>)
    case keyLayout(DomainError<KeyLayoutReason>)
    case graphics(GraphicsStatus)
    case foundation(NSError)
    case eventTapCreationFailed(DomainError<WindowServerReason>)
    case eventTapDisabled
    case reservedShortcut(SystemShortcut)
    case duplicateBinding(SystemShortcut)
    case multitouchUnavailable
    case deviceStartFailed(UInt64)
    case keyMappingFailed
    case secureInputActive
    case cancelled
}

extension DomainError where Reason == DesktopInputReason {
    public init(_ status: GraphicsStatus, subject: String) {
        self.init(subject: subject, reason: .graphics(status))
    }

    public init(_ code: CGError, subject: String) {
        self.init(GraphicsStatus(code), subject: subject)
    }

    public init(_ keyLayoutError: DomainError<KeyLayoutReason>, subject: String? = nil) {
        self.init(subject: subject ?? keyLayoutError.subject, reason: .keyLayout(keyLayoutError))
    }
}
