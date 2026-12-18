internal import Algorithms
internal import AppKit
internal import ConcurrencyExtras
private import Containers
public import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Search
public import SwiftUI
private import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct CommandID: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral {
    public static let palette: Self = "interface.commands.palette"

    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public init(stringLiteral value: String) { self.init(rawValue: value) }
}

public struct Command: Identifiable, Sendable {
    // --- [DEFINITION]

    struct Presentation: Equatable, Sendable {
        let title: LocalizedStringResource
        let subtitle: LocalizedStringResource?
        let systemImage: String?
        let keywords: [String]
        let role: ButtonRole?
        let shortcut: KeyboardShortcut?
        let physicalShortcut: PhysicalShortcut?
        let physicalAliases: [PhysicalShortcut]
        let isEnabled: Bool
        let recordsRecent: Bool
    }

    public let id: CommandID
    let presentation: Presentation
    let action: @MainActor @Sendable () async throws(any Error) -> Void
    private(set) var target: ConcurrencyExtras.AnyHashableSendable?

    private init(id: CommandID, presentation: Presentation, target: ConcurrencyExtras.AnyHashableSendable?, action: @escaping @MainActor @Sendable () async throws(any Error) -> Void) {
        self.id = id
        self.presentation = presentation
        self.target = target
        self.action = action
    }

    public init<Failure: Error>(
        _ id: CommandID, _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, systemImage: String? = nil, keywords: [String] = [], role: ButtonRole? = nil,
        shortcut: KeyboardShortcut? = nil, physicalShortcut: PhysicalShortcut? = nil, physicalAliases: [PhysicalShortcut] = [], isEnabled: Bool = true, recordsRecent: Bool = true,
        action: @escaping @MainActor @Sendable () async throws(Failure) -> Void
    ) {
        self.init(
            id: id,
            presentation: Presentation(
                title: title, subtitle: subtitle, systemImage: systemImage, keywords: keywords, role: role, shortcut: shortcut, physicalShortcut: physicalShortcut, physicalAliases: physicalAliases,
                isEnabled: isEnabled, recordsRecent: recordsRecent), target: nil, action: { () async throws(any Error) in try await action() })
    }

    // --- [EXECUTION]

    func targeting(_ target: some Hashable & Sendable) -> Self {
        var command = self
        command.target = ConcurrencyExtras.AnyHashableSendable(target)
        return command
    }

    func replacingAction(_ action: @escaping @MainActor @Sendable () async throws(any Error) -> Void) -> Self {
        Self(id: id, presentation: presentation, target: target, action: action)
    }

    @MainActor @discardableResult public func perform() async throws(any Error) -> Bool {
        switch (presentation.isEnabled, Task.isCancelled) {
        case (true, false):
            try await action()
            return true
        default: return false
        }
    }
}

struct ShortcutCollision: Equatable, Sendable {
    enum Tier: Equatable, Sendable {
        case primary
        case alias
        case logical
    }

    let tier: Tier
    let existingCommand: CommandID
    let conflictingCommand: CommandID
}

struct CommandInventory: Sendable {
    // --- [BINDINGS]

    private struct LogicalChord: Hashable, Sendable {
        let key: KeyEquivalent
        let modifiers: EventModifiers

        func hash(into hasher: inout Hasher) {
            hasher.combine(key)
            hasher.combine(modifiers.rawValue)
        }
    }

    private final class CandidateCache: Sendable {
        private let storage = Mutex(BoundedCache<Locale, [CommandID: SearchableCandidate]>(capacity: 4))

        func candidates(for commands: IdentifiedArrayOf<Command>, locale: Locale) -> [CommandID: SearchableCandidate] {
            storage.withLock { cache in
                cache.touch(locale)
                    ?? {
                        let built = Dictionary(
                            uniqueKeysWithValues: commands.map { command in
                                let display = command.presentation
                                let title = CommandInventory.localized(display.title, in: locale)
                                let subtitle = display.subtitle.map { CommandInventory.localized($0, in: locale) }
                                return (command.id, SearchableCandidate(title: title, keywords: display.keywords, subtitle: subtitle))
                            })
                        cache[locale] = built
                        return built
                    }()
            }
        }
    }

    let commands: IdentifiedArrayOf<Command>
    private let physical: [PhysicalShortcut: (id: CommandID, ordinal: Int)]
    private let aliases: [PhysicalShortcut: (id: CommandID, ordinal: Int)]
    private let logical: [LogicalChord: CommandID]
    let collisions: [ShortcutCollision]
    private let candidateCache = CandidateCache()

