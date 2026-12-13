public import Encoding
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct ImagingError: DomainError {
    @ErrorReason public enum Reason {
        case metalPipeline(MetalPipelineError)
        case colorSpaceUnavailable(String)
        case unreadableImage
        case invalidInput(String)
        case allocationFailed(String)
        case renderFailed(NSError?)
        case exportFailed(NSError?)
        case cancelled
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func checkImagingCancellation(subject: String) throws(ImagingError) { do { try Task.checkCancellation() } catch { throw .init(subject: subject, reason: .cancelled) } }
