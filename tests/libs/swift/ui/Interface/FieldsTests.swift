internal import AppKit
internal import Clocks
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct FieldsTests {
    @Test(
        arguments: [(KeyEquivalent("k"), [.command, .shift], "⇧⌘K"), (.return, .command, "⌘↩"), (.delete, .command, "⌘⌫"), (.upArrow, .option, "⌥↑"), (.escape, [], "⎋")]
            as [(KeyEquivalent, EventModifiers, String)]) func aShortcutPrintsAsMenusShowIt(key: KeyEquivalent, modifiers: EventModifiers, label: String)
    { expectNoDifference(ShortcutDisplayFormatter.format(KeyboardShortcut(key, modifiers: modifiers)), label) }

    @MainActor @Test func aCopiedSecretIsConcealedAndLeavesUnlessReplaced() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let clock = TestClock()
        let revision = pasteboard.writeSecret("token", expiringAfter: .seconds(5), on: clock)
        expectNoDifference(revision, pasteboard.changeCount)
        expectNoDifference(pasteboard.string(forType: .string), "token")
        #expect(pasteboard.types?.contains(.concealed) == true)
        await clock.advance(by: .seconds(5))
        expectNoDifference(pasteboard.string(forType: .string), nil)

        _ = pasteboard.writeSecret("second", expiringAfter: .seconds(10), on: clock)
        pasteboard.clearContents()
        pasteboard.setString("replacement", forType: .string)
        await clock.advance(by: .seconds(10))
        expectNoDifference(pasteboard.string(forType: .string), "replacement")
    }
}
