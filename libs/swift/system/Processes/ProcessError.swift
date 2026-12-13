public import CasePaths
public import Darwin
public import Encoding
public import Foundation
public import Subprocess
public import System

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage(kern_return_t.self, domain: NSMachErrorDomain) public struct MachStatus: StatusCode {
    public var name: String { unsafe mach_error_string(code).map { message in unsafe String(cString: message) } ?? String(code) }
}

@ErrorStorage public struct ProcessError: ClassifyingError {
    @CasePathable @ErrorReason public enum Reason {
        case subprocess(SubprocessError)
        case coding(CodingError)
        case exit(Executable, TerminationStatus, standardError: String)
        case timedOut(Duration)
        case cancelled
        case userMissing(uid_t)
        case environmentMissing(shell: FilePath)
        case system(Errno)
        case mach(MachStatus)
        case foundation(NSError)
    }

    public static func reason(classifying error: any Error) -> Reason {
        switch error {
        case is CancellationError: .cancelled
        case let value as SubprocessError: .subprocess(value)
        case let value as CodingError: .coding(value)
        case let value as Errno: .system(value)
        case let value as MachStatus: .mach(value)
        case let value as DecodingError: .coding(CodingError(.decoding(value)))
        default: .foundation(error as NSError)
        }
    }
}

extension ProcessError {
    package var cause: any Error { reason.is(\.cancelled) ? CancellationError() : reason.underlyingErrors.first ?? self }

    package static func checkCancellation() throws(Self) { do { try Task.checkCancellation() } catch { throw Self(.cancelled) } }
}
