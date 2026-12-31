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
    init(_ observation: RecognizedTextObservation, in space: ImageSpace) { self.init(text: observation.transcript, quad: space.quad(observation), confidence: observation.confidence.finite) }

    fileprivate init(_ span: Substring, of candidate: RecognizedText, confidence: Float?, in space: ImageSpace) {
        let box = span.isEmpty ? nil : candidate.boundingBox(for: span.startIndex..<span.endIndex)
        self.init(text: String(span), quad: box.flatMap(space.quad), confidence: confidence)
    }
}

extension RecognizedLine {
    init(_ observation: RecognizedTextObservation, by projection: TextProjection) throws(any Error) {
        try Task.checkCancellation()
        let space = projection.space
        let candidates = observation.topCandidates(projection.candidates)
        let languages = observation.recognitionLanguages
        let words = try candidates.first.map { candidate throws(any Error) -> [Word] in
            let text = candidate.string
            return try text.mapWords(in: projection.tokenizer.wordRanges(in: text, language: languages.first)) { span throws(any Error) in
                try Task.checkCancellation()
                return Word(span, of: candidate, confidence: nil, in: space)
            }
        }
        self.init(
            text: candidates.first?.string ?? observation.transcript, confidence: (candidates.first?.confidence ?? observation.confidence).finite, quad: space.quad(observation), words: words ?? [],
            alternatives: candidates.dropFirst().map { candidate in Word(candidate.string[...], of: candidate, confidence: candidate.confidence.finite, in: space) }, languages: languages,
            direction: observation.textDirection, isTitle: observation.isTitle, shouldWrapToNextLine: observation.shouldWrapToNextLine)
    }
}

struct TextProjection {
    let space: ImageSpace
    let candidates: Int
    let detectsData: Bool
    let tokenizer: NLTokenizer
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizeTextRequest {
    @concurrent public func lines(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil, maximumCandidateCount: Int = 1) async throws(RecognitionError) -> [RecognizedLine] {
        try await source.perform(self, orientation: orientation).lines(maximumCandidateCount: maximumCandidateCount)
    }
}

extension RecognitionSource.Output where Request == RecognizeTextRequest {
    @concurrent public func lines(maximumCandidateCount: Int = 1) async throws(RecognitionError) -> [RecognizedLine] {
        try project(candidates: maximumCandidateCount) { line, projection in try RecognizedLine(line, by: projection) }
    }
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

extension RecognizedLine {
    public func encode(to encoder: any Encoder) throws(any Error) {
        enum CodingKeys: CodingKey {
            case text
            case confidence
            case quad
            case words
            case alternatives
            case languages
            case direction
            case isTitle
            case shouldWrapToNextLine
        }
        let writing: String? = direction.flatMap { direction in
            switch direction {
            case .leftToRight: "leftToRight"
            case .rightToLeft: "rightToLeft"
            case .topToBottom: "topToBottom"
            @unknown default: nil
            }
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(text, forKey: .text)
        try fields.encodeIfPresent(confidence, forKey: .confidence)
        try fields.encodeIfPresent(quad, forKey: .quad)
        try fields.encode(words, forKey: .words)
        try fields.encode(alternatives, forKey: .alternatives)
        try fields.encode(languages.map(\.minimalIdentifier), forKey: .languages)
        try fields.encodeIfPresent(writing, forKey: .direction)
        try fields.encode(isTitle, forKey: .isTitle)
        try fields.encodeIfPresent(shouldWrapToNextLine, forKey: .shouldWrapToNextLine)
    }
}
