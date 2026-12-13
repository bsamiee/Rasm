public import CasePaths
public import Desktop
public import Encoding
public import Foundation
public import Keyboard
public import RPC
public import System
public import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct ControlError: ClassifyingError, Equatable {
    @CasePathable @ErrorReason public enum Reason {
        case windowServer(WindowServerError)
        case desktop(DesktopError)
        case graphics(GraphicsStatus)
        case keyLayout(KeyboardError)
        case rpc(RPCError)
        case foundation(NSError)
        case unsupportedScheme(expected: String, actual: String?)
        case invalidURL(String)
        case unknownCommand(String)
        case unknownTarget(String)
        case invalidQueryParameter(name: String, value: String)
        case missingQueryParameter(String)
        case layoutNotFound(String)
        case reservedShortcut(SystemShortcut)
        case duplicateBinding(SystemShortcut)
        case multitouchUnavailable
        case keyMappingFailed
        case requestTimedOut
        case cancelled
        case alreadyRunning
        case statePersistenceFailed(path: FilePath, cause: NSError)
        case windowNotFound
        case failures([ControlError])

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.wireCase == rhs.wireCase }

        public var recoverySuggestion: String? {
            switch self {
            case .windowServer(let error): error.recoverySuggestion
            case .desktop, .graphics, .keyLayout, .rpc, .foundation, .unsupportedScheme, .invalidURL, .unknownCommand, .unknownTarget, .invalidQueryParameter, .missingQueryParameter,
                .layoutNotFound, .reservedShortcut, .duplicateBinding, .multitouchUnavailable, .keyMappingFailed, .requestTimedOut, .cancelled, .alreadyRunning, .statePersistenceFailed,
                .windowNotFound, .failures:
                nil
            }
        }
    }

    public static func reason(classifying error: any Error) -> Reason {
        switch error {
        case is CancellationError: .cancelled
        case let value as WindowServerError: .windowServer(value)
        case let value as DesktopError: .desktop(value)
        case let value as GraphicsStatus: .graphics(value)
        case let value as KeyboardError: .keyLayout(value)
        case let value as RPCError: .rpc(value)
        default: .foundation(error as NSError)
        }
    }
}
