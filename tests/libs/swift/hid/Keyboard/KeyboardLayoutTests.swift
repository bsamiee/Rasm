internal import Carbon.HIToolbox
internal import CoreFoundation
internal import CoreGraphics
internal import CoreServices.CarbonCore
internal import CustomDump
internal import Foundation
internal import Keyboard
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct SystemLayout {
    let data: Data

    @MainActor init(id: String) throws {
        let sources = unsafe TISCreateInputSourceList([kTISPropertyInputSourceID as String: id] as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource]
        data = try withExtendedLifetime(#require(sources?.first)) { source in
            let property = unsafe TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
            return unsafe Unmanaged<CFData>.fromOpaque(try #require(unsafe property)).takeUnretainedValue() as Data
        }
    }

    func type(_ key: CGKeyCode, carbon: Int, on keyboardType: UInt32, after state: inout UInt32) -> String {
        withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { units in
            var length = 0
            unsafe data.withUnsafeBytes { bytes in
                _ = unsafe UCKeyTranslate(
                    bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self), key, UInt16(kUCKeyActionDown), UInt32(carbon >> 8), keyboardType, 0, &state, units.count, &length,
                    units.baseAddress)
            }
            return unsafe String(decoding: units.prefix(length), as: UTF16.self)
        }
    }
}

private let held: [(modifiers: Set<Modifier>, carbon: Int)] = [
    ([], 0), ([.shift], shiftKey), ([.option], optionKey), ([.shift, .option], shiftKey | optionKey), ([.control], controlKey), ([.command], cmdKey)
]

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct KeyboardLayoutTests {
    @Test(arguments: ["com.apple.keylayout.US", "com.apple.keylayout.USExtended", "com.apple.keylayout.Greek"], [UInt32(40), 41, 42]) func translatesEveryKeyAsTheSystemDoes(
        id: String, keyboardType: UInt32
    ) throws {
        let system = try SystemLayout(id: id)
        let layout = try #require(KeyboardLayout.current(from: .installed(id: id), keyboardType: keyboardType))
        let wrong = held.flatMap { modifiers, carbon in
            (CGKeyCode(0)..<128).compactMap { key -> String? in
                var state: UInt32 = 0
                let expected = system.type(key, carbon: carbon, on: keyboardType, after: &state)
                let typed = layout.translate(key, flags: CGEventFlags(modifiers))
                return typed?.text ?? "" == expected && (typed?.deadKey != nil) == (state & 0xFFFF != 0) ? nil : "\(modifiers) \(key): \(typed?.text ?? "nil") for \(expected)"
            }
        }
        expectNoDifference(wrong, [])
    }

    @Test(arguments: ["com.apple.keylayout.US", "com.apple.keylayout.USExtended", "com.apple.keylayout.Greek"]) func findsStrokesTheSystemTypesTheCharacterFrom(id: String) throws {
        let system = try SystemLayout(id: id)
        let layout = try #require(KeyboardLayout.current(from: .installed(id: id), keyboardType: 40))
        let characters = held.prefix(4).flatMap { _, carbon in
            (CGKeyCode(0)..<128).compactMap { key -> Character? in
                var state: UInt32 = 0
                let text = system.type(key, carbon: carbon, on: 40, after: &state)
                return text.count == 1 && state & 0xFFFF == 0 ? text.first : nil
            }
        }
        #expect(characters.contains("a") || characters.contains("α"))
        let wrong = characters.filter { character in
            var state: UInt32 = 0
            let typed = layout.strokes(typing: character)?.map { stroke in
                let carbon = (stroke.flags.contains(.maskShift) ? shiftKey : 0) | (stroke.flags.contains(.maskAlternate) ? optionKey : 0)
                return system.type(stroke.code, carbon: carbon, on: 40, after: &state)
            }
            return typed?.joined() != String(character)
        }
        expectNoDifference(wrong, [])
    }

    @Test func composesACharacterFromADeadKey() throws {
        let layout = try #require(KeyboardLayout.current(from: .installed(id: "com.apple.keylayout.US"), keyboardType: 40))
        let acute = try #require(layout.translate(CGKeyCode(kVK_ANSI_E), flags: .maskAlternate))
        expectNoDifference(acute.text, "")
        expectNoDifference(layout.translate(CGKeyCode(kVK_ANSI_E), after: acute.deadKey)?.text, "é")
        expectNoDifference(layout.translate(CGKeyCode(kVK_ANSI_X), after: acute.deadKey)?.text, "´x")
        let option = Modifier.option.key.flag
        expectNoDifference(layout.strokes(typing: "é"), [Stroke(code: CGKeyCode(kVK_ANSI_E), flags: option, text: .deadKey), Stroke(code: CGKeyCode(kVK_ANSI_E), text: .unicode("é"))])
    }

    @Test(arguments: [([Modifier.command], "c"), ([.command, .shift], "C")] as [(Set<Modifier>, String)]) func findsAShortcutWhereCommandMovesTheKeys(modifiers: Set<Modifier>, text: String) throws {
        let layout = try #require(KeyboardLayout.current(from: .installed(id: "com.apple.keylayout.DVORAK-QWERTYCMD"), keyboardType: 40))
        expectNoDifference(try KeyChord(.character("c"), modifiers).shortcut(on: [layout]), SystemShortcut(keyCode: CGKeyCode(kVK_ANSI_C), modifiers: modifiers))
        expectNoDifference(layout.translate(CGKeyCode(kVK_ANSI_C), flags: CGEventFlags(modifiers))?.text, text)
        expectNoDifference(layout.strokes(typing: "c")?.map(\.code), [CGKeyCode(kVK_ANSI_I)])
    }
}
