internal import CoreGraphics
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

private struct RecognitionRegion: Decodable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var normalizedRect: NormalizedRect? { CGRect(x: x, y: y, width: width, height: height).isRecognitionRegion ? NormalizedRect(x: x, y: 1 - (y + height), width: width, height: height) : nil }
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
        (self.parameters, self.languages, self.words, self.automaticallyDetectsLanguage, self.usesLanguageCorrection, self.regionOfInterest, self.orientation) = (
            parameters, languages, words, automaticallyDetectsLanguage, usesLanguageCorrection, regionOfInterest, orientation
        )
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

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        languages = try fields.decode([String].self, forKey: .languages).map(Locale.Language.init(identifier:))
        words = try fields.decode(forKey: .words)
        automaticallyDetectsLanguage = try fields.decode(forKey: .automaticallyDetectsLanguage)
        usesLanguageCorrection = try fields.decode(forKey: .usesLanguageCorrection)
        regionOfInterest =
            switch try fields.decodeIfPresent(RecognitionRegion.self, forKey: .regionOfInterest).map(\.normalizedRect) {
            case nil: nil
            case let region??: region
            case .some(nil): throw DecodingError.dataCorruptedError(forKey: .regionOfInterest, in: fields, debugDescription: "Region lies outside the unit square")
            }
        orientation =
            switch try fields.decodeIfPresent(UInt32.self, forKey: .orientation).map(CGImagePropertyOrientation.init(rawValue:)) {
            case nil: nil
            case let orientation??: orientation
            case .some(nil): throw DecodingError.dataCorruptedError(forKey: .orientation, in: fields, debugDescription: "Unsupported EXIF orientation")
            }
        parameters = try Parameters(from: decoder)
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

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        minimumTextHeight =
            switch (fields.contains(.minimumTextHeightFraction), try fields.decodeIfPresent(Float.self, forKey: .minimumTextHeightFraction)) {
            case (false, _): .any
            case (true, nil): .visionDefault
            case (true, let value?) where (0...1).contains(value): .fraction(value)
            case (true, _?): throw DecodingError.dataCorruptedError(forKey: .minimumTextHeightFraction, in: fields, debugDescription: "Fraction lies outside 0...1")
            }
        maximumCandidateCount =
            switch try fields.decodeIfPresent(Int.self, forKey: .maximumCandidateCount) {
            case nil: nil
            case let count? where Self.candidateCountRange.contains(count): count
            case _?: throw DecodingError.dataCorruptedError(forKey: .maximumCandidateCount, in: fields, debugDescription: "Count lies outside 1...10")
            }
        detectsBarcodes = try fields.decode(forKey: .detectsBarcodes)
    }
}

public struct TextRecognitionParameters: Decodable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case level
        case minimumTextHeightFraction
    }

    public let level: RecognizeTextRequest.RecognitionLevel
    public let minimumTextHeightFraction: Float?

    public init(level: RecognizeTextRequest.RecognitionLevel = .accurate, minimumTextHeightFraction: Float? = nil) { (self.level, self.minimumTextHeightFraction) = (level, minimumTextHeightFraction) }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        level =
            switch try fields.decode(String.self, forKey: .level) {
            case "Accurate": .accurate
            case "Fast": .fast
            default: throw DecodingError.dataCorruptedError(forKey: .level, in: fields, debugDescription: "Unsupported recognition level")
            }
        minimumTextHeightFraction =
            switch try fields.decodeIfPresent(Float.self, forKey: .minimumTextHeightFraction) {
            case nil: nil
            case let value? where (0...1).contains(value): value
            case _?: throw DecodingError.dataCorruptedError(forKey: .minimumTextHeightFraction, in: fields, debugDescription: "Fraction lies outside 0...1")
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect { var isRecognitionRegion: Bool { origin.x >= 0 && origin.y >= 0 && size.width > 0 && size.height > 0 && maxX <= 1 && maxY <= 1 } }

extension KeyedDecodingContainer {
    fileprivate func decode<Value: Decodable>(forKey key: Key, as _: Value.Type = Value.self) throws(any Error) -> Value { try decode(Value.self, forKey: key) }

    fileprivate func decode<Value: Decodable>(forKey key: Key, as _: Value?.Type = Value?.self) throws(any Error) -> Value? { try decodeIfPresent(Value.self, forKey: key) }
}
