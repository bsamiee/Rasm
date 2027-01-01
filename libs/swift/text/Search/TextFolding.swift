public import Foundation
internal import NaturalLanguage

// --- [TYPES] ---------------------------------------------------------------------------

struct TextFolding: Equatable, Sendable {
    private let requested: String.CompareOptions?
    let locale: Locale

    init(options: String.CompareOptions?, locale: Locale) { (requested, self.locale) = (options, locale.fixedForSearch) }

    private var options: String.CompareOptions { requested ?? .localizedSearch }

    func folded(_ text: String) -> String { text.isASCII ? canonical(text).split(whereSeparator: \.isWhitespace).joined(separator: " ") : normalized(text) { _, _ in } }

    func traced(_ source: String) -> TracedText {
        var origins: [Range<String.Index>] = []
        let folded = normalized(source) { character, origin in origins.append(contentsOf: repeatElement(origin, count: character.unicodeScalars.count)) }
        return TracedText(folded: folded, origins: origins)
    }

    private func normalized(_ source: String, recording record: (Character, Range<String.Index>) -> Void) -> String {
        var folded = ""
        var whitespace: Range<String.Index>?
        func append(_ character: Character, from origin: Range<String.Index>) {
            folded.append(character)
            record(character, origin)
        }
        source.indices.forEach { start in
            let origin = start..<source.index(after: start)
            canonical(source[origin]).forEach { character in
                switch character {
                case _ where character.isWhitespace: whitespace = folded.isEmpty ? nil : (whitespace?.lowerBound ?? start)..<origin.upperBound
                default:
                    whitespace.take().map { append(" ", from: $0) }
                    append(character, from: origin)
                }
            }
        }
        return folded
    }

    private func canonical(_ text: some StringProtocol) -> String {
        let separateMarks = requested?.contains([.caseInsensitive, .diacriticInsensitive]) == true
        let folded = text.folding(options: separateMarks ? options.subtracting(.diacriticInsensitive) : options, locale: locale)
        let result = separateMarks && !folded.isASCII ? folded.folding(options: .diacriticInsensitive, locale: locale) : folded
        return result.isASCII ? result : recomposed(result)
    }

    private func recomposed(_ text: String) -> String {
        let widened = text.unicodeScalars.lazy.map { [options, requested] scalar -> Unicode.Scalar in
            switch scalar {
            case "\u{FF9E}" where options.contains(.widthInsensitive): "\u{3099}"
            case "\u{FF9F}" where options.contains(.widthInsensitive): "\u{309A}"
            case "\u{131}" where requested == nil: "i"
            default: scalar
            }
        }
        let composed = String(String.UnicodeScalarView(widened)).precomposedStringWithCanonicalMapping
        return options.contains(.diacriticInsensitive) ? String(composed.unicodeScalars.filter { !$0.properties.isUnread }) : composed
    }
}

struct TracedText {
    let folded: String
    let origins: [Range<String.Index>]

    func sources(of ranges: RangeSet<String.Index>) -> [Range<String.Index>] {
        let scalars = folded.unicodeScalars
        var (cursor, offset) = (scalars.startIndex, origins.startIndex)
        let sources = ranges.ranges.reduce(into: RangeSet<String.Index>()) { sources, range in
            let first = offset + scalars.distance(from: cursor, to: range.lowerBound)
            let end = first + scalars.distance(from: range.lowerBound, to: range.upperBound)
            origins[first..<end].forEach { sources.insert(contentsOf: $0) }
            (cursor, offset) = (range.upperBound, end)
        }
        return Array(sources.ranges)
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
    let rawValue: UInt64

    init(rawValue: UInt64) { self.rawValue = rawValue }
    init(_ characters: some Sequence<Character>) { rawValue = characters.reduce(0) { bits, character in bits | 1 &<< (character.asciiValue ?? 0) } }
}

final class WordBreaker {
    private let ideographs: NLLanguage?
    private lazy var guessing = NLTokenizer(unit: .word)
    private lazy var stated = ideographs.map(NLTokenizer.init(language:))

    init(locale: Locale) { ideographs = [.japanese, .hanSimplified, .hanTraditional].contains(locale.language.script) ? locale.naturalLanguage : nil }

    func field(_ text: String) -> FoldedCandidate.Field {
        let boundaries = text.indices.filter { index in text[index].isWordPart && (index == text.startIndex || !text[text.index(before: index)].isWordPart) }
        return FoldedCandidate.Field(text: text, starts: text.isASCII ? boundaries : tokenStarts(in: text).union(boundaries).sorted())
    }

    private func tokenStarts(in text: String) -> Set<String.Index> {
        let isIdeographic = ideographs != nil && text.contains(where: \.isIdeographic) && !text.contains { $0.isLetter && !$0.isASCII && !$0.isIdeographic }
        let tokenizer = (isIdeographic ? stated : nil) ?? guessing
        tokenizer.string = text
        return Set(tokenizer.tokens(for: text.startIndex..<text.endIndex).lazy.compactMap { $0.lowerBound.samePosition(in: text) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Locale {
    package var fixedForSearch: Locale { self == .autoupdatingCurrent ? .current : self }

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

extension String { fileprivate var isASCII: Bool { isContiguousUTF8 && utf8Span.isKnownASCII || utf8.allSatisfy(UTF8.isASCII) } }

extension String.CompareOptions { public static let localizedSearch: Self = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive] }

extension Unicode.Scalar.Properties {
    fileprivate var isUnread: Bool {
        generalCategory == .format || isVariationSelector || (10...35).contains(canonicalCombiningClass.rawValue)
            || (Unicode.CanonicalCombiningClass.attachedBelowLeft ... .iotaSubscript).contains(canonicalCombiningClass)
    }
}

extension NLTokenizer {
    fileprivate convenience init(language: NLLanguage) {
        self.init(unit: .word)
        setLanguage(language)
    }
}
