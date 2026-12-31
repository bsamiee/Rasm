internal import Concurrency
internal import Encoding
internal import Foundation
internal import VisionRecognition

// --- [TYPES] ---------------------------------------------------------------------------

@DomainError enum DarwinExportsError: CancellableError, RepresentativeError {
    case malformed(DecodingError)
    case unsupported([String])
    case cancelled
    case vision(NSError)
    case encoding(EncodingError)

    init(_ error: RecognitionError) {
        self =
            switch error {
            case .cancelled: .cancelled
            case .decodeFailed: .vision(error as NSError)
            case .vision(let failure): .vision(failure)
            }
    }
}
