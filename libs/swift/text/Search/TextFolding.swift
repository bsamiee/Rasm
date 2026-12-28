internal import Algorithms
internal import Foundation
internal import NaturalLanguage

// --- [TYPES] ---------------------------------------------------------------------------

struct LetterSet: OptionSet, Sendable {
    let rawValue: UInt64

    init(rawValue: UInt64) { self.rawValue = rawValue }

    init(_ characters: some Sequence<Character>) { rawValue = characters.reduce(0) { bits, character in bits | 1 &<< (character.asciiValue ?? 0) } }
}

struct FoldedCandidate: Sendable {
    let source: String
    let title: String
    let keywords: [String]
    let subtitle: String
    let titleLetters: LetterSet
    let letters: LetterSet
}

struct TracedText {
    let folded: String
    let origins: [Range<String.Index>]

    func sources(of ranges: RangeSet<String.Index>) -> [Range<String.Index>] {
        let scalars = folded.unicodeScalars
        let matched = ranges.ranges.flatMap { range in
            origins.dropFirst(scalars.distance(from: scalars.startIndex, to: range.lowerBound)).prefix(scalars.distance(from: range.lowerBound, to: range.upperBound))
        }
        return Array(RangeSet(matched).ranges)
    }
}

struct TextFolding: Sendable {
    let options: String.CompareOptions
    let locale: Locale

    func folded(_ text: some StringProtocol) -> String {
        switch text.utf8.allSatisfy({ $0 < 128 }) {
        case true: canonical(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case false: String(normalized(String(text)).map(\.character))
        }
    }

    func folded(_ candidate: SearchableCandidate, title: String, subtitle: String? = nil) -> FoldedCandidate {
        let (keywords, subtitle) = (candidate.keywords.map(folded), subtitle ?? candidate.subtitle.map(folded) ?? "")
        let titleLetters = LetterSet(title)
        return FoldedCandidate(
            source: candidate.title, title: title, keywords: keywords, subtitle: subtitle, titleLetters: titleLetters, letters: titleLetters.union(LetterSet(chain(keywords.joined(), subtitle))))
    }

    func traced(_ source: String) -> TracedText {
        let units = normalized(source)
        return TracedText(folded: String(units.map(\.character)), origins: units.flatMap { unit in repeatElement(unit.origin, count: unit.character.unicodeScalars.count) })
    }

    private func normalized(_ source: String) -> [(character: Character, origin: Range<String.Index>)] {
        let letters = source.indices.flatMap { start in
            let origin = start..<source.index(after: start)
            return canonical(source[origin]).lazy.map { (character: $0, origin: origin) }
        }
        return letters.trimming(while: \.character.isWhitespace).chunked { first, second in first.character.isWhitespace && second.character.isWhitespace }.map { run in
            let (first, last) = (run[run.startIndex], run[run.index(before: run.endIndex)])
            return (first.character.isWhitespace ? " " : first.character, first.origin.lowerBound..<last.origin.upperBound)
        }
    }

    private func canonical(_ text: some StringProtocol) -> String {
        let folded = text.folding(options: options, locale: locale)
        return folded.utf8.allSatisfy { $0 < 128 } ? folded : withoutMarks(String(String.UnicodeScalarView(folded.unicodeScalars.map(widened))).precomposedStringWithCanonicalMapping)
    }

    private func widened(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch scalar {
        case "\u{FF9E}" where options.contains(.widthInsensitive): "\u{3099}"
        case "\u{FF9F}" where options.contains(.widthInsensitive): "\u{309A}"
        case "\u{131}" where options.contains(.diacriticInsensitive): "i"
        default: scalar
        }
    }

    private func withoutMarks(_ text: String) -> String { options.contains(.diacriticInsensitive) ? String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isUnread })) : text }
}

final class WordBreaker {
    private let ideographs: NLLanguage?
    private lazy var guessing = NLTokenizer(unit: .word)
    private lazy var stated = ideographs.map(NLTokenizer.init(language:))

    init(locale: Locale) { ideographs = [.japanese, .hanSimplified, .hanTraditional].contains(locale.language.script) ? locale.naturalLanguage : nil }

    func starts(in text: String) -> [String.Index] {
        let boundaries = text.indices.filter { index in text[index].isWordPart && (index == text.startIndex || !text[text.index(before: index)].isWordPart) }
        return text.utf8.allSatisfy { $0 < 128 } ? boundaries : Set(boundaries + tokens(in: text)).sorted()
    }

    private func tokens(in text: String) -> [String.Index] {
        let tokenizer = (text.contains(where: \.isIdeographic) && !text.contains { $0.isLetter && !$0.isASCII && !$0.isIdeographic } ? stated : nil) ?? guessing
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex).map(\.lowerBound)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String {
    func ranges(ofFolded phrase: String) -> some Sequence<Range<String.Index>> {
        let last = utf8.count - phrase.utf8.count
        return sequence(state: 0) { start in
            let (text, sought) = (utf8Span.span, phrase.utf8Span.span)
            return (start..<max(start, last + 1)).first { offset in sought.indices.allSatisfy { index in text[offset + index] == sought[index] } }.map { offset in
                start = offset + 1
                let lower = utf8.index(startIndex, offsetBy: offset)
                return lower..<utf8.index(lower, offsetBy: sought.count)
            }
        }.lazy.filter { range in range.lowerBound.samePosition(in: self) != nil && range.upperBound.samePosition(in: self) != nil }
    }
}

extension Unicode.Scalar.Properties {
    fileprivate var isUnread: Bool {
        let (points, diacritics): (ClosedRange<UInt8>, ClosedRange<UInt8>) = (10...35, 200...240)
        let place = canonicalCombiningClass.rawValue
        return generalCategory == .format || isVariationSelector || points.contains(place) || diacritics.contains(place)
    }
}

extension Character {
    var isWordPart: Bool { isLetter || isNumber }

    fileprivate var isIdeographic: Bool { unicodeScalars.contains(where: \.properties.isIdeographic) }
}

extension NLTokenizer {
    fileprivate convenience init(language: NLLanguage) {
        self.init(unit: .word)
        setLanguage(language)
    }
}

extension Locale {
    var naturalLanguage: NLLanguage? {
        switch language.script {
        case .hanSimplified: .simplifiedChinese
        case .hanTraditional: .traditionalChinese
        default: language.languageCode.map { NLLanguage(rawValue: $0.identifier) }
        }
    }
}
