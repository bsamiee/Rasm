public import Errors
public import Foundation
public import MetalPipeline

// --- [ERRORS] --------------------------------------------------------------------------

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

func checkImagingCancellation(subject: String) throws(DomainError<ImagingReason>) {
    guard !Task.isCancelled else {
        throw DomainError<ImagingReason>(subject: subject, reason: .cancelled)
    }
}
