package import CasePaths
package import Encoding
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct FileFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case watchFailed
        case exclusionFailed
        case alreadyLocked
        case lockLost
        case copyFailed(to: FilePath, cause: NSError)
        case cancelled
        case arbitrationUnavailable
        case rejected(NSError, process: pid_t?)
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
        self.init(file: file, reason: .filesystem(error as NSError))
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .copyFailed(_, let error), .rejected(let error, _), .filesystem(let error): [NSUnderlyingErrorKey: error]
            case .watchFailed, .exclusionFailed, .alreadyLocked, .lockLost, .cancelled, .arbitrationUnavailable: [:]
        }
    }
}

extension FileFailure {
    package static func ifPresent<Value>(_ file: URL, _ read: () throws -> Value) throws(Self) -> Value? {
        do { return try file.ifPresent(read) } catch { throw FileFailure(file: file, error) }
    }
}
