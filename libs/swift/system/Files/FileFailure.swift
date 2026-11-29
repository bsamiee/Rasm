package import CasePaths
package import Encoding
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct FileFailure: ModuleError {
    @CasePathable
    package enum Reason: Sendable {
        case unwatched
        case held
        case compromised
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
            case .filesystem(let error): [NSUnderlyingErrorKey: error]
            case .unwatched, .held, .compromised: [:]
        }
    }
}

extension FileFailure {
    package static func ifPresent<Value>(_ file: URL, _ read: () throws -> Value) throws(FileFailure) -> Value? {
        do { return try file.ifPresent(read) } catch { throw FileFailure(file: file, reason: .filesystem(error)) }
    }
}
