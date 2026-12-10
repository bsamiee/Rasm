internal import Algorithms
internal import AppKit
public import Foundation
internal import OrderedCollections
internal import Search
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct Command<ID: Hashable & Sendable>: Identifiable, Sendable {
    // --- [DEFINITION]

    public let id: ID
    public let title: String
    public let subtitle: String?
    public let systemImage: String?
    public let keywords: [String]
    public let role: ButtonRole?
    public let shortcut: KeyboardShortcut?
    public let physicalShortcut: PhysicalShortcut?
    public let isEnabled: Bool
    private let action: @MainActor @Sendable () -> Void

    public init(
        id: ID,
        title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        keywords: [String] = [],
        role: ButtonRole? = nil,
        shortcut: KeyboardShortcut? = nil,
        physicalShortcut: PhysicalShortcut? = nil,
        isEnabled: Bool = true,
        action: @escaping @MainActor @Sendable () -> Void,
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.keywords = keywords
        self.role = role
        self.shortcut = shortcut
        self.physicalShortcut = physicalShortcut
        self.isEnabled = isEnabled
        self.action = action
    }

    // --- [EXECUTION]

    @MainActor
    @discardableResult
    public func perform() -> Bool {
        guard isEnabled else { return false }
        action()
        return true
    }
}

public struct ShortcutCollision<ID: Hashable & Sendable>: Equatable, Hashable, Sendable {
    public enum Tier: Hashable, CaseIterable, Sendable {
        case primary
        case alias
        case logical
    }

    public let tier: Tier
    public let physicalShortcut: PhysicalShortcut?
    public let logicalShortcut: KeyboardShortcut?
    public let existingCommand: ID
    public let conflictingCommand: ID

    public init(
        tier: Tier,
        existingCommand: ID,
        conflictingCommand: ID,
        physicalShortcut: PhysicalShortcut? = nil,
        logicalShortcut: KeyboardShortcut? = nil,
    ) {
        self.tier = tier
        self.existingCommand = existingCommand
        self.conflictingCommand = conflictingCommand
        self.physicalShortcut = physicalShortcut
        self.logicalShortcut = logicalShortcut
    }
}

public struct CommandInventory<ID: Hashable & Sendable>: Sendable {
    // --- [INDEX]

    private let byID: OrderedDictionary<ID, Command<ID>>
    private let bindings: [PhysicalShortcut: (id: ID, ordinal: Int)]
    private let aliases: [PhysicalShortcut: (id: ID, ordinal: Int)]
    public let collisions: [ShortcutCollision<ID>]

    public var commands: [Command<ID>] { byID.values.elements }
    public var hasCollisions: Bool { !collisions.isEmpty }
    var hasPhysicalShortcuts: Bool { !bindings.isEmpty || !aliases.isEmpty }

    public init(
        _ commands: [Command<ID>],
        physicalShortcuts: [(shortcut: PhysicalShortcut, command: ID)] = [],
        aliases: [(shortcut: PhysicalShortcut, command: ID)] = [],
    ) {
        let entries = commands.lazy.map { command in (command.id, command) }
        let index = OrderedDictionary(entries, uniquingKeysWith: { first, _ in first })
        byID = index

        let inlinePhysical = commands.compactMap { command in
            command.physicalShortcut.map { shortcut in (shortcut: shortcut, command: command.id) }
        }
        let allPrimary = physicalShortcuts + inlinePhysical

        let primaryRegistration = Self.registerPhysical(allPrimary, index: index, tier: .primary)
        let aliasRegistration = Self.registerPhysical(aliases, index: index, tier: .alias)
        let logicalCollisions = Self.detectLogicalCollisions(in: index.values.elements)

        bindings = primaryRegistration.map
        self.aliases = aliasRegistration.map
        collisions = primaryRegistration.collisions + aliasRegistration.collisions + logicalCollisions
    }

    public subscript(id: ID) -> Command<ID>? { byID[id] }

    public func command(boundTo shortcut: PhysicalShortcut) -> Command<ID>? {
        bindings[shortcut].flatMap { binding in byID[binding.id] }
    }

