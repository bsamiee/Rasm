internal import Algorithms
internal import AppKit
internal import CustomDump
internal import Foundation
internal import Keyboard
internal import SwiftUI
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

extension PhysicalShortcut {
    fileprivate init(_ keys: Key.Special..., modifiers: NSEvent.ModifierFlags = .command, sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        self = try #require(Self(keyCodes: Set(keys.map { $0.codes.key }), modifiers: modifiers), sourceLocation: sourceLocation)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct CommandsTests {

    // --- [SHORTCUTS]

    @MainActor @Test func aShortcutGivesEveryKeyItsOwnLegend() throws {
        let shortcut = try PhysicalShortcut(.f1, modifiers: [.control, .command])
        expectNoDifference(ShortcutDisplayFormatter.display(.physical(shortcut), on: nil).legends, ["⌃", "⌘", "F1"])
        expectNoDifference(ShortcutDisplayFormatter.display(.keyboard(KeyboardShortcut(.escape, modifiers: .shift)), on: nil).legends, ["⇧", "⎋"])
    }

    @MainActor
    @Test(arguments: [([], 1, true), ([], 0.75, false), (.shift, 1, false), (.command, 1, false), (.control, 1, false), (.option, 1, false)] as [(NSEvent.ModifierFlags, TimeInterval, Bool)])
    func onlyUnmodifiedEscapeFromTheCurrentOpeningCancels(modifiers: NSEvent.ModifierFlags, timestamp: TimeInterval, accepted: Bool) throws {
        let window = OffscreenWindow(size: CGSize(width: 160, height: 80), style: .borderless)
        defer { window.close() }
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: timestamp, windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: Key.Special.escape.codes.key))
        expectNoDifference(EventMonitor.isEscape(event, in: window, since: 1), accepted)
    }

    @Test func secondCommandKeyActivatesItsOwnBindingWithoutRepeatingTheGenericCommand() throws {
        let modifier = Keyboard::Modifier.command
        let rightKey = try #require(modifier.rightKey)
        let left = NSEvent.ModifierFlags(modifier.key.flag)
        let right = NSEvent.ModifierFlags(rightKey.flag)
        let generic = try PhysicalShortcut(modifiers: .command)
        let sided = try PhysicalShortcut(modifiers: right)
        let held = try PhysicalShortcut(modifiers: left.union(right))
        let gain = right.subtracting(left)
        let commands = [Command("generic", "Toggle", shortcuts: [.physical(generic)]) {}, Command("right", "Inspect", shortcuts: [.physical(sided)]) {}]
        let inventory = CommandInventory(commands)
        expectNoDifference(inventory.command(matching: held, requiringSideGain: gain)?.id, "right")
        expectNoDifference(inventory.command(matching: held, requiringSideGain: left.subtracting(right))?.id, nil)
        let withBoth = CommandInventory(commands + [Command("both", "Compare", shortcuts: [.physical(held)]) {}])
        expectNoDifference(withBoth.command(matching: held, requiringSideGain: gain)?.id, "both")
    }

    @Test func aSharedShortcutRunsTheFirstCommandAndNamesTheOthers() throws {
        let (space, tab) = try (PhysicalShortcut(.space), PhysicalShortcut(.tab))
        let inventory = CommandInventory([
            Command("open", "Open", shortcuts: [.key("o"), .physical(space), .key("s")]) {}, Command("reopen", "Reopen", shortcuts: [.key("o"), .physical(space)]) {},
            Command("save", "Save", shortcuts: [.key("s"), .physical(tab)]) {}
        ])
        expectNoDifference(inventory.command(matching: space, requiringSideGain: nil)?.id, "open")
        expectNoDifference(inventory.command(runBy: .key("s"))?.id, "save")
        expectNoDifference(
            inventory.collisions,
            [
                ShortcutCollision(shortcut: .key("o"), command: "open", blocked: "reopen"), ShortcutCollision(shortcut: .key("s"), command: "save", blocked: "open"),
                ShortcutCollision(shortcut: .physical(space), command: "open", blocked: "reopen")
            ])
    }

    @Test func commandIsLabeledWithTheShortcutThatRunsIt() throws {
        let (space, tab) = try (PhysicalShortcut(.space), PhysicalShortcut(.tab))
        let commands = [
            Command("find", "Find", shortcuts: [.key("k")]) {}, Command("link", "Add Link", shortcuts: [.key("k")]) {}, Command("open", "Open", shortcuts: [.physical(space)]) {},
            Command("look", "Quick Look", shortcuts: [.physical(space), .physical(tab)]) {}, Command("play", "Play", shortcuts: [.physical(space)]) {}
        ]
        let inventory = CommandInventory(commands)
        expectNoDifference(commands.map { inventory.shortcuts(running: $0).first }, [.key("k"), nil, .physical(space), .physical(tab), nil])
    }

    @Test func aChangedShortcutLeavesItsOldKeyToAnotherCommandAndSurvivesItsFile() throws {
        let commands = [Command("find", "Find", shortcuts: [.key("f")]) {}, Command("filter", "Filter", shortcuts: [.key("f")]) {}, Command("close", "Close", shortcuts: [.key("w")]) {}]
        let space = try PhysicalShortcut(.space)
        let stored = #"{"find":[{"key":"k","modifiers":18},{"keyCodes":[49],"modifiers":0}],"close":[]}"#
        let inventory = try CommandInventory(commands, shortcuts: JSONDecoder().decode([Command.ID: [CommandShortcut]].self, from: Data(stored.utf8)))
        expectNoDifference([.key("f"), .key("k", modifiers: [.command, .shift]), .physical(space), .key("w")].map { inventory.command(runBy: $0)?.id }, ["filter", "find", "find", nil])
        expectNoDifference(inventory.collisions, [])
    }

    @Test func sideRestrictedShortcutRefusesConversionToAggregateSystemShortcut() throws {
        let right = try #require(Keyboard::Modifier.command.rightKey)
        let sided = try PhysicalShortcut(.space, modifiers: NSEvent.ModifierFlags(right.flag))
        expectNoDifference(sided.systemShortcut, nil)
    }

    @Test func hintsShowAgainOnlyAfterEveryKeyIsReleased() {
        let policy = ShortcutHintPolicy()
        let steps: [(held: EventModifiers, isUsed: Bool)] = [(.option, false), ([.command, .option], false), (.command, true), (.command, false), ([], false), (.command, false)]
        let phases = steps.reductions(ShortcutHintPhase.idle) { phase, step in phase.next(holding: step.held, isUsed: step.isUsed, under: policy) }
        expectNoDifference(phases, [.idle, .idle, .waiting, .spent, .spent, .idle, .waiting])
    }

    // --- [SEARCH]

    @Test(
        arguments: [("", [["close"], ["open", "save"], ["find", "format"]]), ("format", [["format"]]), ("cl", [["close"], ["find"]]), ("in", [["find"], ["open"]]), ("missing", [])]
            as [(String, [[Command.ID]])]) func theGroupOfTheBestMatchComesFirstAndRecentCommandsAtRest(query: String, expected: [[Command.ID]])
    {
        let inventory = CommandInventory([
            Command("open", "Open in Tab") {}, Command("close", "Close") {}, Command("save", "Save") {}, Command("find", "Inspect", keywords: ["class"]) {}, Command("format", "Format") {}
        ])
        let sections = [CommandInventory.Section(title: "File", ids: ["open", "close", "save"]), .init(title: "Edit", ids: ["find", "format"])]
        let results = inventory.results(for: query, in: sections, recent: ["close", "missing", "close", "save"], recentLimit: 1)
        expectNoDifference(results.groups.map { group in group.commands.map(\.id) }, expected)
    }

    @Test(
        arguments: [
            ("", nil, [["open"]]), ("re", nil, [["report"]]), ("#re", nil, [["report"]]), ("@", "@", [["report", "recipe"]]), ("@ re", "@", [["report", "recipe"]]), ("@reci", "@", [["recipe"]]),
            ("@open", "@", [])
        ] as [(String, Character?, [[Command.ID]])]) func aPrefixListsAllOfItsGroupAndNothingElse(query: String, scope: Character?, expected: [[Command.ID]])
    {
        let inventory = CommandInventory([Command("open", "Open") {}, Command("report", "Report") {}, Command("recipe", "Recipe") {}])
        let files = CommandInventory.Section(title: "Files", ids: ["report", "recipe"], scope: CommandScope(prefix: "@", listsAtRest: false, limit: 1))
        let results = inventory.results(for: query, in: [CommandInventory.Section(title: "File", ids: ["open"]), files], recent: ["open"])
        expectNoDifference(results.scope, scope)
        expectNoDifference(results.groups.map { group in group.commands.map(\.id) }, expected)
    }

    @Test(arguments: [("find", ["find", "close"]), ("open", ["open", "close"]), ("palette", ["close", "find"]), ("missing", ["close", "find"])] as [(Command.ID, [Command.ID])])
    func aCommandThatRanLeadsTheRecentOnes(ran: Command.ID, recent: [Command.ID]) {
        let inventory = CommandInventory([Command("close", "Close") {}, Command("find", "Find") {}, Command("open", "Open") {}, Command("palette", "Commands", recordsRecent: false) {}])
        expectNoDifference(inventory.recording(ran, in: ["close", "find"], limit: 2), recent)
    }

    @MainActor @Test func aKeptSearchRunsTheNewestHandlerAndFollowsANewTitle() async throws {
        func found(_ query: String, in inventory: CommandInventory) -> Command? {
            inventory.results(for: query, in: [CommandInventory.Section(title: "File", ids: ["save"])]).groups.first?.commands.first
        }
        var heard: [String] = []
        let first = CommandInventory([Command("save", "Save") { heard.append("old") }])
        #expect(found("save", in: first)?.id == "save")
        let second = CommandInventory([Command("save", "Save") { heard.append("new") }], reusing: first)
        try await found("save", in: second)?.perform()
        expectNoDifference(heard, ["new"])
        let renamed = CommandInventory([Command("save", "Keep") {}], reusing: second)
        expectNoDifference(["save", "keep"].map { query in found(query, in: renamed)?.id }, [nil, "save"])
    }

    // --- [EXECUTION_AND_MENUS]

    @MainActor @Test(arguments: [(true, 1), (false, 0)]) func onlyAnEnabledCommandRuns(isEnabled: Bool, expected: Int) async throws {
        var runs = 0
        let hasRun = try await Command("save", "Save", isEnabled: isEnabled) { runs += 1 }.perform()
        expectNoDifference(hasRun, isEnabled)
        expectNoDifference(runs, expected)
    }

    @MainActor @Test func menusKeepWhatAProductDeclaresWhileNoWindowIsOpen() {
        let catalog = [
            CommandSection("Layout") { Command("grid", "Show Grid", shortcuts: [.key("g")]) },
            CommandSection("Tabs", placement: .after(.saveItem)) {
                Command("close", "Close Tab", shortcuts: [.key("w")])
                Command("new", "New Tab", shortcuts: [.key("t")]) {}
            }, CommandSection("Layout") { Command("ruler", "Show Ruler", shortcuts: [.key("g")]) }
        ]
        let menus = CommandMenus.menus(of: catalog, in: KeyWindowCommands())
        expectNoDifference(menus.map(\.title), ["Layout", "Tabs"])
        expectNoDifference(menus.map { menu in menu.entries.map(\.id) }, [["grid", "ruler"], ["close", "new"]])
        expectNoDifference(menus.map { menu in menu.entries.map(\.command.canPerform) }, [[false, false], [false, true]])
        expectNoDifference(menus.map { menu in menu.entries.map(\.shortcut) }, [[KeyboardShortcut("g"), nil], [KeyboardShortcut("w"), KeyboardShortcut("t")]])
    }
}
