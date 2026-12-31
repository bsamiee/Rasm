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

    @Test(arguments: [("(Save),  now!", [1..<5, 9..<12], ["(", "Save", "),", "now", "!"]), ("…", [], ["…"]), ("", [], []), ("   ", [], []), ("東京タワー 入口", [], ["東京タワー", "入口"])])
    func aLineSplitsIntoItsWordsAndTheMarksBetweenThem(text: String, spans: [Range<Int>], words: [String]) {
        expectNoDifference(text.mapWords(in: ranges(spans, in: text)) { word in String(word) }, words)
    }

    @Test func aTokenizerReplacesItsPreviousTextAndLanguage() {
        let tokenizer = NLTokenizer(unit: .word)
        let text = "(Save),  now!"
        expectNoDifference(tokenizer.wordRanges(in: text, language: Locale.Language(identifier: "en")), ranges([1..<5, 9..<12], in: text))
        expectNoDifference(tokenizer.wordRanges(in: "", language: nil), [])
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
        arguments: [(.rightToLeft, false, 0, ["direction": JSONValue.string("rightToLeft"), "confidence": .integer(0), "shouldWrapToNextLine": .bool(false)]), (nil, nil, nil, [:])]
            as [(RecognizedTextObservation.Direction?, Bool?, Float?, [String: JSONValue])]) func anEncodedLineLeavesOutWhatVisionDidNotSay(
            direction: RecognizedTextObservation.Direction?, wraps: Bool?, confidence: Float?, extras: [String: JSONValue]
        )
    {
        let alternatives = ["Safe", "Sage"].map { text in RecognizedLine.Word(text: text, quad: nil, confidence: 0.5) }
        let line = RecognizedLine(
            text: "Save", confidence: confidence, quad: nil, words: [.init(text: "Save", quad: nil, confidence: nil)], alternatives: alternatives, languages: [], direction: direction, isTitle: true,
            shouldWrapToNextLine: wraps)
        let fields: [String: JSONValue] = [
            "text": .string("Save"), "languages": .array([]), "isTitle": .bool(true), "words": .array([.object(["text": .string("Save")])]),
            "alternatives": .array([.object(["text": .string("Safe"), "confidence": .number(0.5)]), .object(["text": .string("Sage"), "confidence": .number(0.5)])])
        ]
        expectNoDifference(try JSONValue(encoding: line), .object(fields.merging(extras) { current, _ in current }))
    }
}
