internal import Algorithms
internal import CasePathsCore
internal import Concurrency
internal import Foundation
internal import Logging
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MENUS]

public struct CommandMenus: Commands {
    struct Entry: Identifiable {
        let command: Command
        let center: CommandCenter?
        let shortcut: KeyboardShortcut?

        var id: Command.ID { command.id }
    }

    struct Menu {
        let title: LocalizedStringResource
        let placement: CommandPlacement
        let entries: [Entry]
    }

    private struct Menus: Commands {
        let menus: ArraySlice<Menu>

        var body: some Commands {
            switch menus.first {
            case let first?:
                first.placement.commands(first.title) { MenuContent(entries: first.entries) }
                Self(menus: menus.dropFirst())
            case nil: EmptyCommands()
            }
        }
    }

    private let catalog: [CommandSection]
    private let inventory: CommandInventory

    public init(_ catalog: [CommandSection] = [], shortcuts: [Command.ID: [CommandShortcut]] = [:]) {
        self.catalog = catalog
        inventory = CommandInventory(catalog.flatMap(\.commands), shortcuts: shortcuts)
    }

    public var body: some Commands {
        let menus = Self.menus(of: catalog, inventory: inventory, in: .shared)
        Menus(menus: menus[...])
    }

    static func menus(of catalog: [CommandSection], inventory: CommandInventory? = nil, in routing: KeyWindowCommands) -> [Menu] {
        let offered = routing.centers.flatMap { center in
            center.groups.map { group in
                let commands = group.ids.compactMap { id in routing.owner(of: id) === center ? center.inventory[id] : nil }
                let entries = commands.map { command in Entry(command: command, center: center, shortcut: routing.shortcut(for: command, from: center.inventory, in: center)) }
                return Menu(title: group.title, placement: center.placement(of: group), entries: entries)
            }
        }
        let live = Dictionary(offered.flatMap(\.entries).map { entry in (entry.id, entry) }, uniquingKeysWith: { first, _ in first })
        let declared = inventory ?? CommandInventory(catalog.flatMap(\.commands))
        let standing = catalog.map { section in
            let entries = section.commands.compactMap { command in live[command.id] ?? declared[command.id].map { Entry(command: $0, center: nil, shortcut: routing.shortcut(for: $0, from: declared)) }
            }
            return Menu(title: section.title, placement: section.placement, entries: entries)
        }
        let searched = Set(routing.centers.flatMap(\.groups).filter { group in !group.scope.listsAtRest }.flatMap(\.ids))
        let further = offered.map { section in
            Menu(title: section.title, placement: section.placement, entries: section.entries.filter { entry in declared[entry.id] == nil && !searched.contains(entry.id) })
        }
        return (standing + further).groupedByFirst { first, other in first.placement.isMenu && other.placement.isMenu && first.title == other.title }.compactMap { sections in
            let entries = sections.flatMap(\.entries).uniqued(on: \.id)
            return entries.isEmpty ? nil : Menu(title: sections[0].title, placement: sections[0].placement, entries: entries)
        }
    }
}

private struct MenuContent: View {
    let entries: [CommandMenus.Entry]

    var body: some View {
        let leading = Set(entries.lazy.filter { entry in entry.command.alternate == nil }.map(\.id))
        let grouped = Dictionary(grouping: entries) { entry in entry.command.alternate.flatMap { alternate in leading.contains(alternate.command) ? alternate.command : nil } }
        ForEach(grouped[nil] ?? []) { entry in
            MenuItem(entry: entry, alternates: (grouped[entry.id] ?? []).compactMap { other in other.command.alternate.map { alternate in (holding: alternate.modifiers, entry: other) } }[...])
        }
    }
}

private struct MenuItem: View {
    let entry: CommandMenus.Entry
    let alternates: ArraySlice<(holding: EventModifiers, entry: CommandMenus.Entry)>

    var body: some View {
        switch alternates.last {
        case let alternate?: Self(entry: entry, alternates: alternates.dropLast()).modifierKeyAlternate(alternate.holding) { MenuItem(entry: alternate.entry, alternates: []) }
        case nil: item.keyboardShortcut(entry.shortcut)
        }
    }

    @ContentBuilder private var item: some View {
        switch entry.center {
        case let center?: CommandControl(command: entry.command, center: center, isMenu: true)
        case nil: StandingItem(command: entry.command)
        }
    }
}

private struct StandingItem: View {
    let command: Command

    @State private var run = ActionRun()

    var body: some View {
        Button(role: command.role) {
            run.start { _ async throws(any Error) in
                try await command.perform()
            } onCompletion: { outcome in
                switch outcome {
                case .failure(let failure)?: commandLogger.error("\(String(localized: command.title)) failed: \(failure.localizedDescription)")
                case .success?, nil: ()
                }
            }
        } label: {
            Text(command.title).labeled(with: command.icon)
        }.disabled(!command.canPerform || run.isRunning)
    }
}

// --- [BUTTONS]

public struct CommandButton: View {
    @Environment(\.commandCenter) private var center
    @Environment(\.commandScopeDepth) private var scopeDepth

    private let id: Command.ID
    private let hintAlignment: Alignment

    public init(_ id: Command.ID, hintAlignment: Alignment = .center) { (self.id, self.hintAlignment) = (id, hintAlignment) }

    public var body: some View {
        switch (center, center?.inventory[id]) {
        case (let center?, let command?):
            CommandControl(command: command, center: center).disabled(scopeDepth == nil && (center.routes[id]?.scopeDepth ?? 0) > 0).shortcutHint(id, alignment: hintAlignment)
        case (let center?, nil) where center.inventory.commands.isEmpty: EmptyView()
        default: Button(id.rawValue) {}.disabled(true).onAppear { commandLogger.warning("\(center == nil ? "No WindowRoot stands above the button of" : "No view offers") the command \(id.rawValue)") }
        }
    }
}

private struct CommandControl: View {
    let command: Command
    let center: CommandCenter
    var isMenu = false

    var body: some View {
        let presentation = command.presentation
        let id = command.id
        let route = center.routes[id]
        let canSubmit = center.canSubmit(id) && center.allowsWindowRoute(id)
        let execution = center.execution(for: id)
        let value = execution.is(\.running) ? Text(.inProgress) : nil
        let shortcut = center.inventory.shortcuts(running: command).first.map { ShortcutDisplayFormatter.format($0) }
        let button = Button(role: presentation.role) {
            center.run(id, along: isMenu && KeyWindowCommands.shared.owner(of: id) !== center ? nil : route)
        } label: {
            Text(command.title).labeled(with: command.icon)
        }.disabled(!canSubmit).environment(\.actionExecution, execution).accessibilityValue(value ?? Text(verbatim: ""), isEnabled: value != nil).accessibilityHint(
            shortcut.map { Text(verbatim: $0) } ?? Text(verbatim: ""), isEnabled: shortcut != nil)
        let help = isMenu ? nil : shortcut.map { Text("\(Text(command.title)) (\(Text(verbatim: $0)))", bundle: .module) } ?? Text(command.title)
        switch help {
        case let help?: button.help(help)
        case nil: button
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CommandPlacement {
    @MainActor @CommandsBuilder func commands<Content: View>(_ title: LocalizedStringResource, @ContentBuilder content: () -> Content) -> some Commands {
        switch self {
        case .menu: CommandMenu(title, content: content)
        case .before(let group): CommandGroup(before: group, addition: content)
        case .after(let group): CommandGroup(after: group, addition: content)
        case .replacing(let group): CommandGroup(replacing: group, addition: content)
        }
    }
}
