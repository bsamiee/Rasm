internal import Algorithms
internal import AppKit
internal import ConcurrencyExtras
private import Containers
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections
internal import Search
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct CommandID: RawRepresentable, Hashable, Codable, CodingKeyRepresentable, Sendable, ExpressibleByStringLiteral {
    public static let palette: Self = "interface.commands.palette"

    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public init(stringLiteral value: String) { self.init(rawValue: value) }
}

public enum CommandShortcut: Hashable, Sendable {
    case keyboard(KeyboardShortcut)
    case physical(PhysicalShortcut)

    public static func key(_ key: KeyEquivalent, modifiers: EventModifiers = .command) -> Self { .keyboard(KeyboardShortcut(key, modifiers: modifiers)) }

    fileprivate var chord: Self {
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
        public var command: CommandID
        public var modifiers: EventModifiers

        public init(of command: CommandID, holding modifiers: EventModifiers = .option) { (self.command, self.modifiers) = (command, modifiers) }
    }

    public let id: CommandID
    var presentation: Presentation
    private(set) var action: (@MainActor @Sendable () async throws(any Error) -> Bool)?
    private(set) var target: ConcurrencyExtras.AnyHashableSendable?

    public init(
        _ id: CommandID, _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, systemImage: String? = nil, keywords: [String] = [], role: ButtonRole? = nil,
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

    func targeting(_ target: some Hashable & Sendable) -> Self {
        var command = self
        command.target = ConcurrencyExtras.AnyHashableSendable(target)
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
    public static func buildBlock() -> [Command] { [] }

    public static func buildExpression(_ command: Command) -> [Command] { [command] }

    public static func buildExpression(_ commands: [Command]) -> [Command] { commands }

    public static func buildPartialBlock(first: [Command]) -> [Command] { first }

    public static func buildPartialBlock(accumulated: [Command], next: [Command]) -> [Command] { accumulated + next }

    public static func buildOptional(_ commands: [Command]?) -> [Command] { commands ?? [] }

    public static func buildEither(first: [Command]) -> [Command] { first }

    public static func buildEither(second: [Command]) -> [Command] { second }

    public static func buildArray(_ commands: [[Command]]) -> [Command] { commands.flatMap(\.self) }

    public static func buildLimitedAvailability(_ commands: [Command]) -> [Command] { commands }
}

public struct ShortcutCollision: Hashable, Sendable {
    public let shortcut: CommandShortcut
    public let command: CommandID
    public let blocked: CommandID
}

struct CommandInventory: Sendable {
    struct Section: Equatable, Sendable {
        let title: LocalizedStringResource
        let ids: [CommandID]
        var placement = CommandPlacement.menu
        var scope = CommandScope()

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.title == rhs.title && lhs.ids == rhs.ids && lhs.scope == rhs.scope }
    }

    private final class SearchIndexes: Sendable {
        private let storage = Mutex(BoundedCache<Locale, SearchIndex<Command>>(capacity: 4))

        func index(of commands: IdentifiedArrayOf<Command>, locale: Locale) -> SearchIndex<Command> {
            storage.withLock { cache in
                cache.value(forKey: locale) {
                    SearchIndex(commands, locale: locale) { command in command.candidate(in: locale) }
                }
            }
        }
    }

    let commands: IdentifiedArrayOf<Command>
    private let bindings: [CommandShortcut: (id: CommandID, rank: (Int, Int))]
    let collisions: [ShortcutCollision]
    private let searchIndexes = SearchIndexes()

    init(_ commands: [Command], shortcuts: [CommandID: [CommandShortcut]] = [:]) {
        let stating = commands.map { command in
            var command = command
            command.shortcuts = shortcuts[command.id] ?? command.shortcuts
            return command
        }
        let index = IdentifiedArray(stating, uniquingIDsWith: { _, latest in latest })
        self.commands = index

        let stated = index.enumerated().flatMap { (ordinal: Int, command: Command) -> [(shortcut: CommandShortcut, id: CommandID, rank: (Int, Int))] in
            command.presentation.shortcuts.enumerated().map { (position: Int, shortcut: CommandShortcut) in (shortcut: shortcut.chord, id: command.id, rank: (min(position, 1), ordinal)) }
        }
        let ranked = stated.sorted { left, right in left.rank < right.rank }
        let grouped = OrderedDictionary(grouping: ranked, by: \.shortcut)
        bindings = Dictionary(uniqueKeysWithValues: grouped.compactMap { shortcut, entries in entries.first.map { first in (shortcut, (id: first.id, rank: first.rank)) } })
        collisions = grouped.flatMap { shortcut, entries in
            let ids = Array(entries.lazy.map(\.id).uniqued())
            return ids.dropFirst().map { blocked in ShortcutCollision(shortcut: shortcut, command: ids[0], blocked: blocked) }
        }
    }

    subscript(id: CommandID) -> Command? { commands[id: id] }

    // --- [BINDINGS]

    func command(matching shortcut: PhysicalShortcut, requiringSideGain side: NSEvent.ModifierFlags?) -> Command? {
        let held = shortcut.matchModifiers.lazy.filter { flags in side.map { !flags.isDisjoint(with: $0) } ?? true }.compactMap { PhysicalShortcut(keyCodes: shortcut.keyCodes, modifiers: $0) }
        let matches = held.compactMap { candidate in bindings[.physical(candidate)].map { binding in (id: binding.id, rank: (binding.rank.0, -candidate.specificity, binding.rank.1)) } }
        return matches.min { left, right in left.rank < right.rank }.flatMap { self[$0.id] }
    }

    func command(runBy shortcut: CommandShortcut) -> Command? { bindings[shortcut.chord].flatMap { self[$0.id] } }

    func command(matching key: KeyEquivalent, modifiers: EventModifiers) -> Command? { bindings[.key(key, modifiers: modifiers)].flatMap { self[$0.id] } }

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
        for query: String, in sections: [Section], recent: [CommandID] = [], recentLimit: Int = 0, locale: Locale = .current, including: (Command) -> Bool = { _ in true }
    ) -> (scope: Character?, terms: String, groups: [(title: LocalizedStringResource, commands: [Command])]) {
        let scope = query.first.flatMap { first in sections.contains { $0.scope.prefix == first } ? first : nil }
        let terms = scope == nil ? query : String(query.dropFirst().drop(while: \.isWhitespace))
        let searched = sections.filter { section in scope == nil || section.scope.prefix == scope }
        let listed = searched.map { section in section.ids.compactMap { commands[id: $0] }.filter(including) }
        let owners = listed.enumerated().reduce(into: [CommandID: Int]()) { owners, group in group.element.forEach { command in owners[command.id] = owners[command.id] ?? group.offset } }
        let isAtRest = SearchMatcher(terms, locale: locale).isEmpty
        let resting = searched.indices.filter { owner in scope != nil || searched[owner].scope.listsAtRest }
        let recents = OrderedSet(recent.filter { owners[$0] != nil }.uniqued().prefix(isAtRest && scope == nil ? max(0, recentLimit) : 0))
        let found: [(owner: Int, commands: [Command])] =
            switch isAtRest {
            case true: resting.map { owner in (owner, listed[owner].filter { command in !recents.contains(command.id) }) }
            case false: ranked(terms, among: owners, locale: locale)
            }
        let groups = found.map { owner, commands in
            let limit = scope == nil ? searched[owner].scope.limit : nil
            return (title: searched[owner].title, commands: Array(commands.prefix(max(0, limit ?? commands.count))))
        }
        let latest = (title: LocalizedStringResource("Recent", bundle: .module), commands: recents.compactMap { commands[id: $0] })
        return (scope, terms, ([latest] + groups).filter { group in !group.commands.isEmpty })
    }

    private func ranked(_ terms: String, among owners: [CommandID: Int], locale: Locale) -> [(owner: Int, commands: [Command])] {
        let found = searchIndexes.index(of: commands, locale: locale).ranked(terms) { command in owners[command.id] != nil }
        let grouped = OrderedDictionary(grouping: found) { command in owners[command.id] }
        return grouped.compactMap { owner, commands in owner.map { owner in (owner, commands) } }
    }

    func recording(_ id: CommandID, in recent: [CommandID], limit: Int) -> [CommandID] {
        Array(chain(CollectionOfOne(id), recent).lazy.filter { self[$0]?.presentation.recordsRecent == true }.uniqued().prefix(max(0, limit)))
    }
}
