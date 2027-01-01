package import Concurrency
package import Foundation
internal import MemberwiseInit

// --- [FIXTURES] ------------------------------------------------------------------------

@MemberwiseInit(.package) package struct Refusal: CancellableError, Equatable {
    package static let cancelled = Self("cancelled")
    @Init(default: "work", label: "_") package let operation: String
}

@MemberwiseInit(.package) package struct ChainedError: CustomNSError, LocalizedError {
    @Init(label: "label") package let errorDescription: String?
    @Init(.package) private let underlying: (any Error)?

    package var errorUserInfo: [String: Any] { underlying.map { error in [NSUnderlyingErrorKey: error] } ?? [:] }
}

@MemberwiseInit(.package) package struct MultiCauseError: CustomNSError {
    @Init(.package) private let causes: [any Error]
    @Init(default: 1, label: "code") package let errorCode: Int
    @Init(.package, default: nil) private let description: String?

    package var errorUserInfo: [String: Any] {
        let fields: [String: Any?] = [NSMultipleUnderlyingErrorsKey: causes, NSLocalizedDescriptionKey: description]
        return fields.compactMapValues(\.self)
    }
}
