internal import AppKit
internal import CustomDump
internal import Interaction
internal import KeyLayout
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct CommandsTests {
    @Test
    func physicalShortcutValidatesModifiersAndRoundTripsSystemShortcut() {
        expectNoDifference(PhysicalShortcut(keyCodes: [], modifiers: []), nil)
        expectNoDifference(PhysicalShortcut(keyCodes: [UInt16(KeyLayout.Modifier.command.key.code)], modifiers: []), nil)
        expectNoDifference(PhysicalShortcut(keyCodes: [0x39], modifiers: [.command]), nil)

        let system = SystemShortcut(keyCode: 0x00, modifiers: [.command, .shift])
        let physical = PhysicalShortcut(system)
        expectNoDifference(physical.keyCodes, [0x00])
        #expect(physical.modifiers.contains([.command, .shift]))
        expectNoDifference(physical.systemShortcut, system)

        let leftCommandMask = NSEvent.ModifierFlags(rawValue: UInt(KeyLayout.Modifier.command.key.flag.rawValue))
        let normalized = PhysicalShortcut.normalizedModifiers(leftCommandMask)
        #expect(normalized.contains(.command))
    }

    @Test
    func commandInventoryDetectsPrimaryAliasAndLogicalCollisions() throws {
        let shortcutA = try #require(PhysicalShortcut(keyCodes: [0x00], modifiers: [.command]))
        let shortcutB = try #require(PhysicalShortcut(keyCodes: [0x01], modifiers: [.command]))
        let commands: [Command<String>] = [
            Command(
                id: "open",
                title: "Open",
                shortcut: KeyboardShortcut("o", modifiers: .command),
                physicalShortcut: shortcutA,
                action: {},
            ),
            Command(
                id: "duplicateLogical",
                title: "Other Open",
                shortcut: KeyboardShortcut("o", modifiers: .command),
                physicalShortcut: shortcutA,
                action: {},
            ),
            Command(
                id: "save",
                title: "Save",
                shortcut: KeyboardShortcut("s", modifiers: .command),
                physicalShortcut: shortcutB,
                action: {},
            ),
        ]

        let inventory = CommandInventory(
            commands,
            aliases: [
                (shortcut: shortcutB, command: "open"),
                (shortcut: shortcutB, command: "save"),
            ],
        )

        #expect(inventory.hasCollisions)
        expectNoDifference(inventory.command(boundTo: shortcutA)?.id, "open")

        let primaryCollisions = inventory.collisions.filter { collision in collision.tier == .primary }
        expectNoDifference(primaryCollisions.count, 1)
        expectNoDifference(primaryCollisions.first?.existingCommand, "open")
        expectNoDifference(primaryCollisions.first?.conflictingCommand, "duplicateLogical")

        let aliasCollisions = inventory.collisions.filter { collision in collision.tier == .alias }
        expectNoDifference(aliasCollisions.count, 1)
        expectNoDifference(aliasCollisions.first?.existingCommand, "open")
        expectNoDifference(aliasCollisions.first?.conflictingCommand, "save")

        let logicalCollisions = inventory.collisions.filter { collision in collision.tier == .logical }
        expectNoDifference(logicalCollisions.count, 1)
        expectNoDifference(logicalCollisions.first?.existingCommand, "open")
        expectNoDifference(logicalCollisions.first?.conflictingCommand, "duplicateLogical")
    }

    @Test
    func commandInventorySearchAndRecentsRankDeterministically() {
        let commands: [Command<String>] = [
            Command(id: "format", title: "Format Document", keywords: ["pretty"], action: {}),
            Command(id: "find", title: "Find in Files", subtitle: "Workspace Search", action: {}),
            Command(id: "close", title: "Close Tab", action: {}),
        ]
        let inventory = CommandInventory(commands)

        let recentFirst = inventory.results(query: "", recent: ["close", "missing"], recentLimit: 1)
        expectNoDifference(recentFirst.map(\.id), ["close", "format", "find"])

        let searched = inventory.results(query: "pretty")
        expectNoDifference(searched.map(\.id), ["format"])

        let updatedRecent = inventory.recording("find", in: ["close", "find", "format"], limit: 2)
        expectNoDifference(updatedRecent, ["find", "close"])
    }

    @Test
    func physicalKeysTracksPressReleaseAndFunctionTranslation() {
        var keys = PhysicalKeys(modifiers: [.function])
        let homeCode = UInt16(Key.Special.home.codes.key)
        let leftCode = UInt16(Key.Special.left.codes.key)
        let firstPress = keys.press(homeCode)
        let duplicatePress = keys.press(homeCode)
        #expect(firstPress)
        #expect(!duplicatePress)
        expectNoDifference(keys.keyCodes, [leftCode])
        expectNoDifference(keys.hardwareKey(for: leftCode), homeCode)
        keys.release(homeCode)
        #expect(keys.isEmpty)
    }

    @MainActor
    @Test
    func commandPerformRespectsEnabledFlag() {
        var count = 0
        let disabled = Command(id: "disabled", title: "Disabled", isEnabled: false) { count += 1 }
        let enabled = Command(id: "enabled", title: "Enabled", isEnabled: true) { count += 1 }
        #expect(!disabled.perform())
        expectNoDifference(count, 0)
        #expect(enabled.perform())
        expectNoDifference(count, 1)
    }
}
