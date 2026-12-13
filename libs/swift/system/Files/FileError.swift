public import CasePaths
public import Encoding
public import Foundation
public import System

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct FileError: ClassifyingError {
    @CasePathable @ErrorReason public enum Reason {
        case watchFailed([FilePath])
        case exclusionFailed([FilePath])
        case invalidPath(URL)
        case alreadyLocked(URL)
        case lockLost(URL)
        case replacementCommitted(URL, Errno)
        case copyFailed(from: FilePath, to: FilePath, cause: Errno)
        case copyInterrupted(from: FilePath, to: FilePath)
        case cancelled
        case system(Errno, at: FilePath?)
        case cocoa(CocoaError)
        case decoding(DecodingError)
        case encoding(Swift.EncodingError)
        indirect case aggregate(AggregateError<FileError>)
        case foundation(NSError)
    }

    public static func reason(classifying error: any Error) -> Reason {
        switch error {
        case is CancellationError: .cancelled
        case let code as Errno: .system(code, at: nil)
        case let posix as POSIXError: .system(Errno(rawValue: posix.code.rawValue), at: nil)
        case let cocoa as CocoaError: .cocoa(cocoa)
        case let decoding as DecodingError: .decoding(decoding)
        case let encoding as Swift.EncodingError: .encoding(encoding)
        case let failures as AggregateError<FileError>: .aggregate(failures)
        default: .foundation(error as NSError)
        }
    }
}

extension FileError {
    public static func ifPresent<Value>(_ file: URL, _ read: () throws(any Error) -> Value) throws(Self) -> Value? { try catching { try file.ifPresent(read) } }

    public static func system(_ path: FilePath) -> (Errno) -> Reason { { code in .system(code, at: path) } }

    public static func combined(_ primary: Self, _ cleanup: Self) -> Self { Self(.aggregate(AggregateError(first: primary, remaining: [cleanup]))) }
}
