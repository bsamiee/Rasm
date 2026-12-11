package import CasePaths
package import Errors
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable
@ErrorReason
package enum FileReason {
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
    package init(file: URL, reason: FileReason) {
        self.init(subject: file.path(percentEncoded: false), reason: reason)
    }

    package init(file: URL, _ error: any Error) {
        self =
            switch error {
                case let error as Self: error
                case let error as Errno: Self(file: file, reason: .system(error))
                default: Self(file: file, reason: .filesystem(error as NSError))
            }
    }

    package static func ifPresent<Value>(_ file: URL, _ read: () throws -> Value) throws(Self) -> Value? {
        do { return try file.ifPresent(read) } catch { throw DomainError<FileReason>(file: file, error) }
    }
}
