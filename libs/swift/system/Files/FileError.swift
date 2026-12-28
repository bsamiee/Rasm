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

    private init(classifying error: any Error, at path: FilePath?) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let code as Errno: .system(code, at: path)
            case let posix as POSIXError: .system(Errno(rawValue: posix.code.rawValue), at: path)
            case let cocoa as CocoaError: .cocoa(cocoa)
            case let decoding as DecodingError: .decoding(decoding, at: path)
            case let encoding as Swift.EncodingError: .encoding(encoding)
            default: .foundation(error as NSError)
            }
    }
}

extension FileError {
    public static func catching<Value: ~Copyable>(at path: FilePath, _ body: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw error as? Self ?? Self(classifying: error, at: path) }
    }

    public static func ifPresent<Value>(_ file: URL, _ read: () throws(any Error) -> Value) throws(Self) -> Value? { try catching(at: file.localPath) { try file.ifPresent(read) } }
}

extension Result {
    func joined(with cleanup: FileError?) throws(Failure) -> Success where Failure: AggregateError & ClassifyingError {
        try Failure.combine(self, cleanup.map { failure in .failure(Failure(failure)) } ?? Result<Void, Failure>.success(())).0
    }

    @_disfavoredOverload func joined(with cleanup: FileError?) throws(any Error) -> Success {
        switch (self, cleanup) {
        case (.failure(let failure), let cleanup?): throw FileError(failure).adding([cleanup])
        case (.success, let cleanup?): throw cleanup
        case (_, nil): try get()
        }
    }
}