    init(_ commands: [Command]) {
        let index = IdentifiedArray(commands, uniquingIDsWith: { _, latest in latest })
        self.commands = index

        let primary = Self.register(index.compactMap { command in command.presentation.physicalShortcut.map { ($0, command.id) } }, tier: .primary)
        let alternate = Self.register(index.flatMap { command in command.presentation.physicalAliases.map { ($0, command.id) } }, tier: .alias)
        let keyEquivalent = Self.register(index.compactMap { command in command.presentation.shortcut.map { (LogicalChord(key: $0.key, modifiers: $0.modifiers), command.id) } }, tier: .logical)
        physical = primary.bindings
        aliases = alternate.bindings
        logical = keyEquivalent.bindings.mapValues(\.id)
        collisions = primary.collisions + alternate.collisions + keyEquivalent.collisions
    }

    subscript(id: CommandID) -> Command? { commands[id: id] }

    func command(matching shortcut: PhysicalShortcut, requiringSideGain side: NSEvent.ModifierFlags?) -> Command? {
        let candidates = shortcut.matchModifiers.lazy.filter { flags in side.map { !flags.isDisjoint(with: $0) } ?? true }.compactMap { PhysicalShortcut(keyCodes: shortcut.keyCodes, modifiers: $0) }

        func best(in tier: [PhysicalShortcut: (id: CommandID, ordinal: Int)]) -> CommandID? {
            let matches = candidates.compactMap { candidate -> (id: CommandID, rank: (Int, Int))? in tier[candidate].map { binding in (binding.id, (-candidate.specificity, binding.ordinal)) } }
            return matches.min { lhs, rhs in lhs.rank < rhs.rank }?.id
        }

        return (best(in: physical) ?? best(in: aliases)).flatMap { self[$0] }
    }

    func shortcut(for command: Command) -> KeyboardShortcut? {
        command.presentation.shortcut.flatMap { shortcut in logical[LogicalChord(key: shortcut.key, modifiers: shortcut.modifiers)] == command.id ? shortcut : nil }
    }

    func command(matching key: KeyEquivalent, modifiers: EventModifiers) -> Command? { logical[LogicalChord(key: key, modifiers: modifiers)].flatMap { self[$0] } }

    private static func register<Shortcut: Hashable>(
        _ shortcuts: [(Shortcut, CommandID)], tier: ShortcutCollision.Tier
    ) -> (bindings: [Shortcut: (id: CommandID, ordinal: Int)], collisions: [ShortcutCollision]) {
        let grouped = OrderedDictionary(grouping: shortcuts.enumerated(), by: \.element.0)
        let bindings = Dictionary(uniqueKeysWithValues: grouped.compactMap { shortcut, entries in entries.first.map { first in (shortcut, (id: first.element.1, ordinal: first.offset)) } })
        let collisions = grouped.values.flatMap { entries -> [ShortcutCollision] in
            entries.first.map { first in
                entries.dropFirst().map(\.element.1).uniqued().filter { $0 != first.element.1 }.map { ShortcutCollision(tier: tier, existingCommand: first.element.1, conflictingCommand: $0) }
            } ?? []
        }
        return (bindings, collisions)
    }

    // --- [DISCOVERY]

    func results(query: String, recent: [CommandID] = [], recentLimit: Int? = nil, limit: Int? = nil, locale: Locale = .current, including: (Command) -> Bool = { _ in true }) -> [Command] {
        let eligible = commands.filter(including)
        let maximum = min(max(0, limit ?? eligible.count), eligible.count)
        let matcher = SearchMatcher(query, locale: locale)
        switch (maximum, matcher.isEmpty) {
        case (0, _): return []
        case (_, true):
            let budget = min(max(0, recentLimit ?? maximum), maximum)
            let preferred = OrderedSet(recent.lazy.filter { eligible[id: $0] != nil }.uniqued().prefix(budget))
            return Array(chain(preferred.lazy.compactMap { eligible[id: $0] }, eligible.lazy.filter { command in !preferred.contains(command.id) }).prefix(maximum))
        case (_, false):
            let candidates = candidateCache.candidates(for: commands, locale: locale)
            return matcher.ranked(eligible, limit: maximum) { command in
                candidates[command.id]
                    ?? {
                        let display = command.presentation
                        return SearchableCandidate(
                            title: Self.localized(display.title, in: locale), keywords: display.keywords, subtitle: display.subtitle.map { Self.localized($0, in: locale) })
                    }()
            }
        }
    }

    func recording(_ id: CommandID, in recent: [CommandID], limit: Int) -> [CommandID] {
        Array(chain(CollectionOfOne(id), recent).lazy.filter { self[$0]?.presentation.recordsRecent == true }.uniqued().prefix(max(0, limit)))
    }

    private static func localized(_ text: LocalizedStringResource, in locale: Locale) -> String {
        var text = text
        text.locale = locale
        return String(localized: text)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
