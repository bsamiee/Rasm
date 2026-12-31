internal import Algorithms
internal import AppKit
internal import ConcurrencyExtras
private import Containers
public import Foundation
internal import IdentifiedCollections
public import Keyboard
internal import MemberwiseInit
internal import Observation
internal import OrderedCollections
internal import Search
public import SwiftUI
private import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum CommandShortcut: Hashable, Sendable {
    case keyboard(KeyboardShortcut)
    case physical(PhysicalShortcut)

    public static func key(_ key: KeyEquivalent, modifiers: EventModifiers = .command) -> Self { .keyboard(KeyboardShortcut(key, modifiers: modifiers)) }

    var chord: Self {
        switch self {
        case .keyboard(let shortcut): .key(shortcut.key, modifiers: shortcut.modifiers)
        case .physical: self
        }
    }
}

@dynamicMemberLookup public struct Command: Identifiable, Sendable {
    public struct Presentation: Equatable, Sendable {
        public var title: LocalizedStringResource
        public var subtitle: LocalizedStringResource?
        public var systemImage: String?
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
        _ id: Command.ID, _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, systemImage: String? = nil, keywords: [String] = [], role: ButtonRole? = nil,
        shortcuts: [CommandShortcut] = [], alternate: Alternate? = nil, isEnabled: Bool = true, recordsRecent: Bool = true, action: (@MainActor @Sendable () async throws(any Error) -> Void)? = nil
    ) {
        self.id = id
        self.action = action.map(Self.completing)
        presentation = Presentation(
            title: title, subtitle: subtitle, systemImage: systemImage, keywords: keywords, role: role, shortcuts: shortcuts, alternate: alternate, isEnabled: isEnabled, recordsRecent: recordsRecent)
    }

    public subscript<Value>(dynamicMember path: WritableKeyPath<Presentation, Value>) -> Value {
        get { presentation[keyPath: path] }
        set { presentation[keyPath: path] = newValue }
    }

    public var canPerform: Bool { presentation.isEnabled && action != nil }

    private static func completing(_ action: @escaping @MainActor @Sendable () async throws(any Error) -> Void) -> @MainActor @Sendable () async throws(any Error) -> Bool {
        { () async throws(any Error) in
            try await action()
            return true
        }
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

    func isDeclared(as other: Self) -> Bool { id == other.id && presentation == other.presentation && target == other.target && (action == nil) == (other.action == nil) }

    @MainActor @discardableResult public func perform() async throws(any Error) -> Bool {
        switch (action, presentation.isEnabled && !Task.isCancelled) {
        case (let action?, true): try await action()
        default: false
        }
    }
}

public enum CommandPlacement: Sendable {
    case menu
    case before(CommandGroupPlacement)
    case after(CommandGroupPlacement)
    case replacing(CommandGroupPlacement)

    var isMenu: Bool {
        switch self {
        case .menu: true
        case .before, .after, .replacing: false
        }
    }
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
    public var commands: [Command]

    public init(_ title: LocalizedStringResource, placement: CommandPlacement = .menu, scope: CommandScope = CommandScope(), @CommandBuilder commands: () -> [Command]) {
        (self.title, self.placement, self.scope, self.commands) = (title, placement, scope, commands())
    }
}

@resultBuilder public enum CommandBuilder: Sendable {
    public static func buildBlock(_ commands: [Command]...) -> [Command] { buildArray(commands) }

    public static func buildExpression(_ command: Command) -> [Command] { [command] }

    public static func buildExpression(_ commands: [Command]) -> [Command] { commands }

    public static func buildOptional(_ commands: [Command]?) -> [Command] { commands ?? [] }

    public static func buildEither(first: [Command]) -> [Command] { first }

    public static func buildEither(second: [Command]) -> [Command] { second }

    public static func buildArray(_ commands: [[Command]]) -> [Command] { commands.flatMap(\.self) }

    public static func buildLimitedAvailability(_ commands: [Command]) -> [Command] { commands }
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
        searchIndexes = Mutex((isSearchedAlike ? previous?.searchIndexes.withLock(\.self) : nil) ?? BoundedCache(capacity: cachedLocales))

        let stated = index.enumerated().flatMap { (ordinal: Int, command: Command) -> [(shortcut: CommandShortcut, id: Command.ID, rank: (Int, Int))] in
            command.presentation.shortcuts.enumerated().map { (position: Int, shortcut: CommandShortcut) in (shortcut: shortcut.chord, id: command.id, rank: (min(position, 1), ordinal)) }
        }
        let (primary, alternatives) = stated.partitioned { $0.rank.0 != 0 }
        let grouped = OrderedDictionary(grouping: chain(primary, alternatives), by: \.shortcut)
        bindings = Dictionary(uniqueKeysWithValues: grouped.compactMap { shortcut, entries in entries.first.map { first in (shortcut, (id: first.id, rank: first.rank)) } })
        collisions = grouped.flatMap { shortcut, entries in
            let ids = OrderedSet(entries.lazy.map(\.id))
            return ids.dropFirst().map { blocked in ShortcutCollision(shortcut: shortcut, command: ids[0], blocked: blocked) }
        }
    }

