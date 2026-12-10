public import Errors
public import Foundation
public import MetalPipeline

// --- [ERRORS] --------------------------------------------------------------------------

public struct ImagingError: ModuleError, Equatable {
    @ErrorReason
    public enum Reason: Equatable, Sendable {
        case metalPipeline(MetalPipelineError)
        case colorSpaceUnavailable(String)
        case unreadableImage
        case invalidDimension(width: Int, height: Int)
        case invalidByteStride(expectedAtLeast: Int, actual: Int)
        case invalidTilePayload(byteCount: Int, maxBytes: Int)
        case renderFailed(NSError?)
        case textureAllocationFailed(width: Int, height: Int)
        case stagingBufferAllocationFailed(Int)
        case exportFailed(NSError?)
        case processorValidationFailed(String)
        case cancelled
    }

    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }
}
