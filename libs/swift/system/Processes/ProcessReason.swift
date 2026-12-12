public import CasePaths
public import Darwin
public import Encoding
public import Foundation
public import Subprocess
public import System

// --- [ERRORS] --------------------------------------------------------------------------

public struct MachStatus: StatusCode {
    public let code: kern_return_t

    public init(_ code: kern_return_t) { self.code = code }

    public static var errorDomain: String { NSMachErrorDomain }

    public var name: String { unsafe mach_error_string(code).map { message in unsafe String(cString: message) } ?? String(code) }
}

@CasePathable @ErrorReason public enum ProcessReason: ClassifyingReason {
    case subprocess(SubprocessError)
    case lineOverflow(LineOverflowError)
    case exit(TerminationStatus, standardError: String)
    case timedOut(Duration)
    case cancelled
    case notFound
    case system(Errno)
    case mach(MachStatus)
    case foundation(NSError)

    public init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let value as SubprocessError: .subprocess(value)
            case let value as LineOverflowError: .lineOverflow(value)
            case let value as Errno: .system(value)
            case let value as MachStatus: .mach(value)
            default: .foundation(error as NSError)
            }
    }
}

extension DomainError where Reason == ProcessReason { package var cause: any Error { reason.is(\.cancelled) ? CancellationError() : reason.underlyingErrors.first ?? self } }