    subscript(id: Command.ID) -> Command? { commands[id: id] }

    // --- [BINDINGS]

    func command(matching shortcut: PhysicalShortcut, requiringSideGain side: NSEvent.ModifierFlags?) -> Command? {
        let gained = shortcut.matchModifiers.filter { flags in side.map { side in !flags.isDisjoint(with: side) } ?? true }
        let held: [PhysicalShortcut] = gained.compactMap { flags in PhysicalShortcut(keyCodes: shortcut.keyCodes, modifiers: flags) }
        let matches: [(id: Command.ID, rank: (Int, Int, Int))] = held.compactMap { candidate -> (id: Command.ID, rank: (Int, Int, Int))? in
            bindings[.physical(candidate)].map { binding in (binding.id, (binding.rank.0, -candidate.specificity, binding.rank.1)) }
        }
        let best: (id: Command.ID, rank: (Int, Int, Int))? = matches.min { left, right in left.rank < right.rank }
        return best.flatMap { match in self[match.id] }
    }

    func command(runBy shortcut: CommandShortcut) -> Command? { bindings[shortcut.chord].flatMap { self[$0.id] } }

    func shortcuts(running command: Command) -> [CommandShortcut] { command.presentation.shortcuts.filter { shortcut in bindings[shortcut.chord]?.id == command.id } }

    func shortcut(for command: Command) -> KeyboardShortcut? {
        shortcuts(running: command).firstNonNil { shortcut -> KeyboardShortcut? in
            switch shortcut {
            case .keyboard(let shortcut): shortcut
            case .physical: nil
            }
        }
    }

    // --- [DISCOVERY]

    func results(
        for query: String, in sections: [Section], recent: [Command.ID] = [], recentLimit: Int = 0, locale: Locale = .current, including: (Command) -> Bool = { _ in true }
    ) -> (scope: Character?, matcher: SearchMatcher, terms: String, groups: [(title: LocalizedStringResource, commands: [Command])]) {
        let scope = query.first.flatMap { first in sections.contains { $0.scope.prefix == first } ? first : nil }
        let terms = scope == nil ? query : String(query.dropFirst().drop(while: \.isWhitespace))
        let searched = sections.filter { section in scope == nil || section.scope.prefix == scope }
        let listed = searched.map { section in section.ids.compactMap { commands[id: $0] }.filter(including) }
        let owners = Dictionary(listed.enumerated().lazy.flatMap { owner, commands in commands.lazy.map { ($0.id, owner) } }, uniquingKeysWith: { first, _ in first })
        let matcher = SearchMatcher(terms, locale: locale)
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

    private func ranked(_ matcher: SearchMatcher, among owners: [Command.ID: Int], locale: Locale) -> [(owner: Int, commands: [Command])] {
        let index = searchIndexes.value(forKey: locale) { SearchIndex(commands.ids, locale: locale) { id in commands[id: id]?.candidate(in: locale) } }
        let found = index.ranked(matcher) { owners[$0] != nil } ?? []
        return OrderedDictionary(grouping: found) { owners[$0] }.compactMap { owner, ids in owner.map { owner in (owner, ids.compactMap { commands[id: $0] }) } }
    }

    private func recentIDs(_ ids: some Sequence<Command.ID>, limit: Int) -> OrderedSet<Command.ID> {
        OrderedSet(ids.lazy.filter { self[$0]?.presentation.recordsRecent == true }.uniqued().prefix(max(0, limit)))
    }

    func recording(_ id: Command.ID, in recent: [Command.ID], limit: Int) -> [Command.ID] { Array(recentIDs(chain(CollectionOfOne(id), recent), limit: limit)) }
}

@MainActor @Observable final class RecentCommands {
    private(set) var ids: [Command.ID]
    @ObservationIgnored private let store: (key: String, defaults: UserDefaults)?

    init(key: String?, in defaults: UserDefaults) {
        store = key.map { key in (key, defaults) }
        ids = key.flatMap(defaults.stringArray(forKey:))?.map(Command.ID.init(rawValue:)) ?? []
    }

    func isKept(under key: String?, in defaults: UserDefaults) -> Bool { store?.key == key && (store == nil || store?.defaults === defaults) }

    func replace(with next: [Command.ID]) {
        ids = next
        store?.defaults.set(next.map(\.rawValue), forKey: store?.key ?? "")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    func groupedByFirst(matching isAlike: (Element, Element) -> Bool) -> [[Element]] {
        OrderedDictionary(grouping: enumerated()) { offset, element in firstIndex { first in isAlike(first, element) } ?? offset }.values.map { group in group.map(\.element) }
    }
}

extension Tagged<Command, String> { public static var palette: Self { "interface.commands.palette" } }
