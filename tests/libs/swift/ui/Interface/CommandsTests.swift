internal import AppKit
internal import CustomDump
internal import Keyboard
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct CommandsTests {
    @Test func physicalShortcutValidatesModifiersAndRoundTripsSystemShortcut() {
        expectNoDifference(PhysicalShortcut(keyCodes: [], modifiers: []), nil)
        expectNoDifference(PhysicalShortcut(keyCodes: [Keyboard::Modifier.command.key.code], modifiers: []), nil)
        expectNoDifference(PhysicalShortcut(keyCodes: [Key.Special.capsLock.codes.key], modifiers: [.command]), nil)

        let system = SystemShortcut(keyCode: Key.Special.space.codes.key, modifiers: [.command, .shift])
        let physical = PhysicalShortcut(system)
        expectNoDifference(physical.keyCodes, [system.keyCode])
        #expect(physical.modifiers.contains([.command, .shift]))
        expectNoDifference(physical.systemShortcut, system)
    }

    @Test func physicalKeysTracksPressReleaseAndFunctionTranslation() {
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
        expectNoDifference(keys.keyCodes, [])
    }

    @Test func secondCommandKeyActivatesItsOwnBindingWithoutRepeatingTheGenericCommand() throws {
        let modifier = Keyboard::Modifier.command
        let rightKey = try #require(modifier.rightKey)
        let left = NSEvent.ModifierFlags(rawValue: UInt(modifier.key.flag.rawValue))
        let right = NSEvent.ModifierFlags(rawValue: UInt(rightKey.flag.rawValue))
        let generic = try #require(PhysicalShortcut(keyCodes: [], modifiers: [.command]))
        let sided = try #require(PhysicalShortcut(keyCodes: [], modifiers: right))
        let held = try #require(PhysicalShortcut(keyCodes: [], modifiers: left.union(right)))
        let gain = right.subtracting(left)
        let commands = [Command("generic", "Toggle", physicalShortcut: generic) {}, Command("right", "Inspect", physicalShortcut: sided) {}]
        let inventory = CommandInventory(commands)
        expectNoDifference(inventory.command(matching: held, requiringSideGain: gain)?.id, "right")
        expectNoDifference(inventory.command(matching: held, requiringSideGain: left.subtracting(right))?.id, nil)
        let withBoth = CommandInventory(commands + [Command("both", "Compare", physicalShortcut: held) {}])
        expectNoDifference(withBoth.command(matching: held, requiringSideGain: gain)?.id, "both")
    }

    @Test func aSharedShortcutRunsTheFirstCommandAndNamesTheOthers() throws {
        let space = try #require(PhysicalShortcut(keyCodes: [Key.Special.space.codes.key], modifiers: [.command]))
        let tab = try #require(PhysicalShortcut(keyCodes: [Key.Special.tab.codes.key], modifiers: [.command]))
        let inventory = CommandInventory([
            Command("open", "Open", shortcut: KeyboardShortcut("o", modifiers: .command), physicalShortcut: space, physicalAliases: [tab]) {},
            Command("reopen", "Reopen", shortcut: KeyboardShortcut("o", modifiers: .command), physicalShortcut: space) {},
            Command("save", "Save", shortcut: KeyboardShortcut("s", modifiers: .command), physicalShortcut: tab, physicalAliases: [tab]) {}
        ])
        expectNoDifference(inventory.command(matching: space, requiringSideGain: nil)?.id, "open")
        expectNoDifference(
            inventory.collisions,
            [
                ShortcutCollision(tier: .primary, existingCommand: "open", conflictingCommand: "reopen"), ShortcutCollision(tier: .alias, existingCommand: "open", conflictingCommand: "save"),
                ShortcutCollision(tier: .logical, existingCommand: "open", conflictingCommand: "reopen")
            ])
    }

    @MainActor @Test func commandIsLabeledWithTheShortcutThatRunsIt() throws {
        let (space, tab) = (
            try #require(PhysicalShortcut(keyCodes: [Key.Special.space.codes.key], modifiers: [.command])), try #require(PhysicalShortcut(keyCodes: [Key.Special.tab.codes.key], modifiers: [.command]))
        )
        let commands = [
            Command("find", "Find", shortcut: KeyboardShortcut("k", modifiers: .command)) {}, Command("link", "Add Link", shortcut: KeyboardShortcut("k", modifiers: .command)) {},
            Command("open", "Open", physicalShortcut: space) {}, Command("look", "Quick Look", physicalShortcut: space, physicalAliases: [tab]) {}, Command("play", "Play", physicalShortcut: space) {}
        ]
        let inventory = CommandInventory(commands)
        let labels = [KeyboardShortcut("k", modifiers: .command)].map { ShortcutDisplayFormatter.format($0) } + [space, tab].map { ShortcutDisplayFormatter.format($0) }
        expectNoDifference(commands.map(inventory.shortcutLabel), [labels[0], nil, labels[1], labels[2], nil])
    }

    @Test func commandInventorySearchAndRecentsRankDeterministically() {
        let commands: [Command] = [
            Command("format", "Format Document", keywords: ["pretty"], action: {}), Command("find", "Find in Files", subtitle: "Workspace Search", action: {}),
            Command("close", "Close Tab", action: {})
        ]
        let inventory = CommandInventory(commands)

        let recentFirst = inventory.results(query: "", recent: ["close", "missing"], recentLimit: 1)
        expectNoDifference(recentFirst.map(\.id), ["close", "format", "find"])

        let searched = inventory.results(query: "pretty")
        expectNoDifference(searched.map(\.id), ["format"])

        let updatedRecent = inventory.recording("find", in: ["close", "find", "format"], limit: 2)
        expectNoDifference(updatedRecent, ["find", "close"])
    }

    @MainActor @Test func commandPerformRespectsEnabledFlag() async throws {
        var count = 0
        let disabled = Command("disabled", "Disabled", isEnabled: false) { count += 1 }
        let enabled = Command("enabled", "Enabled", isEnabled: true) { count += 1 }
        let didRunDisabled = try await disabled.perform()
        #expect(!didRunDisabled)
        expectNoDifference(count, 0)
        let didRunEnabled = try await enabled.perform()
        #expect(didRunEnabled)
        expectNoDifference(count, 1)
    }
}
