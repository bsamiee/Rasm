public import CasePaths
public import Desktop
public import Errors
public import Foundation
public import RPC
public import System
public import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason public enum ControlReason {
    case windowServer(DomainError<WindowServerReason>)
    case desktopInput(DomainError<DesktopInputReason>)
    case desktop(DomainError<DesktopReason>)
    case rpc(DomainError<RPCReason>)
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
}
