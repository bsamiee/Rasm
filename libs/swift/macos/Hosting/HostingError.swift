public import AppKit
public import CasePaths
public import Concurrency
public import Encoding
public import Files
public import Foundation
public import Processes
public import ServiceManagement
internal import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum HostingError: AggregateError, CancellableError, ClassifyingError {
    case timedOut(Duration)
    case cancelled
    case decoding(DecodingError)
    case encoding(EncodingError)
    case process(ProcessError)
    case file(FileError)
    case system(Errno)
    case noExecutable(URL)
    case temporaryPlace(URL)
    case requiresApproval(LaunchdService.Kind, (any Error)?)
    case registrationStatus(LaunchdService.Kind, SMAppService.Status, underlying: (any Error)?)
    case activationRefused(NSApplication.ActivationPolicy)
    case observabilityInstalled
    case unavailablePreferences(String)
    case source(any Error)
    indirect case at(URL, HostingError)
    case aggregate([Self])

    public init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let failure as SubprocessError: .process(.subprocess(failure))
            case let failure as DecodingError: .decoding(failure)
            case let failure as EncodingError: .encoding(failure)
            case let failure as ProcessError: .process(failure)
            case let failure as FileError: .file(failure)
            case let code as Errno: .system(code)
            default: .source(error)
            }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .temporaryPlace(let bundle): "Move \(bundle.lastPathComponent) to the Applications folder and open it again."
        default: underlyingRecoverySuggestion
        }
    }

    public static func catching<Value: ~Copyable>(at file: URL, _ body: () throws(any Error) -> Value) throws(Self) -> Value { try catching(body()) { .at(file, Self($0)) } }

    public static func catching<Value: ~Copyable>(at file: URL, _ body: () async throws(any Error) -> Value) async throws(Self) -> Value {
        do { return try await body() } catch { throw .at(file, Self(error)) }
    }
}
