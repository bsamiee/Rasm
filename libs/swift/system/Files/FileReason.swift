package import CasePaths
package import Errors
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason package enum FileReason {
    case watchFailed
    case exclusionFailed
    case alreadyLocked
    case lockLost
    case copyFailed(to: FilePath, cause: NSError)
    case cancelled
    case system(Errno)
    case filesystem(NSError)
}

extension DomainError where Reason == FileReason {
    package static func ifPresent<Value>(_ file: URL, _ read: () throws -> Value) throws(Self) -> Value? { try catching(subject: file.path(percentEncoded: false)) { try file.ifPresent(read) } }
}
