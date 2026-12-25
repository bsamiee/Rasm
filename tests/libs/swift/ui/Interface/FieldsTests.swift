internal import AppKit
internal import Clocks
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct FieldsTests {
    @Test(arguments: [
        ("12-34 5678", OneTimeCodeFormat(), "123456"), ("abc42xyz", OneTimeCodeFormat(), "42"),
        ("A1-F9-CC", OneTimeCodeFormat(length: 4, allowed: CharacterSet(charactersIn: "0123456789ABCDEF")), "A1F9"), ("12", OneTimeCodeFormat(length: 0), "1")
    ]) func pastedCodesKeepTheirAllowedCharacters(pasted: String, format: OneTimeCodeFormat, code: String) { expectNoDifference(format.normalized(pasted), code) }

    @Test func shortcutsPrintTheirModifiersInMenuOrder() { expectNoDifference(ShortcutDisplayFormatter.format(KeyboardShortcut("k", modifiers: [.command, .shift])), "⇧⌘K") }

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
