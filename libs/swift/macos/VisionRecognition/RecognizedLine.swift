internal import Algorithms
public import CoreGraphics
public import Foundation
public import ImageIO
internal import NaturalLanguage
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecognitionQuad: Encodable, Equatable, Sendable {
    public let upperLeft: CGPoint
    public let upperRight: CGPoint
    public let lowerLeft: CGPoint
    public let lowerRight: CGPoint
}

public struct RecognizedLine: Encodable, Sendable {
    public struct Word: Encodable, Sendable {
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
    fileprivate init(_ candidate: RecognizedText, word: Substring? = nil, in space: ImageSpace) {
        let span = word ?? candidate.string[...]
        let box = span.isEmpty ? nil : candidate.boundingBox(for: span.startIndex..<span.endIndex)
        self.init(text: String(span), quad: box.flatMap(space.quad), confidence: word == nil ? candidate.confidence.finite : nil)
    }
}

extension RecognizedLine {
    init(_ observation: RecognizedTextObservation, by projection: TextProjection) throws(any Error) {
        try Task.checkCancellation()
        let space = projection.space
        let candidates = observation.topCandidates(projection.candidates)
        let best = candidates.first
        let languages = observation.recognitionLanguages
        let words = try best.map { candidate throws(any Error) -> [Word] in
            let text = candidate.string
            return try text.mapWords(in: projection.tokenizer.wordRanges(in: text, language: languages.first)) { span throws(any Error) in
                try Task.checkCancellation()
                return Word(candidate, word: span, in: space)
            }
        }
        self.init(
            text: best?.string ?? observation.transcript, confidence: (best?.confidence ?? observation.confidence).finite, quad: space.quad(observation), words: words ?? [],
            alternatives: candidates.dropFirst().map { Word($0, in: space) }, languages: languages, direction: observation.textDirection, isTitle: observation.isTitle,
            shouldWrapToNextLine: observation.shouldWrapToNextLine)
    }
}

struct TextProjection {
    let space: ImageSpace
    let candidates: Int
    let detectsData: Bool
    let tokenizer = NLTokenizer(unit: .word)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizeTextRequest {
    @concurrent public func lines(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil, maximumCandidateCount: Int = 1) async throws(RecognitionError) -> [RecognizedLine] {
        try await source.perform(self, orientation: orientation).lines(maximumCandidateCount: maximumCandidateCount)
    }
}

extension RecognitionSource.Output where Request == RecognizeTextRequest {
    @concurrent public func lines(maximumCandidateCount: Int = 1) async throws(RecognitionError) -> [RecognizedLine] { try project(candidates: maximumCandidateCount, RecognizedLine.init(_:by:)) }
}

extension NLTokenizer {
    func wordRanges(in text: String, language: Locale.Language?) -> [Range<String.Index>] {
        string = text
        setLanguage(language.map { NLLanguage(rawValue: $0.minimalIdentifier) } ?? .undetermined)
        return tokens(for: text.startIndex..<text.endIndex)
    }
}

extension String {
    func mapWords<Value, Failure: Error>(in ranges: [Range<String.Index>], _ transform: (Substring) throws(Failure) -> Value) throws(Failure) -> [Value] {
        let starts = chain(CollectionOfOne(startIndex), ranges.lazy.map(\.upperBound))
        let pieces = zip(starts, ranges).lazy.flatMap { start, word in chain(self[start..<word.lowerBound].split(whereSeparator: \.isWhitespace), CollectionOfOne(self[word])) }
        return try chain(pieces, self[(ranges.last?.upperBound ?? startIndex)...].split(whereSeparator: \.isWhitespace)).map(transform)
    }
}

extension Float { var finite: Self? { isFinite ? self : nil } }

// --- [ENCODING] ------------------------------------------------------------------------

extension KeyedEncodingContainer {
    fileprivate mutating func encode(_ languages: [Locale.Language], forKey key: Key) throws(any Error) { try encode(languages.map(\.minimalIdentifier), forKey: key) }

    fileprivate mutating func encodeIfPresent(_ direction: RecognizedTextObservation.Direction?, forKey key: Key) throws(any Error) {
        let name: String? =
            switch direction {
            case .leftToRight: "leftToRight"
            case .rightToLeft: "rightToLeft"
            case .topToBottom: "topToBottom"
            case nil: nil
            @unknown default: nil
            }
        try encodeIfPresent(name, forKey: key)
    }
}
