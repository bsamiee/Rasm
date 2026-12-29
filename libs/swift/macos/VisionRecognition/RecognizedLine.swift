internal import Algorithms
public import CoreGraphics
public import Foundation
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
    init(_ observation: RecognizedTextObservation, candidates limit: Int, in space: ImageSpace) {
        let candidates = observation.topCandidates(limit)
        let languages = observation.recognitionLanguages
        let text = candidates.first?.string ?? observation.transcript
        let words = candidates.first.map { candidate in text.words(language: languages.first?.minimalIdentifier).map { Word($0, of: candidate, confidence: nil, in: space) } }
        self.init(
            text: text, confidence: (candidates.first?.confidence ?? observation.confidence).finite, quad: space.quad(observation), words: words ?? [],
            alternatives: candidates.dropFirst().map { candidate in Word(candidate.string[...], of: candidate, confidence: candidate.confidence.finite, in: space) }, languages: languages,
            direction: observation.textDirection, isTitle: observation.isTitle, shouldWrapToNextLine: observation.shouldWrapToNextLine)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Float { fileprivate var finite: Self? { isFinite ? self : nil } }

extension String {
    fileprivate func words(language: String?) -> [Substring] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(language.map(NLLanguage.init(rawValue:)) ?? .undetermined)
        tokenizer.string = self
        let words = tokenizer.tokens(for: startIndex..<endIndex)
        let starts = chain(CollectionOfOne(startIndex), words.lazy.map(\.upperBound))
        let pieces = zip(starts, words).lazy.flatMap { start, word in chain(self[start..<word.lowerBound].split(whereSeparator: \.isWhitespace), CollectionOfOne(self[word])) }
        return Array(chain(pieces, self[(words.last?.upperBound ?? startIndex)...].split(whereSeparator: \.isWhitespace)))
    }
}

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
