public import Foundation
public import ImageIO
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public enum MinimumTextHeight: Hashable, Sendable {
    case visionDefault
    case fraction(Float)

    public static var any: Self { .fraction(0) }

    var fraction: Float? {
        switch self {
        case .visionDefault: nil
        case .fraction(let value): value
        }
    }
}

public enum TextRecognitionLevel: String, Codable, Hashable, Sendable {
    case accurate = "Accurate"
    case fast = "Fast"

    var visionLevel: RecognizeTextRequest.RecognitionLevel {
        switch self {
        case .accurate: .accurate
        case .fast: .fast
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct RecognitionRegion: Decodable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public var isValidUnitSquare: Bool { x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1 && y + height <= 1 }

    public var normalizedRect: NormalizedRect { NormalizedRect(x: x, y: 1 - y - height, width: width, height: height) }

    public init(x: Double, y: Double, width: Double, height: Double) { (self.x, self.y, self.width, self.height) = (x, y, width, height) }
}

public struct RecognitionOptions<Parameters: Sendable>: Sendable {
    public let languages: [Locale.Language]
    public let words: [String]
    public let automaticallyDetectsLanguage: Bool?
    public let usesLanguageCorrection: Bool?
    public let regionOfInterest: NormalizedRect?
    public let orientation: CGImagePropertyOrientation?
    public let parameters: Parameters

    public init(
        parameters: Parameters, languages: [Locale.Language] = [], words: [String] = [], automaticallyDetectsLanguage: Bool? = nil, usesLanguageCorrection: Bool? = nil,
        regionOfInterest: NormalizedRect? = nil, orientation: CGImagePropertyOrientation? = nil
    ) {
        self.languages = languages
        self.words = words
        self.automaticallyDetectsLanguage = automaticallyDetectsLanguage
        self.usesLanguageCorrection = usesLanguageCorrection
        self.regionOfInterest = regionOfInterest
        self.orientation = orientation
        self.parameters = parameters
    }
}

extension RecognitionOptions: Decodable where Parameters: Decodable {
    private enum CodingKeys: CodingKey {
        case languages
        case words
        case automaticallyDetectsLanguage
        case usesLanguageCorrection
        case regionOfInterest
        case orientation
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        languages = try fields.decodeField(forKey: .languages, as: [String].self).map(Locale.Language.init(identifier:))
        words = try fields.decodeField(forKey: .words)
        automaticallyDetectsLanguage = try fields.decodeField(forKey: .automaticallyDetectsLanguage)
        usesLanguageCorrection = try fields.decodeField(forKey: .usesLanguageCorrection)
        regionOfInterest =
            switch try fields.decodeField(forKey: .regionOfInterest, as: RecognitionRegion?.self) {
            case nil: nil
            case let region? where region.isValidUnitSquare: region.normalizedRect
            case _?: throw .dataCorruptedError(forKey: .regionOfInterest, in: fields, debugDescription: "Region lies outside the unit square")
            }
        orientation =
            switch try fields.decodeField(forKey: .orientation, as: UInt32?.self).map(CGImagePropertyOrientation.init(rawValue:)) {
            case nil: nil
            case let orientation??: orientation
            case .some(nil): throw .dataCorruptedError(forKey: .orientation, in: fields, debugDescription: "Unsupported EXIF orientation")
            }
        parameters = try DecodingError.converting(at: decoder.codingPath) { try Parameters(from: decoder) }
    }
}

public struct DocumentRecognitionParameters: Decodable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case minimumTextHeightFraction
        case maximumCandidateCount
        case detectsBarcodes
    }

    public static let candidateCountRange = 1...10

    public let minimumTextHeight: MinimumTextHeight
    public let maximumCandidateCount: Int?
    public let detectsBarcodes: Bool?

    public init(minimumTextHeight: MinimumTextHeight = .any, maximumCandidateCount: Int? = nil, detectsBarcodes: Bool? = nil) {
        (self.minimumTextHeight, self.maximumCandidateCount, self.detectsBarcodes) = (minimumTextHeight, maximumCandidateCount, detectsBarcodes)
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        minimumTextHeight =
            switch (fields.contains(.minimumTextHeightFraction), try fields.decodeField(forKey: .minimumTextHeightFraction, as: Float?.self)) {
            case (false, _): .any
            case (true, nil): .visionDefault
            case (true, let value?) where (0...1).contains(value): .fraction(value)
            case (true, _?): throw .dataCorruptedError(forKey: .minimumTextHeightFraction, in: fields, debugDescription: "Fraction lies outside 0...1")
            }
        maximumCandidateCount =
            switch try fields.decodeField(forKey: .maximumCandidateCount, as: Int?.self) {
            case nil: nil
            case let count? where Self.candidateCountRange.contains(count): count
            case _?: throw .dataCorruptedError(forKey: .maximumCandidateCount, in: fields, debugDescription: "Count lies outside 1...10")
            }
        detectsBarcodes = try fields.decodeField(forKey: .detectsBarcodes)
    }
}

public struct TextRecognitionParameters: Decodable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case level
        case minimumTextHeightFraction
    }

    public let level: TextRecognitionLevel
    public let minimumTextHeightFraction: Float?

    public init(level: TextRecognitionLevel = .accurate, minimumTextHeightFraction: Float? = nil) { (self.level, self.minimumTextHeightFraction) = (level, minimumTextHeightFraction) }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        level = try fields.decodeField(forKey: .level)
        minimumTextHeightFraction =
            switch try fields.decodeField(forKey: .minimumTextHeightFraction, as: Float?.self) {
            case nil: nil
            case let value? where (0...1).contains(value): value
            case _?: throw .dataCorruptedError(forKey: .minimumTextHeightFraction, in: fields, debugDescription: "Fraction lies outside 0...1")
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DecodingError {
    fileprivate static func converting<Value: ~Copyable>(at path: [any CodingKey], _ body: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw error as? Self ?? .dataCorrupted(.init(codingPath: path, debugDescription: "", underlyingError: error)) }
    }
}

extension KeyedDecodingContainer {
    fileprivate func decodeField<T: Decodable>(forKey key: Key, as _: T.Type = T.self) throws(DecodingError) -> T {
        try DecodingError.converting(at: codingPath + [key]) { try decode(T.self, forKey: key) }
    }

    fileprivate func decodeField<T: Decodable>(forKey key: Key, as _: T?.Type = T?.self) throws(DecodingError) -> T? {
        try DecodingError.converting(at: codingPath + [key]) { try decodeIfPresent(T.self, forKey: key) }
    }
}
