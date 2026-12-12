import CoreGraphics
import CustomDump
import Encoding
import Foundation
@testable import Keyboard
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct KeyAndHotKeyTests {
    @Test func keyCodableRoundTripsSpecialCharacterAndRawKeyCode() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let samples: [Key] = [.special(.return), .character("z"), .character("\n"), .character("\t"), .code(42)]
        let data = try encoder.encode(samples)
        let decoded = try decoder.decode([Key].self, from: data)
        expectNoDifference(decoded, samples)

        let newlineDecoded = try decoder.decode(Key.self, from: Data(#""\n""#.utf8))
        expectNoDifference(newlineDecoded, .character("\n"))

        let tabDecoded = try decoder.decode(Key.self, from: Data(#""\t""#.utf8))
        expectNoDifference(tabDecoded, .character("\t"))

        #expect(throws: DecodingError.self) { _ = try decoder.decode(Key.self, from: Data(#""ab""#.utf8)) }
    }

    @Test func specialKeysRoundTripMenuGlyphCodes() {
        expectNoDifference(
            Key.Special.allCases.compactMap { special in special.codes.glyph.flatMap { glyph in Key.Special.glyphs[glyph] } }, Key.Special.allCases.filter { special in special.codes.glyph != nil })
        expectNoDifference(Key.Special.glyphs[-999], nil)
        expectNoDifference(Key.Special.globe.codes.key, 0xB3)
        expectNoDifference(Key.Special.f20.codes.key, 0x5A)
        expectNoDifference(Key.Special.capsLock.codes.key, 0x39)
        expectNoDifference(Key.Special.fn.codes.key, 0x3F)
        expectNoDifference(Key.Special.volumeUp.codes.key, 0x48)
        expectNoDifference(Key.Special.volumeDown.codes.key, 0x49)
        expectNoDifference(Key.Special.mute.codes.key, 0x4A)
        expectNoDifference(Set(Key.Special.allCases.map(\.codes.key)).count, Key.Special.allCases.count)
    }

    @Test func typingStrokesChunkAtTwentyUTF16UnitsAndSplitSpecialKeys() {
        let unicode = { (text: String) in Stroke(code: Key.unmappedCode, flags: [], text: .unicode(text)) }
        expectNoDifference(Stroke.typing(""), [])
        expectNoDifference(Stroke.typing("hello\tworld\r\n!"), [unicode("hello"), Key.Special.tab.stroke, unicode("world"), Key.Special.return.stroke, unicode("!")])

        let twentyOneASCII = String(repeating: "a", count: 21)
        expectNoDifference(Stroke.typing(twentyOneASCII), [unicode(String(repeating: "a", count: 20)), unicode("a")])

        let longEmojiCluster = String(repeating: "\u{1F600}\u{200D}", count: 10) + "\u{1F600}"
        let strokes = Stroke.typing(longEmojiCluster)
        let hasMultipleSegments = strokes.count >= 2
        #expect(hasMultipleSegments)
        let unitCounts: [Int] = strokes.compactMap { stroke in
            switch stroke.text {
            case .unicode(let text): text.utf16.count
            case .deadKey, nil: nil
            }
        }
        expectNoDifference(unitCounts.count, strokes.count)
        #expect(unitCounts.allSatisfy { count in count <= 20 })
    }

    @Test func keyStrokesRespectModifiersAndRejectUnmappedModifiedCharacters() throws {
        let direct = try KeyChord(.code(12), [.command]).strokes { _, _ in nil }
        expectNoDifference(direct, [Stroke(code: 12, flags: Modifier.command.key.flag, text: nil)])

        let mapped = try KeyChord(.character("a"), [.option]).strokes { _, _ in [Stroke(code: 0, flags: Modifier.option.key.flag, text: .unicode("å"))] }
        expectNoDifference(mapped, [Stroke(code: 0, flags: Modifier.option.key.flag, text: .unicode("å"))])

        let newlineWithModifier = try KeyChord(.character("\n"), [.command]).strokes { _, _ in nil }
        expectNoDifference(newlineWithModifier, [Stroke(code: Key.Special.return.codes.key, flags: Modifier.command.key.flag, text: nil)])

        let fallback = try KeyChord(.character("é")).strokes { _, _ in nil }
        expectNoDifference(fallback, [Stroke(code: Key.unmappedCode, flags: [], text: .unicode("é"))])

        let thrown = #expect(throws: DomainError<KeyboardReason>.self) { _ = try KeyChord(.character("é"), [.command, .shift]).strokes { _, _ in nil } }
        expectNoDifference(thrown?.subject, "command+shift+é")
        expectNoDifference(thrown?.reason, .absent)

        expectNoDifference(Modifier.byCode.count, 9)
        expectNoDifference(Modifier.function.layoutState, 0)
    }

    @Test func modifierMasksRoundTripLogicalAndSidedEventFlags() {
        let mask: ModifierMask = [.command, .shift, .option, .control, .function, .capsLock]
        expectNoDifference(ModifierMask(flags: mask.cgEventFlags), mask)
        expectNoDifference(ModifierMask(carbonModifiers: Int(mask.carbonModifiers)), mask)
        expectNoDifference(mask.modifiers, Set(Modifier.allCases))

        let sided: SidedModifierMask = [.leftCommand, .rightShift, .rightOption, .leftControl, .function]
        expectNoDifference(SidedModifierMask(flags: sided.cgEventFlags), sided)
        expectNoDifference(sided.logical, [.command, .shift, .option, .control, .function])
        expectNoDifference(SidedModifierMask(flags: SidedModifierMask.rightCommand.cgEventFlags), .rightCommand)
    }

    @Test func systemShortcutConvertsCarbonModifiersAndExtractsCGEvent() throws {
        let shortcut = SystemShortcut(keyCode: 49, modifiers: [.command, .shift])
        let roundTripped = SystemShortcut(keyCode: 49, modifierMask: ModifierMask(carbonModifiers: Int(shortcut.modifierMask.carbonModifiers)))
        expectNoDifference(roundTripped, shortcut)

        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        event.flags = [.maskCommand, .maskShift]
        expectNoDifference(event.systemShortcut, shortcut)
    }

    @Test @MainActor func globalHotKeySuspensionHoldsUntilEverySuspensionEnds() {
        withExtendedLifetime(GlobalHotKey.Suspension()) {
            #expect(GlobalHotKey.isSuspended)
            withExtendedLifetime(GlobalHotKey.Suspension()) { #expect(GlobalHotKey.isSuspended) }
            #expect(GlobalHotKey.isSuspended)
        }
        #expect(!GlobalHotKey.isSuspended)
    }
}
