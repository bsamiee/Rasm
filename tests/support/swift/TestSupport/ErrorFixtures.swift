public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct ChainedError: CustomNSError, LocalizedError {
    let label: String
    let underlying: (any Error)?

    public init(label: String, underlying: (any Error)?) {
        self.label = label
        self.underlying = underlying
    }

    public var errorDescription: String? { label }

    public var errorUserInfo: [String: Any] { underlying.map { error in [NSUnderlyingErrorKey: error] } ?? [:] }
}

public struct MultiCauseError: CustomNSError {
    public let errorCode: Int
    let causes: [any Error]

    public init(causes: [any Error], code: Int = 1) {
        errorCode = code
        self.causes = causes
    }

    public var errorUserInfo: [String: Any] { [NSMultipleUnderlyingErrorsKey: causes] }
}
