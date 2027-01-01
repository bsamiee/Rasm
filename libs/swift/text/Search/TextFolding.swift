private import Algorithms
public import Foundation
internal import NaturalLanguage

// --- [TYPES] ---------------------------------------------------------------------------

public struct TextFolding: Hashable, Sendable {
    public let options: String.CompareOptions?
    public let locale: Locale

    public init(options: String.CompareOptions? = nil, locale: Locale = .current) { (self.options, self.locale) = (options?.intersection(.localizedSearch), locale.fixedForSearch) }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(options?.rawValue)
        hasher.combine(locale)
    }

    public func folded(_ text: some StringProtocol) -> String {
        let spelling = canonical(String(text))
        switch spelling {
        case _ where spelling.utf8Span.isKnownASCII: return spelling.lazy.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        default:
            let words = spelling.unicodeScalars.lazy.split(whereSeparator: \.properties.isWhitespace)
            return String(String.UnicodeScalarView(words.joined(separator: CollectionOfOne<Unicode.Scalar>(" "))))
        }
    }

    func traced(_ source: String) -> TracedText {
        var folded = String.UnicodeScalarView()
        var origins: [Range<String.Index>] = []
        var whitespace: Range<String.Index>?
        func append(_ scalar: Unicode.Scalar, from origin: Range<String.Index>) {
            folded.append(scalar)
            origins.append(origin)
        }
        func consume(_ scalar: Unicode.Scalar, from origin: Range<String.Index>) {
            switch scalar {
            case _ where scalar.properties.isWhitespace: whitespace = folded.isEmpty ? nil : (whitespace?.lowerBound ?? origin.lowerBound)..<origin.upperBound
            default:
                switch whitespace.take() {
                case let range?: append(" ", from: range)
                case nil: break
                }
                append(scalar, from: origin)
            }
        }
        source.lazy.chunked { first, second in first.isASCII && second.isASCII }.forEach { run in
            zip(canonical(String(run)), run.indices.cycled()).forEach { character, start in
                let origin = start..<run.index(after: start)
                character.unicodeScalars.forEach { consume($0, from: origin) }
            }
        }
        return TracedText(folded: String(folded), origins: origins)
    }

    private func canonical(_ text: String) -> String {
        let flags = options ?? .localizedSearch
        switch options {
        case nil where text.isASCII: return text.lowercased()
        case let options? where text.isASCII: return options.contains(.caseInsensitive) ? text.folding(options: .caseInsensitive, locale: locale) : text
        default: break
        }
        let forms = flags.subtracting(.diacriticInsensitive)
        let folded = forms.isEmpty ? text : text.folding(options: forms, locale: locale)
        let ignoringMarks = flags.contains(.diacriticInsensitive) && !folded.isASCII
        let value = ignoringMarks ? folded.folding(options: .diacriticInsensitive, locale: locale) : folded
        var bytes = value.utf8Span
        let composed = bytes.checkForNFC(quickCheck: true) ? value : value.precomposedStringWithCanonicalMapping
        let retained = composed.unicodeScalars.lazy.compactMap { scalar -> Unicode.Scalar? in
            switch scalar {
            case "\u{131}" where options == nil: "i"
            case _ where scalar.properties.isUnread: nil
            default: scalar
            }
        }
        return ignoringMarks && !composed.utf8Span.isKnownASCII ? String(String.UnicodeScalarView(retained)) : composed
    }
}

struct TracedText {
    let folded: String
    let origins: [Range<String.Index>]

    func sources(of ranges: RangeSet<String.Index>) -> [Range<String.Index>] {
        let scalars = folded.unicodeScalars
        let spans = ranges.ranges.lazy.reductions((end: scalars.startIndex, offsets: 0..<0)) { previous, range in
            let first = previous.offsets.upperBound + scalars.distance(from: previous.end, to: range.lowerBound)
            return (range.upperBound, first..<(first + scalars.distance(from: range.lowerBound, to: range.upperBound)))
        }
        var merged = RangeSet<String.Index>()
        spans.forEach { span in origins[span.offsets].forEach { merged.insert(contentsOf: $0) } }
        return Array(merged.ranges)
    }
}

struct FoldedCandidate: Sendable {
    struct Field: Sendable {
        let text: String
        let starts: [String.Index]
    }

    let title: Field
    let keywords: [Field]
    let subtitle: Field?
    let titleLetters: LetterSet
}

struct LetterSet: OptionSet, Sendable {
    let rawValue: UInt128

    init(rawValue: UInt128) { self.rawValue = rawValue }

    init(_ text: String) { rawValue = text.isASCII ? text.utf8.reduce(0) { bits, byte in bits | 1 &<< byte } : Self(text[...]).rawValue }

    init(_ characters: some Sequence<Character>) { rawValue = characters.reduce(0) { bits, character in bits | 1 &<< (character.asciiValue.map(Int.init) ?? character.hashValue) } }
}

final class WordBreaker {
    private let ideographLanguage: NLLanguage?
    private lazy var automatic = NLTokenizer(unit: .word)
    private lazy var localized = ideographLanguage.map { language in
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(language)
        return tokenizer
    }

    init(locale: Locale) { ideographLanguage = [.japanese, .hanSimplified, .hanTraditional].contains(locale.language.script) ? locale.naturalLanguage : nil }

    func field(_ text: String) -> FoldedCandidate.Field {
        let boundaries = text.lazy.split { !$0.isWordPart }.map(\.startIndex)
        switch text {
        case _ where text.isASCII: return .init(text: text, starts: Array(boundaries))
        default:
            let isIdeographic = ideographLanguage != nil && text.contains(where: \.isIdeographic) && !text.contains { $0.isLetter && !$0.isASCII && !$0.isIdeographic }
            let tokenizer = (isIdeographic ? localized : nil) ?? automatic
            tokenizer.string = text
            var starts = Set(boundaries)
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                switch range.lowerBound.samePosition(in: text) {
                case let start?: starts.insert(start)
                case nil: break
                }
                return true
            }
            return .init(text: text, starts: starts.sorted())
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Locale {
    public var fixedForSearch: Locale { self == .autoupdatingCurrent ? .current : self }

    var naturalLanguage: NLLanguage? {
        switch language.script {
        case .hanSimplified: .simplifiedChinese
        case .hanTraditional: .traditionalChinese
        default: language.languageCode.map { NLLanguage(rawValue: $0.identifier) }
        }
    }
}

extension Character {
    var isWordPart: Bool { isLetter || isNumber }

    fileprivate var isIdeographic: Bool { unicodeScalars.contains(where: \.properties.isIdeographic) }
}

extension String {
    fileprivate var isASCII: Bool {
        var bytes = utf8Span
        return bytes.checkForASCII()
    }
}

extension String.CompareOptions { public static let localizedSearch: Self = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive] }

extension Unicode.Scalar.Properties {
    fileprivate var isUnread: Bool {
        switch generalCategory {
        case .format where isJoinControl: isGraphemeExtend
        case .format: !isGraphemeExtend
        case .nonspacingMark where isDefaultIgnorableCodePoint: true
        default: (10...35).contains(canonicalCombiningClass.rawValue) || (Unicode.CanonicalCombiningClass.attachedBelowLeft ... .iotaSubscript).contains(canonicalCombiningClass)
        }
    }
}
