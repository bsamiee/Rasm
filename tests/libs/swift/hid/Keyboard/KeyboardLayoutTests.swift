import Carbon.HIToolbox
import CasePathsCore
import CoreGraphics
import CoreServices.CarbonCore
import CustomDump
import Foundation
import Keyboard
import TestSupport
import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct KeyboardLayoutTests {
    @Test func rejectsEveryTruncatedPrefix() {
        let data = KeyboardLayoutFixture.ansi.data
        data.indices.forEach { length in
            #expect(throws: DecodingError.self, "Retained \(length) of \(data.count) bytes") { try KeyboardLayout(data: data.prefix(length), keyboardType: KeyboardLayoutFixture.ansiKeyboardType) }
        }
    }

    @Test func rejectsCorruptLayoutTables() {
        KeyboardLayoutFixture.ansi.corruptions.forEach { field, data in
            #expect(throws: DecodingError.self, "Corrupted \(field)") { try KeyboardLayout(data: data, keyboardType: KeyboardLayoutFixture.ansiKeyboardType) }
        }
    }

    @Test func translatesHardwareKeysAndFindsPhysicalStrokes() throws {
        let data = KeyboardLayoutFixture.ansi.data
        let ansi = KeyboardLayoutFixture.ansiKeyboardType
        let layout = try KeyboardLayout(data: data, keyboardType: ansi)
        let fallback = try KeyboardLayout(data: data, keyboardType: 0)
        let direct: [(key: Int, modifiers: ModifierMask, carbon: Int, layout: KeyboardLayout, text: String)] = [
            (kVK_ANSI_A, [], 0, layout, "a"), (kVK_ANSI_A, .shift, shiftKey, layout, "A"), (kVK_ANSI_A, [], 0, fallback, "α"), (kVK_ANSI_A, [.shift, .control], shiftKey | controlKey, layout, "a"),
            (kVK_ANSI_X, .option, optionKey, layout, "👩‍💻"), (kVK_ANSI_Q, .option, optionKey, layout, "€b"), (kVK_ANSI_A, [.shift, .option], shiftKey | optionKey, layout, "")
        ]
        try direct.forEach { key, modifiers, carbon, selected, text in
            let source = "Key \(key), Carbon modifiers \(carbon), keyboard type \(selected.keyboardType)"
            let native = Self.nativeTranslation(data, key: key, carbon: carbon, keyboardType: selected.keyboardType)
            #expect(native.status == noErr, "\(source)")
            #expect(native.text == text, "\(source)")
            let translated = try #require(try selected.translate(CGKeyCode(key), modifiers: modifiers), "\(source)")
            #expect(translated.text == text, "\(source)")
            expectNoDifference(translated.deadKey, nil, "\(source)")
        }

        let a = CGKeyCode(kVK_ANSI_A)
        let e = CGKeyCode(kVK_ANSI_E)
        let graveKey = CGKeyCode(kVK_ANSI_Grave)
        let x = CGKeyCode(kVK_ANSI_X)
        let started = try #require(try layout.translate(e, modifiers: .option))
        #expect(started.text.isEmpty)
        let acute = try #require(started.deadKey)
        let continued = try #require(try layout.translate(graveKey, modifiers: .option, after: acute))
        #expect(continued.text.isEmpty)
        let stacked = try #require(continued.deadKey)

        let composed = try #require(try layout.translate(a, after: stacked))
        let composedMatches = composed.text.utf16.elementsEqual("a\u{0300}\u{0301}".utf16)
        #expect(composedMatches)
        expectNoDifference(composed.deadKey, nil)
        let terminated = try #require(try layout.translate(x, after: acute))
        #expect(terminated.text == "´x")
        expectNoDifference(terminated.deadKey, nil)
        let refused = try #require(throws: KeyboardError.self) { try fallback.translate(a, after: acute) }
        #expect(refused.reason[case: \.mismatchedDeadKey] != nil)
        #expect(try layout.translate(.max) == nil)

        let option = Modifier.option.key.flag
        let shift = Modifier.shift.key.flag
        let strokes: [(character: Character, expected: [Stroke]?)] = [
            ("a", [Stroke(code: a, flags: [], text: .unicode("a"))]), ("A", [Stroke(code: a, flags: shift, text: .unicode("A"))]),
            ("é", [Stroke(code: e, flags: option, text: .deadKey), Stroke(code: e, flags: [], text: .unicode("é"))]),
            ("à", [Stroke(code: graveKey, flags: option, text: .deadKey), Stroke(code: a, flags: [], text: .unicode("à"))]), ("👩‍💻", [Stroke(code: x, flags: option, text: .unicode("👩‍💻"))]),
            (
                "a\u{0300}\u{0301}",
                [Stroke(code: e, flags: option, text: .deadKey), Stroke(code: graveKey, flags: option, text: .deadKey), Stroke(code: a, flags: [], text: .unicode("a\u{0300}\u{0301}"))]
            ), ("€", nil)
        ]
        strokes.forEach { character, expected in expectNoDifference(layout.strokes(typing: character), expected, "Typing \(character.debugDescription)") }
        expectNoDifference(layout.strokes(typing: "A", holding: [.command, .shift]), [Stroke(code: CGKeyCode(kVK_ANSI_Q), flags: Modifier.command.key.flag.union(shift), text: .unicode("A"))])
    }

    private static func nativeTranslation(_ data: Data, key: Int, carbon: Int, keyboardType: UInt32) -> (status: OSStatus, text: String) {
        unsafe data.withUnsafeBytes { bytes in
            withUnsafeTemporaryAllocation(byteCount: bytes.count, alignment: MemoryLayout<UCKeyboardLayout>.alignment) { (resource: UnsafeMutableRawBufferPointer) in
                unsafe resource.copyMemory(from: bytes)
                let layout = unsafe resource.baseAddress?.bindMemory(to: UCKeyboardLayout.self, capacity: 1)
                return withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { output in
                    var state: UInt32 = 0
                    var length = 0
                    let status = unsafe UCKeyTranslate(layout, UInt16(key), UInt16(kUCKeyActionDown), UInt32(carbon >> 8), keyboardType, 0, &state, output.count, &length, output.baseAddress)
                    return switch status {
                    case noErr where (0...output.count).contains(length): (status, unsafe String(decoding: output.prefix(length), as: UTF16.self))
                    case noErr: (OSStatus(paramErr), "")
                    default: (status, "")
                    }
                }
            }
        }
    }
}
