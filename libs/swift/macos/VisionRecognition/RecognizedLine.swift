public import CoreGraphics
internal import NaturalLanguage
internal import Vision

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
    public let languages: [String]
    public let direction: String?
    public let isTitle: Bool
    public let shouldWrapToNextLine: Bool?
}

extension RecognizedLine.Word {
    init(_ observation: RecognizedTextObservation, in space: ImageSpace) { self.init(text: observation.transcript, quad: space.quad(observation), confidence: observation.confidence.finite) }
}

extension RecognizedLine {
    init(_ observation: RecognizedTextObservation, candidates limit: Int, in space: ImageSpace, words recognized: [RecognizedTextObservation] = []) {
        let candidates = observation.topCandidates(limit)
        let confidence = (candidates.first?.confidence ?? observation.confidence).finite
        let box = observation.boundingBox.cgRect
        let words = recognized.filter { word in box.contains(CGPoint(x: word.boundingBox.cgRect.midX, y: word.boundingBox.cgRect.midY)) }.map { word in Word(word, in: space) }
        let split = candidates.prefix(words.isEmpty ? 1 : 0).flatMap { candidate in
            candidate.string.wordRanges.map { range in Word(text: String(candidate.string[range]), quad: candidate.boundingBox(for: range).flatMap(space.quad), confidence: confidence) }
        }
        self.init(
            text: observation.transcript, confidence: confidence, quad: space.quad(observation), words: words + split,
            alternatives: candidates.dropFirst().map { candidate in Word(text: candidate.string, quad: nil, confidence: candidate.confidence.finite) },
            languages: observation.recognitionLanguages.map(\.minimalIdentifier), direction: observation.textDirection.map { direction in String(describing: direction) }, isTitle: observation.isTitle,
            shouldWrapToNextLine: observation.shouldWrapToNextLine)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Float { fileprivate var finite: Self? { isFinite ? self : nil } }

extension String {
    fileprivate var wordRanges: [Range<Index>] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = self
        let words = tokenizer.tokens(for: startIndex..<endIndex)
        let gaps = zip([startIndex] + words.map(\.upperBound), words.map(\.lowerBound) + [endIndex])
        let symbols = gaps.flatMap { lower, upper in self[lower..<upper].split(whereSeparator: \.isWhitespace).map { symbol in symbol.startIndex..<symbol.endIndex } }
        return (words + symbols).sorted { left, right in left.lowerBound < right.lowerBound }
    }
}
