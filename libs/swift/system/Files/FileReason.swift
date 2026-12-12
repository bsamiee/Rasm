public import CasePaths
public import Encoding
public import Foundation
public import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason public enum FileReason: ClassifyingReason {
    case watchFailed
    case exclusionFailed
    case alreadyLocked
    case lockLost
    case replacementCommitted(NSError)
    case copyFailed(to: FilePath, cause: NSError)
    case copyInterrupted(to: FilePath)
    case cancelled
    case system(Errno)
    case filesystem(NSError)

    public init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let value as Errno: .system(value)
            default: .filesystem(error as NSError)
            }
    }
}

extension DomainError where Reason == FileReason {
    public static func ifPresent<Value>(_ file: URL, _ read: () throws -> Value) throws(Self) -> Value? { try catching(subject: file.path(percentEncoded: false)) { try file.ifPresent(read) } }
}