    func command(matching shortcut: PhysicalShortcut, requiringSideGain: NSEvent.ModifierFlags?) -> Command<ID>? {
        let candidates = shortcut.matchModifiers.compactMap { modifiers -> PhysicalShortcut? in
            if let requiringSideGain, modifiers.isDisjoint(with: requiringSideGain) { return nil }
            return PhysicalShortcut(keyCodes: shortcut.keyCodes, modifiers: modifiers)
        }
        func best(in tier: [PhysicalShortcut: (id: ID, ordinal: Int)]) -> ID? {
            candidates.lazy
                .compactMap { candidate -> (id: ID, rank: (Int, Int))? in
                    tier[candidate].map { binding in (binding.id, (-candidate.specificity, binding.ordinal)) }
                }
                .min { left, right in left.rank < right.rank }?
                .id
        }
        let id = best(in: bindings) ?? best(in: aliases)
        return id.flatMap { identifier in byID[identifier] }
    }

    private static func registerPhysical(
        _ shortcuts: [(shortcut: PhysicalShortcut, command: ID)],
        index: OrderedDictionary<ID, Command<ID>>,
        tier: ShortcutCollision<ID>.Tier,
    ) -> (map: [PhysicalShortcut: (id: ID, ordinal: Int)], collisions: [ShortcutCollision<ID>]) {
        let valid = shortcuts.enumerated().filter { _, binding in index[binding.command] != nil }
        let grouped = OrderedDictionary(grouping: valid, by: \.element.shortcut)
        let map = Dictionary(
            uniqueKeysWithValues: grouped.map { shortcut, entries in
                (shortcut, (id: entries[0].element.command, ordinal: entries[0].offset))
            }
        )
        let collisions = grouped.flatMap { shortcut, entries in
            let winner = entries[0].element.command
            return entries.dropFirst().compactMap { _, binding in
                binding.command == winner
                    ? nil
                    : ShortcutCollision(
                        tier: tier,
                        existingCommand: winner,
                        conflictingCommand: binding.command,
                        physicalShortcut: shortcut,
                    )
            }
        }
        return (map, collisions)
    }

    private static func detectLogicalCollisions(in commands: [Command<ID>]) -> [ShortcutCollision<ID>] {
        let withShortcuts = commands.compactMap { command in
            command.shortcut.map { shortcut in (shortcut: shortcut, id: command.id) }
        }
        let grouped = OrderedDictionary(grouping: withShortcuts, by: \.shortcut)
        return grouped.flatMap { shortcut, entries in
            let winner = entries[0].id
            return entries.dropFirst().compactMap { entry in
                entry.id == winner
                    ? nil
                    : ShortcutCollision(
                        tier: .logical,
                        existingCommand: winner,
                        conflictingCommand: entry.id,
                        logicalShortcut: shortcut,
                    )
            }
        }
    }

    // --- [DISCOVERY]

    public func results(
        query: String,
        recent: [ID] = [],
        recentLimit: Int? = nil,
        limit: Int? = nil,
        locale: Locale = .current,
        including: (Command<ID>) -> Bool = { _ in true },
    ) -> [Command<ID>] {
        if let limit, limit <= 0 { return [] }
        let maximum = limit.flatMap { value in value < byID.count ? value : nil }
        let matcher = SearchMatcher(query, locale: locale)
        guard matcher.isEmpty else {
            return matcher.ranked(byID.values, limit: maximum) { command in
                guard including(command) else { return nil }
                return (command.title, command.keywords, command.subtitle)
            }
        }
        let budget = max(0, min(recentLimit ?? Int.max, maximum ?? Int.max))
        let eligible = OrderedDictionary(
            uniqueKeysWithValues: byID.values.lazy.filter(including).map { command in (command.id, command) }
        )
        let preferred = OrderedSet(recent.lazy.filter { id in eligible[id] != nil }.uniqued().prefix(budget))
        let preferredCommands = preferred.compactMap { id in eligible[id] }
        let remaining = eligible.values.lazy.filter { command in !preferred.contains(command.id) }
        return Array(chain(preferredCommands, remaining).prefix(maximum ?? Int.max))
    }

    public func recording(_ id: ID, in recent: [ID], limit: Int) -> [ID] {
        guard limit > 0 else { return [] }
        return Array(chain(CollectionOfOne(id), recent).lazy.filter { byID[$0] != nil }.uniqued().prefix(limit))
    }
}
