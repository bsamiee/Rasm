public import CasePaths
public import Encoding
public import Foundation
internal import Vision

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum RecognitionError: ClassifyingError {
    case cancelled
    case vision(NSError)

    public init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError, VisionError.requestCancelled: .cancelled
            default: .vision(error as NSError)
            }
    }
}
