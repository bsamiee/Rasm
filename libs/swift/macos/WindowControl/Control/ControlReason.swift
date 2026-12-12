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
    case eventSource(NSError)
    case rpc(DomainError<RPCReason>)
    case unsupportedScheme(expected: String, actual: String?)
    case invalidURL(String)
    case unknownCommand(String)
    case unknownTarget(String)
    case invalidQueryParameter(name: String, value: String)
    case missingQueryParameter(String)
    case layoutNotFound(String)
    case requestTimedOut
    case requestCancelled
    case alreadyRunning
    case statePersistenceFailed(path: FilePath, cause: NSError)
    case windowNotFound
}

extension DomainError where Reason == ControlReason {
    init(eventSource error: any Error) {
        self =
            switch error {
            case let server as DomainError<WindowServerReason>: Self(subject: server.subject, reason: .windowServer(server))
            case let desktop as DomainError<DesktopReason>: Self(subject: desktop.subject, reason: .desktop(desktop))
            default: Self(subject: "desktop event stream", reason: .eventSource(error as NSError))
            }
    }
}
