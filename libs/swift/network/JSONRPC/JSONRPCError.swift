public import CasePaths
public import Encoding
public import Foundation
public import Subprocess
public import System

// --- [ERRORS] --------------------------------------------------------------------------

@DomainError public struct JSONRPCError {
    public struct ErrorObject: Codable, CustomStringConvertible, Equatable, Sendable {
        public enum Code: Sendable {
            public static let parseError = -32_700
            public static let invalidRequest = -32_600
            public static let methodNotFound = -32_601
            public static let invalidParams = -32_602
            public static let internalError = -32_603
        }

        public let code: Int
        public let message: String
        public let data: JSONValue?

        public init(code: Int, message: String, data: JSONValue? = nil) { (self.code, self.message, self.data) = (code, message, data) }

        public var description: String { "\(code) \(message)" }
    }

    public enum Frame: CustomStringConvertible, Sendable {
        case call
        case notification
        case result
        case chunk
        case failure

        public var description: String {
            switch self {
            case .call: "call"
            case .notification: "notification"
            case .result: "result"
            case .chunk: "chunk"
            case .failure: "failure"
            }
        }
    }

    @CasePathable public enum Reason {
        case refused(ErrorObject)
        case malformed(method: String, DecodingError)
        case decoding(DecodingError)
        case encoding(EncodingError)
        case unexpected(Frame)
        case overflow(limit: Int)
        case system(Errno)
        case socket(URL, Errno)
        case peer(UserID)
        case process(SubprocessError)
        case transport(any Error)
        case timedOut(Duration)
        case atCapacity
        case closed
        case cancelled
        indirect case aggregate(AggregateError<JSONRPCError>)
    }

    public static func reason(classifying error: any Error) -> Reason {
        switch error {
        case let failure as Self: failure.reason
        case is CancellationError: .cancelled
        case let code as Errno: .system(code)
        case let failure as DecodingError: .decoding(failure)
        case let failure as EncodingError: .encoding(failure)
        case let failure as SubprocessError: .process(failure)
        case let failure as CodingError: failure.reason.lineOverflow.map { limit in .overflow(limit: limit) } ?? failure.reason.underlyingErrors.first.map(reason(classifying:)) ?? .transport(failure)
        default: .transport(error)
        }
    }
}
