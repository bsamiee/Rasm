public import CasePaths
public import Desktop
public import Keyboard
public import Encoding
public import Foundation
public import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct DesktopInputError: ClassifyingError {
    @CasePathable @ErrorReason public enum Reason {
        case privacy(PrivacyError)
        case keyLayout(KeyboardError)
        case graphics(GraphicsStatus)
        case foundation(NSError)
        case windowServer(WindowServerError)
        case reservedShortcut(SystemShortcut)
        case duplicateBinding(SystemShortcut)
        case multitouchUnavailable
        case keyMappingFailed
        case cancelled
    }

    public init(subject: String, classifying error: any Error) {
        self.subject = subject
        self.reason =
            switch error {
            case is CancellationError: .cancelled
            case let value as PrivacyError: .privacy(value)
            case let value as KeyboardError: .keyLayout(value)
            case let value as GraphicsStatus: .graphics(value)
            case let value as WindowServerError: .windowServer(value)
            default: .foundation(error as NSError)
            }
    }
}
