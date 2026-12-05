package import CasePaths
package import Encoding
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct FileFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case unwatched
        case unexcluded
        case held
        case compromised
        case uncopied(to: FilePath, cause: NSError)
        case cancelled
        case unarbitrated
        case dissented(NSError, process: pid_t?)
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
            case .uncopied(_, let error), .dissented(let error, _), .filesystem(let error): [NSUnderlyingErrorKey: error]
            case .unwatched, .unexcluded, .held, .compromised, .cancelled, .unarbitrated: [:]
        }
    }
}

extension FileFailure {
    package static func ifPresent<Value>(_ file: URL, _ read: () throws -> Value) throws(Self) -> Value? {
        do { return try file.ifPresent(read) } catch { throw FileFailure(file: file, reason: .filesystem(error as NSError)) }
    }
}
