package import CasePaths
package import Errors
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct FileError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    package enum Reason {
        case watchFailed
        case exclusionFailed
        case alreadyLocked
        case lockLost
        case copyFailed(to: FilePath, cause: NSError)
        case cancelled
        case system(Errno)
        case filesystem(NSError)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package init(file: URL, reason: Reason) {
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
}

extension FileError {
    package static func ifPresent<Value>(_ file: URL, _ read: () throws -> Value) throws(Self) -> Value? {
        do { return try file.ifPresent(read) } catch { throw FileError(file: file, error) }
    }
}
