public import AppKit
public import CasePaths
public import Encoding
public import Files
public import Foundation
public import Processes
public import ServiceManagement
internal import Subprocess
public import System

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct HostingError: ClassifyingError {
    @CasePathable @ErrorReason public enum Reason {
        case timedOut(Duration)
        case cancelled
        case decoding(DecodingError)
        case encoding(EncodingError)
        case process(ProcessError)
        case file(FileError)
        case system(Errno)
        case noExecutable(URL)
        case requiresApproval(LaunchdService.Kind, (any Error)?)
        case registrationStatus(LaunchdService.Kind, SMAppService.Status, underlying: (any Error)?)
        case activationRefused(NSApplication.ActivationPolicy)
        case observabilityInstalled
        case source(any Error)
        indirect case at(URL, HostingError)
        indirect case aggregate(AggregateError<HostingError>)
    }

    public static func reason(classifying error: any Error) -> Reason {
        switch error {
        case let failure as Self: failure.reason
        case is CancellationError: .cancelled
        case let failure as SubprocessError: .process(ProcessError(.subprocess(failure)))
        case let failure as DecodingError: .decoding(failure)
        case let failure as EncodingError: .encoding(failure)
        case let failure as ProcessError: .process(failure)
        case let failure as FileError: .file(failure)
        case let code as Errno: .system(code)
        default: .source(error)
        }
    }

    public static func catching<Value: ~Copyable>(at file: URL, _ body: () throws(any Error) -> Value) throws(Self) -> Value {
        try catching(as: { error in .at(file, Self(reason(classifying: error))) }, body)
    }

    public static func catching<Value: ~Copyable>(at file: URL, _ body: () async throws(any Error) -> Value) async throws(Self) -> Value {
        try await catching(as: { error in .at(file, Self(reason(classifying: error))) }, body)
    }
}
