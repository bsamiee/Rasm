public import CasePaths
public import Errors
public import System
public import WindowServer

// --- [ERRORS] --------------------------------------------------------------------------

public struct ControlError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    public enum Reason {
        case windowServer(WindowServerError)
        case rpc(wireCase: String, subject: String)
        case unsupportedScheme(expected: String, actual: String?)
        case invalidURL(String)
        case unknownCommand(String)
        case unknownTarget(String)
        case invalidQueryParameter(name: String, value: String)
        case missingQueryParameter(String)
        case layoutNotFound(String)
        case requestTimedOut
        case requestCancelled
        case unauthorizedPeer(uid: UInt32)
        case statePersistenceFailed(path: FilePath, detail: String)
        case windowNotFound
    }

    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    public init(_ error: WindowServerError, subject: String? = nil) {
        self.init(subject: subject ?? error.subject, reason: .windowServer(error))
    }
}
