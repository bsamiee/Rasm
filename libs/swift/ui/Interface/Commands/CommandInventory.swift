internal import Algorithms
internal import AppKit
public import CasePaths
internal import ConcurrencyExtras
private import Containers
public import Foundation
public import IdentifiedCollections
public import Keyboard
internal import MemberwiseInit
internal import Observation
internal import OrderedCollections
internal import Search
public import SwiftUI
private import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum CommandShortcut: Hashable, Sendable {
    case keyboard(KeyboardShortcut)
    case physical(PhysicalShortcut)

    var chord: Self {
        switch self {
        case .keyboard(let shortcut): .key(shortcut.commandKey, modifiers: shortcut.modifiers)
        case .physical: self
        }
    }

    public static func key(_ key: KeyEquivalent, modifiers: EventModifiers = .command) -> Self { .keyboard(KeyboardShortcut(key, modifiers: modifiers)) }
}

@dynamicMemberLookup public struct Command: Identifiable, Sendable {
    public struct Presentation: Equatable, Sendable {
        public var title: LocalizedStringResource
        public var subtitle: LocalizedStringResource?
        public var icon: SymbolSource?
        public var keywords: [String]
        public var role: ButtonRole?
        public var shortcuts: [CommandShortcut]
        public var alternate: Alternate?
        public var isEnabled: Bool
        public var recordsRecent: Bool
    }

    public struct Alternate: Equatable, Sendable {
        public var command: Command.ID
        public var modifiers: EventModifiers

        public init(of command: Command.ID, holding modifiers: EventModifiers = .option) { (self.command, self.modifiers) = (command, modifiers) }
    }

    public let id: Tagged<Self, String>
    var presentation: Presentation
    private(set) var action: (@MainActor @Sendable () async throws(any Error) -> Bool)?
    private(set) var target: ConcurrencyExtras.AnyHashableSendable?

    public init(
        _ id: Command.ID, _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, icon: SymbolSource? = nil, keywords: [String] = [], role: ButtonRole? = nil,
        shortcuts: [CommandShortcut] = [], alternate: Alternate? = nil, isEnabled: Bool = true, recordsRecent: Bool = true, action: (@MainActor @Sendable () async throws(any Error) -> Void)? = nil
    ) {
        self.id = id
        self.action = action.map(Self.completing)
        presentation = Presentation(
            title: title, subtitle: subtitle, icon: icon, keywords: keywords, role: role, shortcuts: shortcuts, alternate: alternate, isEnabled: isEnabled, recordsRecent: recordsRecent)
    }

    public var canPerform: Bool { presentation.isEnabled && action != nil }

    public subscript<Value>(dynamicMember path: WritableKeyPath<Presentation, Value>) -> Value {
        get { presentation[keyPath: path] }
        set { presentation[keyPath: path] = newValue }
    }

    public func performing(isEnabled: Bool? = nil, _ action: @escaping @MainActor @Sendable () async throws(any Error) -> Void) -> Self { answering(isEnabled: isEnabled, Self.completing(action)) }

    func answering(isEnabled: Bool? = nil, _ action: @escaping @MainActor @Sendable () async throws(any Error) -> Bool) -> Self {
        var command = self
        command.action = action
        command.presentation.isEnabled = isEnabled ?? presentation.isEnabled
        return command
    }

    public func targeting<Target: Hashable & Sendable>(_ target: Target) -> Self {
        var command = self
        command.target = ConcurrencyExtras.AnyHashableSendable(Tagged<Self, Target>(rawValue: target))
        return command
    }

    @MainActor @discardableResult public func perform() async throws(any Error) -> Bool {
        switch action {
        case let action? where presentation.isEnabled && !Task.isCancelled: try await action()
        case .some, nil: false
        }
    }

    func isDeclared(as other: Self) -> Bool { id == other.id && presentation == other.presentation && target == other.target && (action == nil) == (other.action == nil) }

    private static func completing(_ action: @escaping @MainActor @Sendable () async throws(any Error) -> Void) -> @MainActor @Sendable () async throws(any Error) -> Bool {
        { () async throws(any Error) in
            try await action()
            return true
        }
    }
}

@CasePathable public enum CommandPlacement: Sendable {
    case menu
    case before(CommandGroupPlacement)
    case after(CommandGroupPlacement)
    case replacing(CommandGroupPlacement)
}

@MemberwiseInit(.public) public struct CommandScope: Hashable, Sendable {
    public var prefix: Character? = nil
    public var listsAtRest: Bool = true
    public var limit: Int? = nil
}

public struct CommandSection: Sendable {
    public var title: LocalizedStringResource
    public var placement: CommandPlacement
    public var scope: CommandScope
    public var commands: IdentifiedArrayOf<Command>

