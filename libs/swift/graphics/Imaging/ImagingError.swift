public import Errors
public import Foundation
public import MetalPipeline

// --- [ERRORS] --------------------------------------------------------------------------

public typealias ImagingError = DomainError<ImagingReason>

@ErrorReason
public enum ImagingReason: Equatable, Sendable {
    case metalPipeline(MetalPipelineError)
    case colorSpaceUnavailable(String)
    case unreadableImage
    case invalidInput(String)
    case allocationFailed(String)
    case renderFailed(NSError?)
    case exportFailed(NSError?)
    case cancelled
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func checkImagingCancellation(subject: String) throws(ImagingError) {
    guard !Task.isCancelled else {
        throw ImagingError(subject: subject, reason: .cancelled)
    }
}
