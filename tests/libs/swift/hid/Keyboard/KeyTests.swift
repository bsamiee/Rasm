internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Keyboard

// --- [TESTS] ---------------------------------------------------------------------------

struct KeyTests {
    @Test(arguments: [(#""return""#, Key.special(.return)), (#""z""#, .character("z")), (#""\n""#, .character("\n")), (#""\t""#, .character("\t")), ("42", .code(42))]) func readsAStoredKey(
        stored: String, key: Key
    ) throws { expectNoDifference(try JSONDecoder().decode(Key.self, from: Data(stored.utf8)), key) }

    @Test(arguments: [#""ab""#, #""""#, "-1", "65536", "null"]) func refusesStoredTextThatNamesNoKey(stored: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Key.self, from: Data(stored.utf8)) }
    }

    @Test(arguments: [("\u{F700}", Key.special(.up)), ("\u{F708}", .special(.f5)), ("\u{F717}", .special(.f20)), ("\u{F728}", .special(.forwardDelete)), ("l", .character("l"))]) func readsTheCharacterAppKitGivesAFunctionKey(
        character: Character, key: Key
    ) { expectNoDifference(Key(character), key) }

    @Test func writesEqualChordsAsEqualBytes() throws {
        let chord = #"{"key":"k","modifiers":["command","shift","option","control"]}"#
        let written = try (0..<64).map { _ in
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return String(decoding: try encoder.encode(KeyChord(.character("k"), Set([Modifier.control, .option, .shift, .command]))), as: UTF8.self)
        }
        expectNoDifference(Set(written), [chord])
    }

    @Test(arguments: [
        (String(repeating: "a", count: 20), [String(repeating: "a", count: 20)]), (String(repeating: "a", count: 21), [String(repeating: "a", count: 20), "a"]),
        (String(repeating: "a", count: 19) + "😀", [String(repeating: "a", count: 19), "😀"]), ("", [])
    ]) func splitsTypedTextBetweenCharactersAtTwentyUnits(text: String, chunks: [String]) {
        expectNoDifference(Stroke.typing(text), chunks.map { chunk in Stroke(code: Key.unmappedCode, text: .unicode(chunk)) })
    }

    @Test func splitsACharacterLongerThanAStrokeBetweenItsScalars() {
        let family = Array(repeating: "😀", count: 11).joined(separator: "\u{200D}")
        let typed = Stroke.typing(family).compactMap { stroke in stroke.text?.unicode }
        expectNoDifference(typed.joined(), family)
        expectNoDifference(typed.filter { chunk in chunk.utf16.count > 20 }, [])
    }

    @Test func pressesTheKeysOfReturnAndTab() {
        let text = { (text: String) in Stroke(code: Key.unmappedCode, text: .unicode(text)) }
        expectNoDifference(Stroke.typing("a\tb\r\n\nc"), [text("a"), Stroke(code: 0x30), text("b"), Stroke(code: 0x24), Stroke(code: 0x24), text("c")])
    }

    @Test func findsAShortcutOnTheFirstLayoutThatTypesItsLetter() throws {
        let layouts = [["л": 40, "[": 33], ["k": 5, "[": 30]].map { (keys: [Character: CGKeyCode]) in { (character: Character, _: Set<Modifier>) in keys[character].map { code in Stroke(code: code) } }
        }
        let letters: [Character] = ["k", "[", "л"]
        let resolved = try letters.map { letter throws(KeyboardError) in try KeyChord(.character(letter), [.control]).shortcut(typedBy: layouts).keyCode }
        expectNoDifference(resolved, [5, 33, 40])
        #expect(throws: KeyboardError.self) { try KeyChord(.character("é"), [.control]).shortcut(typedBy: layouts) }
    }

    @Test func typesAnUnmappedCharacterAsTextAndRefusesItUnderAModifier() throws {
        expectNoDifference(try KeyChord(.character("é")).strokes(on: nil), [Stroke(code: Key.unmappedCode, text: .unicode("é"))])
        let chord = KeyChord(.character("é"), [.command, .shift])
        let refusal = try #require(throws: KeyboardError.self) { try chord.strokes(on: nil) }
        expectNoDifference(refusal[case: \.unmapped], chord)
    }
}

// --- [READS] ---------------------------------------------------------------------------

extension Stroke.Text {
    fileprivate var unicode: String? {
        switch self {
        case .unicode(let text): text
        case .deadKey: nil
        }
    }
}