    public init(_ title: LocalizedStringResource, placement: CommandPlacement = .menu, scope: CommandScope = CommandScope(), @CommandBuilder commands: () -> [Command]) {
        (self.title, self.placement, self.scope) = (title, placement, scope)
        self.commands = IdentifiedArray(commands(), uniquingIDsWith: { _, latest in latest })
    }
}

public struct ShortcutCollision: Hashable, Sendable {
    public let shortcut: CommandShortcut
    public let command: Command.ID
    public let blocked: Command.ID
}

final class CommandInventory: Sendable {
    struct Section: Sendable {
        let title: LocalizedStringResource
        let ids: [Command.ID]
        var source: Namespace.ID?
        var scope = CommandScope()
    }

    let commands: IdentifiedArrayOf<Command>
    private let bindings: [CommandShortcut: (id: Command.ID, rank: (Int, Int))]
    let collisions: [ShortcutCollision]
    private let searchIndexes: Mutex<BoundedCache<Locale, SearchIndex<Command.ID>>>

    init(_ commands: [Command], shortcuts: [Command.ID: [CommandShortcut]] = [:], cachedLocales: Int = 4, reusing previous: CommandInventory? = nil) {
        let stating = commands.lazy.map { command in
            var command = command
            command.shortcuts = shortcuts[command.id] ?? command.shortcuts
            return command
        }
        let index = IdentifiedArray(stating, uniquingIDsWith: { _, latest in latest })
        self.commands = index
        let isSearchedAlike =
            previous?.commands.elementsEqual(index) { held, command in held.id == command.id && held.title == command.title && held.subtitle == command.subtitle && held.keywords == command.keywords }
            == true
        var indexes = (isSearchedAlike ? previous?.searchIndexes.withLock(\.self) : nil) ?? .init()
        indexes.capacity = cachedLocales
        searchIndexes = Mutex(indexes)

        let primary = index.enumerated().lazy.compactMap { ordinal, command in command.shortcuts.first.map { (shortcut: $0.chord, id: command.id, rank: (0, ordinal)) } }
        let alternatives = index.enumerated().lazy.flatMap { ordinal, command in command.shortcuts.dropFirst().lazy.map { (shortcut: $0.chord, id: command.id, rank: (1, ordinal)) } }
        let grouped = OrderedDictionary(grouping: chain(primary, alternatives), by: \.shortcut)
        bindings = Dictionary(uniqueKeysWithValues: grouped.lazy.map { shortcut, entries in (shortcut, (id: entries[0].id, rank: entries[0].rank)) })
        collisions = grouped.flatMap { shortcut, entries in
            let ids = OrderedSet(entries.lazy.map(\.id))
            return ids.dropFirst().map { blocked in ShortcutCollision(shortcut: shortcut, command: ids[0], blocked: blocked) }
        }
    }

    subscript(id: Command.ID) -> Command? { commands[id: id] }

    // --- [BINDINGS]

    func command(matching shortcut: PhysicalShortcut, requiringSideGain side: NSEvent.ModifierFlags?) -> Command? {
        let gained = shortcut.matchModifiers.lazy.filter { flags in side.map { side in !flags.isDisjoint(with: side) } ?? true }
        let matches = gained.compactMap { flags in PhysicalShortcut(keyCodes: shortcut.keyCodes, modifiers: flags) }.compactMap { [bindings] candidate -> (id: Command.ID, rank: (Int, Int, Int))? in
            bindings[.physical(candidate)].map { binding in (binding.id, (binding.rank.0, -candidate.specificity, binding.rank.1)) }
        }
        return matches.min { left, right in left.rank < right.rank }.flatMap { self[$0.id] }
    }

    func command(runBy shortcut: CommandShortcut) -> Command? { bindings[shortcut.chord].flatMap { self[$0.id] } }

    func shortcuts(running command: Command) -> some Collection<CommandShortcut> { command.shortcuts.lazy.filter { [bindings, id = command.id] in bindings[$0.chord]?.id == id } }

    // --- [DISCOVERY]

