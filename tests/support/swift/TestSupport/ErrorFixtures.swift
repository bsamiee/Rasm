package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct ChainedError: CustomNSError, LocalizedError {
    let label: String
    let underlying: (any Error)?

    package init(label: String, underlying: (any Error)?) {
        self.label = label
        self.underlying = underlying
    }

    package var errorDescription: String? { label }

    package var errorUserInfo: [String: Any] { underlying.map { error in [NSUnderlyingErrorKey: error] } ?? [:] }
}

package struct MultiCauseError: CustomNSError {
    package let errorCode: Int
    let causes: [any Error]

    package init(causes: [any Error], code: Int = 1) {
        errorCode = code
        self.causes = causes
    }

    package var errorUserInfo: [String: Any] { [NSMultipleUnderlyingErrorsKey: causes] }
}
