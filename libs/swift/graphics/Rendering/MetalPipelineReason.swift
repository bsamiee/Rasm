public import Encoding
public import Foundation
public import Tagged

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorReason public enum MetalPipelineReason {
    case metal4Unsupported
    case resourceCreationFailed(String)
    case libraryNotFound(String)
    case functionNotFound(String)
    case pipelineCompilationFailed(String, NSError)
    case archiveSerializationFailed(String, NSError)
    case submissionFailed(GPUCommitMetrics.ID, NSError)
    case ringFaulted(GPUCommitMetrics.ID)
    case invalidPassUsage(String)
    case captureFailed(String, NSError?)
    case cancelled
}