    func results(
        for query: String, in sections: [Section], recent: [Command.ID] = [], recentLimit: Int = 0, locale: Locale = .current, matching: SearchMatcher.Matching = .fuzzy,
        including: (Command) -> Bool = { _ in true }
    ) -> (scope: Character?, matcher: SearchMatcher, terms: String, groups: [(title: LocalizedStringResource, commands: [Command])]) {
        let scope = query.first.flatMap { first in sections.contains { $0.scope.prefix == first } ? first : nil }
        let terms = scope == nil ? query : String(query.dropFirst().drop(while: \.isWhitespace))
        let searched = sections.filter { section in scope == nil || section.scope.prefix == scope }
        let listed = searched.map { section in section.ids.compactMap { commands[id: $0].flatMap { including($0) ? $0 : nil } } }
        let owners = Dictionary(listed.enumerated().lazy.flatMap { owner, commands in commands.lazy.map { ($0.id, owner) } }, uniquingKeysWith: { first, _ in first })
        let locale = locale.fixedForSearch
        let matcher = SearchMatcher(terms, locale: locale, matching: matching)
        let recents = matcher.isEmpty && scope == nil ? recentIDs(recent.lazy.filter { owners[$0] != nil }, limit: recentLimit) : []
        let found =
            matcher.isEmpty
            ? searched.indices.filter { scope != nil || searched[$0].scope.listsAtRest }.map { owner in (owner: owner, commands: listed[owner].filter { !recents.contains($0.id) }) }
            : ranked(matcher, among: owners, locale: locale)
        let groups = found.map { owner, commands in
            let limit = scope == nil ? searched[owner].scope.limit : nil
            return (title: searched[owner].title, commands: Array(commands.prefix(max(0, limit ?? commands.count))))
        }
        let latest = (title: LocalizedStringResource.recent, commands: recents.compactMap { commands[id: $0] })
        return (scope, matcher, terms, ([latest] + groups).filter { group in !group.commands.isEmpty })
    }

    func recording(_ id: Command.ID, in recent: [Command.ID], limit: Int) -> [Command.ID] { Array(recentIDs(chain(CollectionOfOne(id), recent), limit: limit)) }

    private func ranked(_ matcher: SearchMatcher, among owners: [Command.ID: Int], locale: Locale) -> [(owner: Int, commands: [Command])] {
        func matches() -> [Command.ID]? {
            let index = searchIndexes.value(forKey: locale) { SearchIndex(commands.ids, locale: locale) { id in commands[id: id]?.candidate(in: locale) } }
            return index.ranked(matcher) { owners[$0] != nil }
        }
        let found =
            matches()
            ?? {
                _ = searchIndexes.withLock { $0.removeValue(forKey: locale) }
                return matches() ?? []
            }()
        return OrderedDictionary(grouping: found) { owners[$0] }.compactMap { owner, ids in owner.map { owner in (owner, ids.compactMap { commands[id: $0] }) } }
    }

    private func recentIDs(_ ids: some Sequence<Command.ID>, limit: Int) -> OrderedSet<Command.ID> {
        OrderedSet(ids.lazy.filter { self[$0]?.presentation.recordsRecent == true }.uniqued().prefix(max(0, limit)))
    }
}

@MainActor @Observable final class RecentCommands {
    private struct Store {
        let key: String
        let defaults: UserDefaults

        func save(_ ids: [Command.ID]) { defaults.set(ids.map(\.rawValue), forKey: key) }
    }

    private(set) var ids: [Command.ID]

    @ObservationIgnored private let store: Store?

    init(key: String?, in defaults: UserDefaults) {
        store = key.map { Store(key: $0, defaults: defaults) }
        ids = key.flatMap(defaults.stringArray(forKey:))?.map(Command.ID.init(rawValue:)) ?? []
    }

    func isKept(under key: String?, in defaults: UserDefaults) -> Bool { store?.key == key && (store == nil || store?.defaults === defaults) }

    func replace(with next: [Command.ID]) {
        ids = next
        store?.save(next)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@resultBuilder public enum CommandBuilder: Sendable {
    public static func buildBlock(_ commands: [Command]...) -> [Command] { buildArray(commands) }
    public static func buildExpression(_ command: Command?) -> [Command] { command.map { [$0] } ?? [] }
    public static func buildExpression(_ commands: some Sequence<Command>) -> [Command] { Array(commands) }
    public static func buildOptional(_ commands: [Command]?) -> [Command] { commands ?? [] }
    public static func buildEither(first: [Command]) -> [Command] { first }
    public static func buildEither(second: [Command]) -> [Command] { second }
    public static func buildArray(_ commands: [[Command]]) -> [Command] { commands.flatMap(\.self) }
    public static func buildLimitedAvailability(_ commands: [Command]) -> [Command] { commands }
}

extension Array {
    func groupedByFirst(matching isAlike: (Element, Element) -> Bool) -> [[Element]] {
        OrderedDictionary(grouping: indices) { index in self[..<index].firstIndex { isAlike($0, self[index]) } ?? index }.values.map { group in group.map { self[$0] } }
    }
}

extension Tagged<Command, String> { public static var palette: Self { "interface.commands.palette" } }
