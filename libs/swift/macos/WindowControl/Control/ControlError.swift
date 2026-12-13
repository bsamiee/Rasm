public import CasePaths
public import Desktop
public import Encoding
public import Foundation
public import RPC
public import System
public import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct ControlError: ClassifyingError {
    @CasePathable @ErrorReason public enum Reason {
        case windowServer(WindowServerError)
        case desktopInput(DesktopInputError)
        case desktop(DesktopError)
        case rpc(RPCError)
        case foundation(NSError)
        case unsupportedScheme(expected: String, actual: String?)
        case invalidURL(String)
        case unknownCommand(String)
        case unknownTarget(String)
        case invalidQueryParameter(name: String, value: String)
        case missingQueryParameter(String)
        case layoutNotFound(String)
        case requestTimedOut
        case cancelled
        case alreadyRunning
        case statePersistenceFailed(path: FilePath, cause: NSError)
        case windowNotFound
        case failures([ControlError])
    }

    public init(subject: String, classifying error: any Error) {
        self.subject = subject
        self.reason =
            switch error {
            case is CancellationError: .cancelled
            case let value as WindowServerError: .windowServer(value)
            case let value as DesktopInputError: .desktopInput(value)
            case let value as DesktopError: .desktop(value)
            case let value as RPCError: .rpc(value)
            default: .foundation(error as NSError)
            }
    }
}
