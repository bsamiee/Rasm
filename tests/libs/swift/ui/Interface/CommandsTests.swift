internal import AppKit
internal import CustomDump
internal import IOKit.hidsystem
internal import Keyboard
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let rightCommand = NSEvent.ModifierFlags(rawValue: UInt(NX_COMMANDMASK | NX_DEVICERCMDKEYMASK))

// --- [TESTS] ---------------------------------------------------------------------------

struct CommandsTests {
    // --- [SHORTCUTS]

    @Test(
        arguments: [
            ([], [], false), ([], .capsLock, false), ([], .command, true), ([.space], [], true), ([.space, .tab], .command, true), ([.capsLock], .command, false), ([.space, .fn], .command, false)
        ] as [([Key.Special], NSEvent.ModifierFlags, Bool)]) func aShortcutHoldsAModifierOrKeysThatAreNone(keys: [Key.Special], modifiers: NSEvent.ModifierFlags, isShortcut: Bool)
    { expectNoDifference(PhysicalShortcut(keyCodes: Set(keys.map { key in key.codes.key }), modifiers: modifiers) != nil, isShortcut) }

    @Test(
        arguments: [
            ([.space], rightCommand, SystemShortcut(keyCode: Key.Special.space.codes.key, modifiers: [.command])),
            ([.left], .function, SystemShortcut(keyCode: Key.Special.left.codes.key, modifiers: [.function])), ([.space, .tab], .command, nil), ([], .command, nil)
        ] as [([Key.Special], NSEvent.ModifierFlags, SystemShortcut?)]) func theSystemTakesOneKeyWithItsModifiersOfEitherSide(
            keys: [Key.Special], modifiers: NSEvent.ModifierFlags, system: SystemShortcut?
        )
    { expectNoDifference(PhysicalShortcut(keyCodes: Set(keys.map { key in key.codes.key }), modifiers: modifiers)?.systemShortcut, system) }

    @Test func aShortcutOfTheSystemKeepsItsKeyAndModifiers() {
        let left = Key.Special.left.codes.key
        expectNoDifference(PhysicalShortcut(SystemShortcut(keyCode: left, modifiers: [.function, .option])), PhysicalShortcut(keyCodes: [left], modifiers: [.function, .option]))
    }

    // --- [KEYS]

    @Test(
        arguments: [
            (.function, .home, .left), (.function, .end, .right), (.function, .pageUp, .up), (.function, .pageDown, .down), (.function, .forwardDelete, .delete), (.function, .space, .space),
            ([], .home, .home)
        ] as [(NSEvent.ModifierFlags, Key.Special, Key.Special)]) func aKeyPressedWithFunctionIsTheOneUnderTheFinger(modifiers: NSEvent.ModifierFlags, reported: Key.Special, pressed: Key.Special)
    {
        var keys = PhysicalKeys(modifiers: modifiers)
        _ = keys.press(reported.codes.key)
        expectNoDifference(keys.keyCodes, [pressed.codes.key])
    }

    @Test func aHeldKeyIsFoundByItsOtherCodeOnceFunctionIsLetGo() {
        let (home, left) = (Key.Special.home.codes.key, Key.Special.left.codes.key)
        var keys = PhysicalKeys(modifiers: .function)
        _ = keys.press(home)
        expectNoDifference([home, left, Key.Special.right.codes.key].map { key in keys.hardwareKey(for: key) }, [home, home, nil])
    }

    @Test func aHeldKeyIsPressedOnceUntilItIsReleased() {
        let space = Key.Special.space.codes.key
        var keys = PhysicalKeys(modifiers: [])
        let held = [keys.press(space), keys.press(space)]
        keys.release(space)
        let again = keys.press(space)
        expectNoDifference(held + [again], [true, false, true])
    }

    // --- [COMMANDS]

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

    @Test(
        arguments: [
            ("", ["close", "missing"], nil, ["close", "format", "find"]), ("", ["close", "find"], 1, ["close", "format", "find"]), ("", [], nil, ["format", "find", "close"]),
            ("pretty", ["close"], nil, ["format"]), ("workspace", [], nil, ["find"])
        ] as [(String, [CommandID], Int?, [CommandID])]) func aSearchListsItsMatchesAndNoQueryListsRecentCommandsFirst(query: String, recent: [CommandID], recentLimit: Int?, listed: [CommandID])
    {
        let inventory = CommandInventory([
            Command("format", "Format Document", keywords: ["pretty"]) {}, Command("find", "Find in Files", subtitle: "Workspace Search") {}, Command("close", "Close Tab") {}
        ])
        expectNoDifference(inventory.results(query: query, recent: recent, recentLimit: recentLimit).map(\.id), listed)
    }

    @Test(arguments: [("find", ["find", "close"]), ("open", ["open", "close"]), ("palette", ["close", "find"]), ("missing", ["close", "find"])] as [(CommandID, [CommandID])])
    func aCommandThatRanLeadsTheRecentOnes(ran: CommandID, recent: [CommandID]) {
        let inventory = CommandInventory([Command("close", "Close") {}, Command("find", "Find") {}, Command("open", "Open") {}, Command("palette", "Commands", recordsRecent: false) {}])
        expectNoDifference(inventory.recording(ran, in: ["close", "find"], limit: 2), recent)
    }

    @MainActor @Test(arguments: [(true, 1), (false, 0)]) func onlyAnEnabledCommandRuns(isEnabled: Bool, expected: Int) async throws {
        var runs = 0
        let hasRun = try await Command("save", "Save", isEnabled: isEnabled) { runs += 1 }.perform()
        expectNoDifference(hasRun, isEnabled)
        expectNoDifference(runs, expected)
    }
}
