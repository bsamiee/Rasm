public import CasePaths
public import Encoding
public import Foundation
public import ImageIO
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum RecognitionError: ClassifyingError {
    case cancelled
    case decodeFailed(CGImageSourceStatus?)
    case vision(NSError)

    public var visionError: VisionError? {
        let cause: (any Error)? = self[case: \.vision]
        return cause as? VisionError
    }

    public var visionErrorCode: VNErrorCode? { self[case: \.vision]?.visionCode }

    public init(classifying error: any Error) {
        lazy var cause = error as NSError
        self =
            switch error {
            case let known as Self: known
            case is CancellationError, VisionError.requestCancelled: .cancelled
            default: cause.visionCode == .requestCancelled ? .cancelled : .vision(cause)
            }
    }
}

extension NSError { fileprivate var visionCode: VNErrorCode? { domain == VNErrorDomain ? VNErrorCode(rawValue: code) : nil } }
