internal import AppKit
internal import Clocks
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct FieldsTests {
    @MainActor
    @Test(
        arguments: [(KeyEquivalent("k"), [.command, .shift], "⇧⌘K"), (.return, .command, "⌘↩"), (.delete, .command, "⌘⌫"), (.upArrow, .option, "⌥↑"), (.escape, [], "⎋")]
            as [(KeyEquivalent, EventModifiers, String)]) func aShortcutPrintsAsMenusShowIt(key: KeyEquivalent, modifiers: EventModifiers, label: String)
    { expectNoDifference(ShortcutDisplayFormatter.display(.keyboard(KeyboardShortcut(key, modifiers: modifiers)), on: nil).printed, label) }

    @MainActor @Test func aCopiedSecretIsConcealedAndLeavesUnlessReplaced() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let clock = TestClock()
        let center = NotificationCenter()

        let first = try #require(pasteboard.writeSecret("token", expiringAfter: .seconds(5), on: clock, center: center))
        expectNoDifference(first.revision, pasteboard.changeCount)
        expectNoDifference(pasteboard.string(forType: .string), "token")
        #expect(pasteboard.types?.contains(.concealed) == true)
        await clock.advance(by: .seconds(5))
        await first.expiry.value
        expectNoDifference(pasteboard.string(forType: .string), nil)

        let second = try #require(pasteboard.writeSecret("second", expiringAfter: .seconds(10), on: clock, center: center))
        pasteboard.clearContents()
        pasteboard.setString("replacement", forType: .string)
        await clock.advance(by: .seconds(10))
        await second.expiry.value
        expectNoDifference(pasteboard.string(forType: .string), "replacement")

        let third = try #require(pasteboard.writeSecret("closing", expiringAfter: .seconds(10), on: clock, center: center))
        center.post(NSApplication.WillTerminateMessage())
        await third.expiry.value
        expectNoDifference(pasteboard.string(forType: .string), nil)
    }
}
