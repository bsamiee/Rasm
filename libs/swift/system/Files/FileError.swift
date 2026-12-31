public import CasePaths
public import Concurrency
public import Encoding
public import Foundation
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum FileError: AggregateError, CancellableError, ClassifyingError {
    case watchFailed([FilePath])
    case exclusionFailed([FilePath])
    case invalidPath(URL)
    case alreadyLocked(FilePath)
    case lockLost(FilePath)
    case replacementCommitted(FilePath, Errno)
    case copyFailed(from: FilePath, to: FilePath, cause: Errno)
    case cancelled
    case system(Errno, at: FilePath?)
    case cocoa(CocoaError)
    case decoding(DecodingError, at: FilePath?)
    case encoding(Swift.EncodingError)
    case aggregate([Self])
    case foundation(NSError)

    public init(classifying error: any Error) { self.init(classifying: error, at: nil) }

    init(classifying error: any Error, at path: FilePath?) {
        self =
            switch error {
            case let failure as Self:
                switch failure {
                case .system(let code, at: nil): .system(code, at: path)
                case .decoding(let cause, at: nil): .decoding(cause, at: path)
                default: failure
                }
            case is CancellationError: .cancelled
            case let code as Errno: .system(code, at: path)
            case let posix as POSIXError: .system(Errno(rawValue: posix.code.rawValue), at: path)
            case let cocoa as CocoaError: .cocoa(cocoa)
            case let decoding as DecodingError: .decoding(decoding, at: path)
            case let encoding as Swift.EncodingError: .encoding(encoding)
            default: .foundation(error as NSError)
            }
    }

    public static func catching<Value: ~Copyable>(at path: FilePath, _ body: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw Self(classifying: error, at: path) }
    }

    public static func ifPresent<Value, Failure: Error>(_ read: () throws(Failure) -> Value) throws(Failure) -> Value? {
        do { return try read() } catch {
            switch Self(error) {
            case .system(.noSuchFileOrDirectory, at: _), .cocoa(CocoaError.fileNoSuchFile), .cocoa(CocoaError.fileReadNoSuchFile): return nil
            default: throw error
            }
        }
    }

    public static func ifPresent<Value>(_ file: URL, _ read: () throws(any Error) -> Value) throws(Self) -> Value? { try catching(at: file.localPath) { try ifPresent(read) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Result where Success: ~Copyable {
    @_disfavoredOverload consuming func joined(with cleanup: FileError?) throws(any Error) -> Success {
        switch cleanup {
        case nil: return try get()
        case let cleanup?:
            switch consume self {
            case .success: throw cleanup
            case .failure(let failure): throw FileError(failure).adding([cleanup])
            }
        }
    }
}
