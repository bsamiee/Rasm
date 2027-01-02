internal import Algorithms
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
    case changedExternally(FilePath)
    case applicationGroupUnavailable(String?)
    case replacementCommitted(FilePath, Errno)
    case copyFailed(from: FilePath, to: FilePath, cause: Errno)
    case sourceRemovalFailed(from: FilePath, to: FilePath, cause: Errno)
    case cancelled
    case system(Errno, at: FilePath?)
    case cocoa(CocoaError)
    case decoding(DecodingError, at: FilePath?)
    case encoding(Swift.EncodingError, at: FilePath?)
    case aggregate([Self])
    case foundation(NSError)

    public init(classifying error: any Error) { self.init(classifying: error, at: nil) }

    init(classifying error: any Error, at path: FilePath?) {
        self =
            switch error {
            case FileError.system(let code, at: nil), let code as Errno: .system(code, at: path)
            case FileError.decoding(let cause, at: nil), let cause as DecodingError: .decoding(cause, at: path)
            case FileError.encoding(let cause, at: nil), let cause as Swift.EncodingError: .encoding(cause, at: path)
            case FileError.aggregate(let failures) where path != nil: .aggregate(failures.map { Self(classifying: $0, at: path) })
            case let failure as Self: failure
            case _ where error.isCancellation: .cancelled
            case let posix as POSIXError: .system(Errno(rawValue: posix.code.rawValue), at: path)
            case let cocoa as CocoaError: .cocoa(cocoa)
            default: .foundation(error as NSError)
            }
    }

    var isContention: Bool {
        switch self {
        case .system(.resourceBusy, at: _), .system(.fileExists, at: _): true
        default: false
        }
    }

    public var committedReplacement: FilePath? {
        switch self {
        case .replacementCommitted(let path, _): path
        case .aggregate(let errors): errors.firstNonNil(\.committedReplacement)
        default: nil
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
