internal import CustomDump
internal import Encoding
internal import Foundation
internal import NaturalLanguage
internal import Testing
internal import Vision

@testable internal import VisionRecognition

// --- [TESTS] ---------------------------------------------------------------------------

struct RecognizedLineTests {
    private func ranges(_ spans: [Range<Int>], in text: String) -> [Range<String.Index>] {
        spans.map { span in text.index(text.startIndex, offsetBy: span.lowerBound)..<text.index(text.startIndex, offsetBy: span.upperBound) }
    }

    @Test(arguments: [("(Save),  now!", ["(", "Save", "),", "now", "!"]), ("…", ["…"]), ("", [])]) func aLineSplitsIntoItsWordsAndTheMarksBetweenThem(text: String, words: [String]) {
        let ranges = NLTokenizer(unit: .word).wordRanges(in: text, language: Locale.Language(identifier: "en"))
        expectNoDifference(text.mapWords(in: ranges) { word in String(word) }, words)
    }

    @Test func aRepeatedWordKeepsItsOwnPlace() {
        let text = "🙂 e\u{301} Save Save"
        let places = text.mapWords(in: ranges([4..<8, 9..<13], in: text)) { word in [word.startIndex, word.endIndex].map { index in text.utf8.distance(from: text.startIndex, to: index) } }
        expectNoDifference(places, [[0, 4], [5, 8], [9, 13], [14, 18]])
    }

    @Test func aWordThatFailsEndsItsLine() {
        let text = "(Save),  now!"
        var seen: [String] = []
        #expect(throws: CancellationError.self) {
            try text.mapWords(in: ranges([1..<5, 9..<12], in: text)) { word throws(CancellationError) -> String in
                seen.append(String(word))
                switch word {
                case "Save": throw CancellationError()
                default: return String(word)
                }
            }
        }
        expectNoDifference(seen, ["(", "Save"])
    }

    @Test(
        arguments: [
            (.rightToLeft, false, 0, ["alternatives", "confidence", "direction", "isTitle", "languages", "shouldWrapToNextLine", "text", "words"]),
            (nil, nil, nil, ["alternatives", "isTitle", "languages", "text", "words"])
        ] as [(RecognizedTextObservation.Direction?, Bool?, Float?, [String])]) func anEncodedLineLeavesOutWhatVisionDidNotSay(
            direction: RecognizedTextObservation.Direction?, wraps: Bool?, confidence: Float?, keys: [String]
        ) throws
    {
        let line = RecognizedLine(text: "Save", confidence: confidence, quad: nil, words: [], alternatives: [], languages: [], direction: direction, isTitle: false, shouldWrapToNextLine: wraps)
        let fields = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(line))
        expectNoDifference(fields.keys.sorted(), keys)
        expectNoDifference(fields["direction"], direction.map { _ in .string("rightToLeft") })
        expectNoDifference(fields["confidence"]?.double, confidence.map(Double.init))
    }
}
