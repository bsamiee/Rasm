package import Foundation
internal import NaturalLanguage

// --- [TYPES] ---------------------------------------------------------------------------

struct TextFolding: Equatable, Sendable {
    let options: String.CompareOptions
    let locale: Locale

    init(options: String.CompareOptions, locale: Locale) { (self.options, self.locale) = (options, locale.fixedForSearch) }

    func folded(_ text: some StringProtocol) -> String { text.isASCII ? canonical(text).split(whereSeparator: \.isWhitespace).joined(separator: " ") : normalized(String(text)) { _, _ in } }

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
                switch (character.isWhitespace, whitespace.take()) {
                case (true, let prior): whitespace = folded.isEmpty ? nil : (prior?.lowerBound ?? start)..<origin.upperBound
                case (false, let space?):
                    append(" ", from: space)
                    append(character, from: origin)
                case (false, nil): append(character, from: origin)
                }
            }
        }
        return folded
    }

    private func canonical(_ text: some StringProtocol) -> String {
        let folded = text.folding(options: options, locale: locale)
        return folded.isASCII ? folded : recomposed(folded)
    }

    private func recomposed(_ text: String) -> String {
        let widened = text.unicodeScalars.lazy.map { [options] scalar -> Unicode.Scalar in
            switch scalar {
            case "\u{FF9E}" where options.contains(.widthInsensitive): "\u{3099}"
            case "\u{FF9F}" where options.contains(.widthInsensitive): "\u{309A}"
            case "\u{131}" where options.contains(.diacriticInsensitive): "i"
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

    let source: String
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
        var starts: Set<String.Index> = []
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            switch range.lowerBound.samePosition(in: text) {
            case let start?: starts.insert(start)
            case nil: break
            }
            return true
        }
        return starts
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

extension StringProtocol { fileprivate var isASCII: Bool { utf8.allSatisfy(UTF8.isASCII) } }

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
