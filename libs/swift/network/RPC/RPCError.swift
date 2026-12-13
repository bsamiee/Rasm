public import CasePaths
public import Darwin
public import Encoding
public import Foundation
public import Subprocess
public import System

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct RPCError: ClassifyingError {
    public enum Frame: Sendable {
        case call
        case notification
        case result
        case chunk
        case failure
    }

    @CasePathable @ErrorReason public enum Reason {
        case refused(JSONRPCError)
        case malformed(method: String, DecodingError)
        case decoding(DecodingError)
        case encoding(EncodingError)
        case unexpected(Frame)
        case overflow(limit: Int)
        case system(Errno)
        case socket(URL, Errno)
        case peer(uid_t)
        case process(SubprocessError)
        case transport(any Error)
        case timedOut(Duration)
        case atCapacity
        case closed
        case cancelled
        indirect case aggregate(AggregateError<RPCError>)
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
