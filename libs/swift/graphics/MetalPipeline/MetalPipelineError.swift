public import Errors
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct MetalPipelineError: ModuleError, Equatable {
    @ErrorReason
    public enum Reason: Equatable, Sendable {
        case metal4Unsupported
        case resourceCreationFailed(String)
        case libraryNotFound(String)
        case functionNotFound(String)
        case pipelineCompilationFailed(String, NSError)
        case archiveSerializationFailed(String, NSError)
        case submissionFailed(UInt64, NSError)
        case ringFaulted(UInt64)
        case invalidPassUsage(String)
        case captureFailed(String, NSError?)
        case cancelled
    }

    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func mapMetalError<T>(
    subject: String,
    _ reason: (any Error) -> MetalPipelineError.Reason,
    _ operation: () throws -> T,
) throws(MetalPipelineError) -> T {
    do {
        return try operation()
    } catch {
        throw MetalPipelineError(subject: subject, reason: reason(error))
    }
}
