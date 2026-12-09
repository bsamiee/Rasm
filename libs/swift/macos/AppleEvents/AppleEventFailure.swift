package import CasePaths
package import Encoding
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct AppleEventFailure: ModuleError, Equatable {
    package struct Status: Equatable, Sendable, StatusCode {
        package let code: OSStatus

        package init(_ code: OSStatus) { self.code = code }

        package var name: String { Self.constant(of: code) }
    }

    @CasePathable
    package enum Reason: Equatable, Sendable {
        case undeclared
        case osa(Status)
        case foundation(NSError)
        case unmatched(SearchError)
        case encodingFailed
        case activating
        case notPermitted(Status, settings: URL)
        case undelivered(Status)
        case unanswered(Status)
        case replied(Status, message: String?, offending: String?)
        case cancelled
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .foundation(let error): [NSUnderlyingErrorKey: error]
            case .unmatched(let miss): [NSUnderlyingErrorKey: miss]
            case .osa(let status), .notPermitted(let status, _), .undelivered(let status), .unanswered(let status), .replied(let status, _, _):
                [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: Int(status.code))]
            case .undeclared, .encodingFailed, .activating, .cancelled: [:]
        }
    }
}
