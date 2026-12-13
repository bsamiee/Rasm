internal import CasePaths
internal import Encoding
internal import Foundation
internal import VisionRecognition

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage struct DarwinExportsError: DomainError {
    @CasePathable @ErrorReason enum Reason {
        case malformed(DecodingError)
        case unsupported(requested: [Locale.Language], supported: [Locale.Language])
        case cancelled
        case vision(NSError)
        case encoding(EncodingError)
    }
}

extension DarwinExportsError {
    init(_ error: VisionRecognitionError) {
        let reason: Reason =
            switch error.reason {
            case .unsupportedLanguages(let requested, let supported): .unsupported(requested: requested, supported: supported)
            case .cancelled: .cancelled
            case .vision(let underlying): .vision(underlying)
            }
        self.init(reason)
    }
}
