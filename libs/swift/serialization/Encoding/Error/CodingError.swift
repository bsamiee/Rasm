public import CasePaths

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError @dynamicMemberLookup public enum CodingError: ClassifyingError {
    case decoding(DecodingError)
    case encoding(EncodingError)
    case source(any Error)
    case unexpectedByte(UInt8, offset: Int)
    case oddLength(Int)
    case prettyPrinted
    case nullInMergePatch

    public init(classifying error: any Error) {
        self =
            switch error {
            case let failure as DecodingError: .decoding(failure)
            case let failure as EncodingError: .encoding(failure)
            default: .source(error)
            }
    }

    package var originalError: any Error {
        switch self {
        case .decoding(let error): error
        case .encoding(let error): error
        case .source(let error): error
        case .unexpectedByte, .oddLength, .prettyPrinted, .nullInMergePatch: self
        }
    }
}
