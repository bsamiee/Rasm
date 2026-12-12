public import CasePaths
public import Desktop
public import Errors
public import Foundation
public import KeyLayout
public import Privacy
public import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason public enum DesktopInputReason {
    case privacy(DomainError<PrivacyReason>)
    case keyLayout(DomainError<KeyLayoutReason>)
    case graphics(GraphicsStatus)
    case foundation(NSError)
    case windowServer(DomainError<WindowServerReason>)
    case reservedShortcut(SystemShortcut)
    case duplicateBinding(SystemShortcut)
    case multitouchUnavailable
    case keyMappingFailed
    case cancelled
}
