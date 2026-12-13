public import Encoding
public import Foundation
public import Tagged

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct MetalPipelineError: ClassifyingError {
    @ErrorReason public enum Reason {
        case metal4Unsupported
        case resourceCreationFailed(String?, cause: NSError? = nil)
        case libraryNotFound(NSError)
        case functionNotFound(String)
        case pipelineCompilationFailed(NSError)
        case archiveSerializationFailed(NSError)
        case submissionFailed(GPUCommitMetrics.ID, NSError)
        case dependencyTimedOut(UInt64)
        case ringFaulted(GPUCommitMetrics.ID)
        case invalidPassUsage(String)
        case captureFailed(String?, NSError?)
        case cancelled
    }

    private var failure: NSError?

    public var underlyingErrors: [any Error] { failure.map { [$0] } ?? reason.underlyingErrors }

    public var encodedValues: [String]? {
        switch reason {
        case .pipelineCompilationFailed, .archiveSerializationFailed: [subject] + reason.wireCase.values
        default: nil
        }
    }

    public init(subject: String, classifying error: any Error) {
        self.init(subject: subject, reason: .invalidPassUsage(error.localizedDescription))
        failure = error as NSError
    }
}
