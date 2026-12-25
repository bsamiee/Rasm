public import CasePaths

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError @dynamicMemberLookup public enum CodingError: ClassifyingError {
    case decoding(DecodingError)
    case encoding(EncodingError)
    case source(any Error)
    case unexpectedByte(UInt8, offset: Int)
    case oddLength(Int)
    case prettyPrinted
    case lineOverflow(limit: Int)

    public init(classifying error: any Error) {
        self =
            switch error {
            case let failure as DecodingError: .decoding(failure)
            case let failure as EncodingError: .encoding(failure)
            default: .source(error)
            }
    }
}
