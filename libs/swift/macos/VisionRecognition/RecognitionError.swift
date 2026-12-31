public import CasePaths
public import Encoding
public import Foundation
public import ImageIO
internal import Vision

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum RecognitionError: ClassifyingError {
    case cancelled
    case decodeFailed(CGImageSourceStatus?)
    case vision(NSError)

    public init(classifying error: any Error) {
        func classified(_ cause: NSError) -> Self { cause.domain == VNErrorDomain && cause.code == VNErrorCode.requestCancelled.rawValue ? .cancelled : .vision(cause) }
        self =
            switch error {
            case is CancellationError, VisionError.requestCancelled: .cancelled
            default: classified(error as NSError)
            }
    }
}
