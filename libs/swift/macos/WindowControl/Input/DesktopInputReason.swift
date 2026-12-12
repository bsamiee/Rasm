public import CasePaths
public import Desktop
public import Keyboard
public import Encoding
public import Foundation
public import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason public enum DesktopInputReason: ClassifyingReason {
    case privacy(DomainError<PrivacyReason>)
    case keyLayout(DomainError<KeyboardReason>)
    case graphics(GraphicsStatus)
    case foundation(NSError)
    case windowServer(DomainError<WindowServerReason>)
    case reservedShortcut(SystemShortcut)
    case duplicateBinding(SystemShortcut)
    case multitouchUnavailable
    case keyMappingFailed
    case cancelled

    public init(classifying error: any Error) {
        self = switch error {
        case is CancellationError: .cancelled
        case let value as DomainError<PrivacyReason>: .privacy(value)
        case let value as DomainError<KeyboardReason>: .keyLayout(value)
        case let value as GraphicsStatus: .graphics(value)
        case let value as DomainError<WindowServerReason>: .windowServer(value)
        default: .foundation(error as NSError)
        }
    }
}
