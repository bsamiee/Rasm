internal import Algorithms
public import DataDetection
public import Foundation
public import ImageIO
internal import NaturalLanguage
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecognizedLine: Encodable, Hashable, Sendable {
    public struct Word: Encodable, Hashable, Sendable {
        public let text: String
        public let quad: RecognitionQuad?
        public let confidence: Float?
    }

    public let text: String
    public let confidence: Float?
    public let quad: RecognitionQuad?
    public let words: [Word]
    public let alternatives: [Word]
    public let languages: [Locale.Language]
    public let direction: RecognizedTextObservation.Direction?
    public let isTitle: Bool
    public let shouldWrapToNextLine: Bool?
}

extension RecognizedLine.Word {
    fileprivate init(_ candidate: RecognizedText, span: Substring? = nil, in space: ImageSpace) throws(any Error) {
        try Task.checkCancellation()
        let value = span ?? candidate.string[...]
        self.init(text: String(value), quad: space.quad(for: value.startIndex..<value.endIndex, in: candidate), confidence: span == nil ? candidate.confidence.finite : nil)
    }
}

final class TextProjection {
    let space: ImageSpace
    private let candidateCount: Int
    private lazy var tokenizer = NLTokenizer(unit: .word)

    init(in space: ImageSpace, candidates: Int) { (self.space, candidateCount) = (space, RecognizedTextObservation.candidateCount(candidates)) }

    func line(_ observation: RecognizedTextObservation) throws(any Error) -> RecognizedLine {
        try Task.checkCancellation()
        let candidates = observation.topCandidates(candidateCount)
        let best = candidates.first
        let text = best?.string ?? observation.transcript
        let languages = observation.recognitionLanguages
        let words = try best.map { candidate throws(any Error) -> [RecognizedLine.Word] in
            let ranges = tokenizer.wordRanges(in: text, language: languages.first)
            return try text.mapWords(in: ranges) { span throws(any Error) in try RecognizedLine.Word(candidate, span: span, in: space) }
        }
        let alternatives = try candidates.dropFirst().map { candidate throws(any Error) in try RecognizedLine.Word(candidate, in: space) }
        return RecognizedLine(
            text: text, confidence: (best?.confidence ?? observation.confidence).finite, quad: space.quad(observation), words: words ?? [], alternatives: alternatives, languages: languages,
            direction: observation.textDirection, isTitle: observation.isTitle, shouldWrapToNextLine: observation.shouldWrapToNextLine)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizeTextRequest {
    @concurrent public func lines(
        in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil, maximumCandidateCount: Int = RecognizedTextObservation.candidateCountRange.lowerBound
    ) async throws(RecognitionError) -> [RecognizedLine] { try await source.perform(self, orientation: orientation).lines(maximumCandidateCount: maximumCandidateCount) }
}

extension RecognitionSource.Output where Request == RecognizeTextRequest {
    @concurrent public func lines(maximumCandidateCount: Int = RecognizedTextObservation.candidateCountRange.lowerBound) async throws(RecognitionError) -> [RecognizedLine] {
        try project(TextProjection(in: imageSpace, candidates: maximumCandidateCount).line)
    }
}

extension RecognizedText {
    public func dataDetectorMatches(
        _ types: DataDetector.MatchType = .all, options: DataDetector.Options = .init(), in space: ImageSpace
    ) -> some AsyncSequence<(match: DataDetector.Match, quad: RecognitionQuad?), Never> {
        string.dataDetectorMatches(types, options: options).map { match in (match: match, quad: match.range.flatMap { space.quad(for: $0, in: self) }) }
    }
}

extension NLTokenizer {
    func wordRanges(in text: String, language: Locale.Language?) -> [Range<String.Index>] {
        string = text
        let hint = language.flatMap { $0.identifiedCode == nil ? nil : NLLanguage(rawValue: $0.minimalIdentifier) }
        setLanguage(hint ?? .undetermined)
        return tokens(for: text.startIndex..<text.endIndex)
    }
}

extension String {
    func mapWords<Value, Failure: Error>(in ranges: [Range<String.Index>], _ transform: (Substring) throws(Failure) -> Value) throws(Failure) -> [Value] {
        func marks(in gap: Range<Index>) -> SplitCollection<Substring> { self[gap].lazy.split(whereSeparator: \.isWhitespace) }

        let starts = chain(CollectionOfOne(startIndex), ranges.lazy.map(\.upperBound))
        let pieces = zip(starts, ranges).lazy.flatMap { start, word in
            let preceding = marks(in: start..<word.lowerBound)
            return chain(preceding, CollectionOfOne(self[word]))
        }
        let trailing = marks(in: (ranges.last?.upperBound ?? startIndex)..<endIndex)
        return try chain(pieces, trailing).map(transform)
    }
}

extension Float { var finite: Self? { isFinite ? self : nil } }

// --- [ENCODING] ------------------------------------------------------------------------

extension KeyedEncodingContainer {
    fileprivate mutating func encode(_ languages: [Locale.Language], forKey key: Key) throws(any Error) { try encode(languages.map(\.minimalIdentifier), forKey: key) }

    fileprivate mutating func encodeIfPresent(_ direction: RecognizedTextObservation.Direction?, forKey key: Key) throws(any Error) {
        let name = direction.map { value in
            switch value {
            case .leftToRight: "leftToRight"
            case .rightToLeft: "rightToLeft"
            case .topToBottom: "topToBottom"
            @unknown default: String(describing: value)
            }
        }
        try encodeIfPresent(name, forKey: key)
    }
}
