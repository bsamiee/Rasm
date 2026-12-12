public import CasePaths
public import Desktop
public import Encoding
public import Foundation
public import RPC
public import System
public import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason public enum ControlReason: ClassifyingReason {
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

    public init(classifying error: any Error) {
        self = switch error {
        case is CancellationError: .cancelled
        case let value as DomainError<WindowServerReason>: .windowServer(value)
        case let value as DomainError<DesktopInputReason>: .desktopInput(value)
        case let value as DomainError<DesktopReason>: .desktop(value)
        case let value as DomainError<RPCReason>: .rpc(value)
        default: .foundation(error as NSError)
        }
    }
}
