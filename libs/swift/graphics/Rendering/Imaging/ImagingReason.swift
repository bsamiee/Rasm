public import Encoding
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorReason public enum ImagingReason {
    case metalPipeline(DomainError<MetalPipelineReason>)
    case colorSpaceUnavailable(String)
    case unreadableImage
    case invalidInput(String)
    case allocationFailed(String)
    case renderFailed(NSError?)
    case exportFailed(NSError?)
    case cancelled
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func checkImagingCancellation(subject: String) throws(DomainError<ImagingReason>) { do { try Task.checkCancellation() } catch { throw .init(subject: subject, reason: .cancelled) } }
