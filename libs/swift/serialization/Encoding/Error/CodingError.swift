public import CasePaths

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError @dynamicMemberLookup public enum CodingError: ClassifyingError {
    case decoding(DecodingError)
    case encoding(EncodingError)
    case invalidUTF8(UTF8.ValidationError)
    case source(any Error)
    case unexpectedByte(UInt8, offset: Int)
    case oddLength(Int)
    case byteOrderMark
    case blankLine
    case prettyPrinted
    case lineOverflow(limit: Int)
    case keyConflict(StringCodingKey)

    public init(classifying error: any Error) {
        self =
            switch error {
            case let failure as DecodingError: .decoding(failure)
            case let failure as EncodingError: .encoding(failure)
            case let failure as UTF8.ValidationError: .invalidUTF8(failure)
            default: .source(error)
            }
    }
}
