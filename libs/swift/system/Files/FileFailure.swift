package import CasePaths
package import Encoding
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct FileFailure: ModuleError {
    @CasePathable
    package enum Reason: Sendable {
        case unwatched
        case unexcluded
        case held
        case compromised
        case uncopied(to: FilePath, cause: any Error)
        case cancelled
        case unarbitrated
        case dissented(any Error, process: pid_t?)
        case filesystem(any Error)
    }

    package let subject: String
    package let reason: Reason

    package init(file: URL, reason: Reason) {
        subject = file.path(percentEncoded: false)
        self.reason = reason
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
        do { return try file.ifPresent(read) } catch { throw FileFailure(file: file, reason: .filesystem(error)) }
    }
}
