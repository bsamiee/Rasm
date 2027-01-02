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

    public var originalError: any Error {
        switch self {
        case .decoding(let error): error
        case .encoding(let error): error
        case .source(let error): error
        case .unexpectedByte, .oddLength, .prettyPrinted, .nullInMergePatch: self
        }
    }

    public var codingPath: [any CodingKey]? {
        switch self {
        case .decoding(let error), .source(let error as DecodingError): error.codingPath
        case .encoding(let error), .source(let error as EncodingError): error.codingPath
        case .source(let error as Self): error.codingPath
        case .source, .unexpectedByte, .oddLength, .prettyPrinted, .nullInMergePatch: nil
        }
    }

    public var formattedCodingPath: String? { codingPath.flatMap { path in path.isEmpty ? nil : path.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: "/") } }

    func describingField(_ message: String) -> String { formattedCodingPath.map { "\($0) · \(message)" } ?? message }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DecodingError {
    public var fieldDescription: String { CodingError.decoding(self).describingField(context?.debugDescription ?? String(describing: self)) }

    public var codingPath: [any CodingKey] {
        switch self {
        case .keyNotFound(let key, let context): context.codingPath + [key]
        default: context?.codingPath ?? []
        }
    }

    public var context: Context? {
        switch self {
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .keyNotFound(_, let context), .dataCorrupted(let context): context
        @unknown default: nil
        }
    }
}

extension EncodingError {
    public var codingPath: [any CodingKey] { context?.codingPath ?? [] }

    var context: Context? {
        switch self {
        case .invalidValue(_, let context): context
        @unknown default: nil
        }
    }
}
