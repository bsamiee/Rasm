package import Concurrency
package import Foundation

// --- [FIXTURES] ------------------------------------------------------------------------

package struct Refusal: CancellableError, Equatable {
    package static let cancelled = Self("cancelled")

    package let operation: String

    package init(_ operation: String = "work") { self.operation = operation }
}

package struct ChainedError: CustomNSError, LocalizedError {
    package let errorDescription: String?
    private let underlying: (any Error)?

    package init(label: String, underlying: (any Error)?) { (errorDescription, self.underlying) = (label, underlying) }

    package var errorUserInfo: [String: Any] { underlying.map { error in [NSUnderlyingErrorKey: error] } ?? [:] }
}

package struct MultiCauseError: CustomNSError {
    package let errorCode: Int
    private let causes: [any Error]
    private let description: String?

    package init(causes: [any Error], code: Int = 1, description: String? = nil) { (self.causes, errorCode, self.description) = (causes, code, description) }

    package var errorUserInfo: [String: Any] {
        switch description {
        case let text?: [NSMultipleUnderlyingErrorsKey: causes, NSLocalizedDescriptionKey: text]
        case nil: [NSMultipleUnderlyingErrorsKey: causes]
        }
    }
}
