internal import Algorithms
internal import AppKit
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
        return (standing + further).groupedByFirst { first, other in first.placement.is(\.menu) && other.placement.is(\.menu) && first.title == other.title }.compactMap { sections in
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
            } onFailure: { failure in
                commandLogger.error("\(String(localized: command.title)) failed: \(failure.localizedDescription)")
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
        case (.some, nil), (nil, _):
            Button(id.rawValue) {}.disabled(true).onAppear { commandLogger.warning("\(center == nil ? "No WindowRoot stands above the button of" : "No view offers") the command \(id.rawValue)") }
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
        let shortcut = center.inventory.shortcuts(running: command).first.map { ShortcutDisplayFormatter.display($0).printed }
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

private final class FindResponder: NSObject {
    var perform: (@MainActor () -> Void)?

    @objc @MainActor func performTextFinderAction(_: Any?) { perform?() }
}

private struct FindCommand: ViewModifier {
    let perform: (@MainActor () -> Void)?

    @Environment(\.findShortcut) private var shortcut

    @State private var responder = FindResponder()

    func body(content: Content) -> some View {
        content.onFieldKey(Set([shortcut?.key].compactMap(\.self)), phases: .down) { press in
            switch perform {
            case let find? where press.heldModifiers == shortcut?.modifiers:
                find()
                return true
            case .some, nil: return false
            }
        }.supplementalCommandTarget { [responder, perform] action, sender in
            let isFind = action == #selector(FindResponder.performTextFinderAction(_:)) && (sender as? any NSValidatedUserInterfaceItem)?.tag == NSTextFinder.Action.showFindInterface.rawValue
            responder.perform = perform
            return isFind && perform != nil ? responder : nil
        }
    }
}

public struct ReloadCommand: Commands {
    @FocusedValue(\.reload) private var reload

    private let placement: CommandPlacement
    private let shortcut: KeyboardShortcut?

    public init(placement: CommandPlacement = .before(.toolbar), shortcut: KeyboardShortcut? = KeyboardShortcut("r")) { (self.placement, self.shortcut) = (placement, shortcut) }

    public var body: some Commands {
        placement.commands(LocalizedStringResource.reload) { Button(LocalizedStringResource.reload) { reload?.value() }.keyboardShortcut(shortcut).disabled(reload == nil) }
    }
}

private struct ReloadTarget: ViewModifier {
    @Environment(\.refresh) private var refresh

    @State private var run = ActionRun()

    func body(content: Content) -> some View {
        let start: (@MainActor () -> Void)? = run.isRunning ? nil : refresh.map { refresh in { @MainActor in run.start(action: { _ in await refresh() }) } }
        return content.focusedValue(\.reload, start.map(Reference.init)).onDisappear { run.cancel() }
    }
}

extension FocusedValues { @Entry fileprivate var reload: Reference<@MainActor () -> Void>? }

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

extension EnvironmentValues { @Entry public var findShortcut: KeyboardShortcut? = KeyboardShortcut("f") }

extension View { func onFindCommand(perform: (@MainActor () -> Void)?) -> some View { modifier(FindCommand(perform: perform)) } }

extension View { public func offersReload() -> some View { modifier(ReloadTarget()) } }
