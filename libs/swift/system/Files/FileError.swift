public import CasePaths
public import Encoding
public import Foundation
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@DomainError public struct FileError {
    @CasePathable public enum Reason {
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
        case foundation(NSError)
    }

    public static func reason(classifying error: any Error) -> Reason { reason(classifying: error, at: nil) }

    private static func reason(classifying error: any Error, at path: FilePath?) -> Reason {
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
        do { return try body() } catch { throw error as? Self ?? Self(reason(classifying: error, at: path)) }
    }

    public static func ifPresent<Value>(_ file: URL, _ read: () throws(any Error) -> Value) throws(Self) -> Value? { try catching(at: file.filePath) { try file.ifPresent(read) } }
}
