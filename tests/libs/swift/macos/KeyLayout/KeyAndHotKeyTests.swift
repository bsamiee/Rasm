import CoreGraphics
import CustomDump
import Foundation
import KeyLayout
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct KeyAndHotKeyTests {
    @Test
    func keyCodableRoundTripsSpecialCharacterAndRawKeyCode() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let samples: [Key] = [.special(.return), .character("z"), .code(42)]
        let data = try encoder.encode(samples)
        let decoded = try decoder.decode([Key].self, from: data)
        expectNoDifference(decoded, samples)

        let newlineDecoded = try decoder.decode(Key.self, from: Data(#""\n""#.utf8))
        expectNoDifference(newlineDecoded, .special(.return))

        let tabDecoded = try decoder.decode(Key.self, from: Data(#""\t""#.utf8))
        expectNoDifference(tabDecoded, .special(.tab))

        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(Key.self, from: Data(#""ab""#.utf8))
        }
    }

    @Test
    func specialKeysRoundTripMenuGlyphCodes() {
        for special in Key.Special.allCases {
            expectNoDifference(Key.Special(glyph: special.codes.glyph), special)
        }
        expectNoDifference(Key.Special(glyph: -999), nil)
    }

    @Test
    func unicodeInputSegmentsChunkAtTwentyUTF16UnitsAndSplitSpecialKeys() {
        expectNoDifference("".unicodeInputSegments(), [])
        expectNoDifference("hello\tworld\r\n!".unicodeInputSegments(), [.unicode("hello"), .special(.tab), .unicode("world"), .special(.return), .unicode("!")])

        let twentyOneASCII = String(repeating: "a", count: 21)
        expectNoDifference(twentyOneASCII.unicodeInputSegments(), [.unicode(String(repeating: "a", count: 20)), .unicode("a")])

        let longEmojiCluster = String(repeating: "\u{1F600}\u{200D}", count: 10) + "\u{1F600}"
        let segments = longEmojiCluster.unicodeInputSegments()
        let hasMultipleSegments = segments.count >= 2
        #expect(hasMultipleSegments)
        for segment in segments {
            if case .unicode(let text) = segment {
                let withinBound = text.utf16.count <= 20
                #expect(withinBound)
            }
        }
    }

    @Test
    func keyStrokesRespectModifiersAndRejectUnmappedModifiedCharacters() throws {
        let direct = try Key.code(12).strokes(holding: [.command]) { _, _ in nil }
        expectNoDifference(direct, [Stroke(code: 12, flags: Modifier.command.key.flag, text: nil)])

        let mapped = try Key.character("a").strokes(holding: [.option]) { _, _ in
            [Stroke(code: 0, flags: Modifier.option.key.flag, text: .unicode("å"))]
        }
        expectNoDifference(mapped, [Stroke(code: 0, flags: Modifier.option.key.flag, text: .unicode("å"))])

        let newlineWithModifier = try Key.character("\n").strokes(holding: [.command]) { _, _ in nil }
        expectNoDifference(
            newlineWithModifier,
            [Stroke(code: Key.Special.return.codes.key, flags: Modifier.command.key.flag, text: nil)],
        )

        let fallback = try Key.character("é").strokes(holding: []) { _, _ in nil }
        expectNoDifference(fallback, [Stroke(code: Key.unmappedCode, flags: [], text: .unicode("é"))])

        let thrown = #expect(throws: KeyLayoutError.self) {
            _ = try Key.character("é").strokes(holding: [.command, .shift]) { _, _ in nil }
        }
        expectNoDifference(thrown?.subject, "command+shift+é")
        expectNoDifference(thrown?.reason, .absent)

        expectNoDifference(Modifier.byCode.count, Modifier.allCases.count)
    }

    @Test
    func systemShortcutConvertsCarbonModifiersAndExtractsCGEvent() throws {
        let shortcut = SystemShortcut(keyCode: 49, modifiers: [.command, .shift])
        let roundTripped = SystemShortcut(keyCode: 49, carbonModifiers: Int(shortcut.carbonModifiers))
        expectNoDifference(roundTripped, shortcut)

        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        event.flags = [.maskCommand, .maskShift]
        expectNoDifference(SystemShortcut(event: event), shortcut)
    }

    @Test
    @MainActor
    func globalHotKeySuspensionTogglesStateCleanly() {
        let original = GlobalHotKey.isSuspended
        defer { GlobalHotKey.isSuspended = original }
        GlobalHotKey.isSuspended = true
        let suspended = GlobalHotKey.isSuspended
        #expect(suspended)
        GlobalHotKey.isSuspended = false
        let resumed = GlobalHotKey.isSuspended
        #expect(!resumed)
    }
}
