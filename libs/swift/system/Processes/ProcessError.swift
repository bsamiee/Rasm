public import CasePaths
public import Concurrency
public import Darwin
public import Encoding
public import Files
public import Foundation
internal import MemberwiseInit
public import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum ProcessError: AggregateError, CancellableError, ClassifyingError {
    case subprocess(SubprocessError)
    case coding(CodingError)
    case file(FileError)
    case exit(Executable, TerminationStatus, standardError: String)
    case timedOut(Duration)
    case cancelled
    case userMissing(uid_t)
    case environmentMissing(shell: FilePath)
    case system(Errno)
    case mach(MachStatus)
    case foundation(NSError)
    case aggregate([Self])

    public init(classifying error: any Error) {
        self =
            switch error {
            case _ where error.isCancellation: .cancelled
            case let value as SubprocessError: .subprocess(value)
            case let value as CodingError: .coding(value)
            case let value as FileError: .file(value)
            case let value as Errno: .system(value)
            case let value as POSIXError: .system(Errno(rawValue: value.code.rawValue))
            case let value as MachStatus: .mach(value)
            case let value as DecodingError: .coding(.decoding(value))
            case let value as EncodingError: .coding(.encoding(value))
            default: .foundation(error as NSError)
            }
    }

    static func withDeadline<Value: Sendable>(
        in timeout: Duration?, clock: some Clock<Duration>, _ work: @escaping @Sendable () async throws(ProcessError) -> Value
    ) async throws(ProcessError) -> Value {
        try checkCancellation()
        let value =
            switch timeout {
            case nil: try await work()
            case let timeout?: try await Task.withDeadline(in: timeout, clock: clock, or: .timedOut(timeout), work)
            }
        try checkCancellation()
        return value
    }
}

@MemberwiseInit(.public) public struct MachStatus: StatusCode {
    public static let errorDomain = NSMachErrorDomain

    @Init(label: "_") public let code: kern_return_t

    public var name: String { unsafe mach_error_string(code).map { message in unsafe String(cString: message) } ?? String(code) }
}
