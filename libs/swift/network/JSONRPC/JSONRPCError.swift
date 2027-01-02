public import CasePaths
public import Concurrency
public import Encoding
public import Foundation
internal import MemberwiseInit
internal import NIOCore
public import Processes
public import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum JSONRPCError: AggregateError, CancellableError, ClassifyingError {
    case refused(ErrorObject)
    case failed(message: String, JSONValue)
    case died(message: String, JSONValue)
    case interrupted
    case malformed(method: String, DecodingError)
    case decoding(DecodingError)
    case encoding(EncodingError)
    case unexpected(Frame)
    case overflow(limit: Int)
    case system(Errno)
    case socket(URL, Errno)
    case process(SubprocessError)
    case exited(TerminationStatus, standardError: String)
    case transport(any Error)
    case timedOut(Duration)
    case atCapacity
    case closed
    case alreadyRunning
    case cancelled
    case aggregate([Self])

    @MemberwiseInit(.public) public struct ErrorObject: Codable, CustomStringConvertible, Equatable, Sendable {
        @MemberwiseInit(.public) public struct Code: RawRepresentable, Codable, Hashable, Sendable {
            public static let parseError = Self(rawValue: -32_700)
            public static let invalidRequest = Self(rawValue: -32_600)
            public static let methodNotFound = Self(rawValue: -32_601)
            public static let invalidParams = Self(rawValue: -32_602)
            public static let internalError = Self(rawValue: -32_603)
            public static let requestCancelled = Self(rawValue: -32_800)

            public let rawValue: Int

            public init(from decoder: any Decoder) throws(any Error) {
                let scalar = try decoder.singleValueContainer()
                rawValue = try DecodingError.require(
                    JSONValue.number(in: scalar)?.whole(as: Int.self), or: .dataCorruptedError(in: scalar, debugDescription: "Expected an integer JSON-RPC error code"))
            }
        }

        public let code: Code
        public let message: String
        @Init(default: nil) public let data: JSONValue?

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self.init(code: try fields.decode(Code.self, forKey: .code), message: try fields.decode(String.self, forKey: .message), data: try fields.stated(JSONValue.self, at: .data))
        }

        public var description: String { "\(code.rawValue) \(message)" }
    }

    public enum Frame: String, CustomStringConvertible, Sendable {
        case call, notification, result, chunk, failure

        public var description: String { rawValue }
    }

    public init(classifying error: any Error) {
        self =
            switch error {
            case _ where error.isCancellation: .cancelled
            case let code as Errno, ProcessError.system(let code): .system(code)
            case let failure as POSIXError: CInt(exactly: failure.errorCode).map { .system(Errno(rawValue: $0)) } ?? .transport(error)
            case let failure as DecodingError, CodingError.decoding(let failure): .decoding(failure)
            case let failure as EncodingError, CodingError.encoding(let failure): .encoding(failure)
            case let failure as SubprocessError, ProcessError.subprocess(let failure): .process(failure)
            case ProcessError.aggregate(let failures): .aggregate(failures.map { Self($0) })
            case CodingError.source(let failure): Self(failure)
            case let failure as IOError: .system(Errno(rawValue: failure.errnoCode))
            case ChannelError.ioOnClosedChannel, ChannelError.alreadyClosed, ChannelError.inputClosed, ChannelError.outputClosed, ChannelError.eof, is NIOAsyncWriterError: .closed
            default: .transport(error)
            }
    }

    public func underlyingProcessError(for executable: Executable) -> ProcessError? {
        switch self {
        case .process(let error): .subprocess(error)
        case .exited(let status, let diagnostics): .exit(executable, status, standardError: diagnostics)
        default: nil
        }
    }

    public static func methodNotFound(_ method: String) -> Self { .refused(ErrorObject(code: .methodNotFound, message: "Method not found: \(method)")) }
}
