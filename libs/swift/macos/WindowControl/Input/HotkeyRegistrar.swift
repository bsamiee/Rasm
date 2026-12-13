internal import Algorithms
internal import AppKit
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
public import Keyboard
internal import OrderedCollections
internal import Synchronization
internal import System
internal import WindowServer
internal import os

// --- [MODELS] --------------------------------------------------------------------------

public struct HyperKeyPolicy: Codable, Equatable, Sendable {
    public static let `default` = Self()

    public var source = HIDKeyUsage.capsLock
    public var destination = HIDKeyUsage.f18
}

struct HotKeyBinding: Hashable, Sendable {
    let id: UUID
    let shortcut: SystemShortcut
    var allowReserved = false
}

struct SymbolicHotKeyJournalEntry: Codable, Hashable, Sendable {
    let hotKeyID: UInt32
    let wasEnabled: Bool
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor struct HotKeyClient {
    var reservedShortcuts: @MainActor () throws(KeyboardError) -> Set<SystemShortcut>
    var runLoopMode: @MainActor () -> RunLoop.Mode
    var isSymbolicHotKeyEnabled: @MainActor (UInt32) throws(DesktopInputError) -> Bool
    var setSymbolicHotKey: @MainActor (UInt32, Bool) throws(DesktopInputError) -> Void
    var keyMappings: @MainActor (Set<HIDKeyUsage>) throws(KeyboardError) -> [HIDKeyUsage: [HIDKeyUsage]]
    var replaceKeyMappings: @MainActor ([HIDKeyUsage: UserKeyMappings.Change]) throws(KeyboardError) -> Void
    var register: @MainActor (SystemShortcut, @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void) throws(KeyboardError) -> AnyObject

    static let carbon = Self(
        reservedShortcuts: { () throws(KeyboardError) in try KeyboardLayout.reservedShortcuts }, runLoopMode: { RunLoop.current.currentMode ?? .default },
        isSymbolicHotKeyEnabled: { id throws(DesktopInputError) in
            switch SymbolicHotKeys.isEnabled(id) {
            case let enabled?: enabled
            case nil: throw .init(subject: "symbolic hotkey \(id)", reason: .graphics(GraphicsStatus(.notImplemented)))
            }
        },
        setSymbolicHotKey: { id, enabled throws(DesktopInputError) in
            try DesktopInputError.catching(as: DesktopInputError.Reason.windowServer) { () throws(WindowServerError) in try SymbolicHotKeys.setEnabled(id, enabled: enabled) }
        }, keyMappings: { sources throws(KeyboardError) in try UserKeyMappings.destinations(for: sources) },
        replaceKeyMappings: { changes throws(KeyboardError) in try UserKeyMappings.replace(changes) },
        register: { shortcut, handler throws(KeyboardError) in try GlobalHotKey(shortcut: shortcut, handler: handler) })
}

@MainActor final class HotkeyRegistrar {
    // --- [STATE]

    private struct Registration {
        var binding: HotKeyBinding
        let generation: UUID
        let token: AnyObject
        var held = false

        var native: GlobalHotKey? { token as? GlobalHotKey }
    }

    private struct Mapping {
        let policy: HyperKeyPolicy
        let previous: [HIDKeyUsage]
    }

    private let client: HotKeyClient
    private let journal: AtomicJournal<SymbolicHotKeyJournalEntry>?
    private let broadcast: Broadcast<InputEvent>
    private let logger = Logger()
    private nonisolated let suspended = Mutex(false)
    private var registered: OrderedDictionary<SystemShortcut, Registration> = [:]
    private var taken: [SymbolicHotKeyJournalEntry] = []
    private var mapping: Mapping?
    private var layout: KeyboardLayout?
    private var reserved: (shortcuts: Set<SystemShortcut>, fetchedAt: ContinuousClock.Instant)?
    private weak var eventTap: EventTapRouter?

    var bindings: [HotKeyBinding] { registered.values.map(\.binding) }
    nonisolated var acceptsInput: Bool { suspended.withLock { !$0 } }
    var registrationAvailability: [SystemShortcut: GlobalHotKey.Availability] {
        let admitsInput = acceptsInput
        return Dictionary(
            uniqueKeysWithValues: registered.map { shortcut, entry in
                let native = entry.native?.availability ?? .registered
                let effective: GlobalHotKey.Availability =
                    switch (admitsInput, native) {
                    case (false, .registered), (false, .appLocalWhileTracking): .suspended
                    default: native
                    }
                return (shortcut, effective)
            })
    }

    init(broadcast: Broadcast<InputEvent>, client: HotKeyClient = .carbon, journal: FilePath? = nil) {
        self.client = client
        self.journal = journal.map { path in
            AtomicJournal(path: path, encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]), decoder: JSONDecoder(dateDecodingStrategy: .iso8601))
        }
        self.broadcast = broadcast
    }

    isolated deinit {
        unregisterAll()
        do throws(DesktopInputError) { try restoreSymbolicHotKeys() } catch { logger.error("Failed to restore symbolic hotkeys: \(error.localizedDescription)") }
    }

    // --- [BINDINGS]

    func configure(bindings: BindingStore<KeyChord>, input: WindowSettings.Input, eventTap: EventTapRouter? = nil) throws(DesktopInputError) -> BindingStore<SystemShortcut> {
        let needsLayout = bindings.bindings.contains { link in
            switch link.trigger.key {
            case .character: true
            case .special, .code: false
            }
        }
        let nextLayout = try DesktopInputError.catching(as: DesktopInputError.Reason.keyLayout) { () throws(KeyboardError) in needsLayout ? try KeyboardLayout.current() : nil }
        let resolved = try DesktopInputError.catching(as: DesktopInputError.Reason.keyLayout) { () throws(KeyboardError) in
            try bindings.bindings.map { link throws(KeyboardError) in
                let shortcut = try link.trigger.shortcut(on: nextLayout)
                return BindingLink(trigger: shortcut, command: link.command, id: link.id, sequenceOriginID: link.sequenceOriginID, allowsReservedShortcut: link.allowsReservedShortcut)
            }
        }
        let desired = resolved.map { link in HotKeyBinding(id: link.id, shortcut: link.trigger, allowReserved: link.allowsReservedShortcut) }
        try validate(desired)
        let changed =
            switch (layout, nextLayout) {
            case let (old?, new?): !old.matches(new)
            case (nil, nil): false
            default: true
            }
        let previousMapping = mapping?.policy
        let staged = try withSymbolicHotKeys(input.symbolicHotKeys) { ownership, pending, systemChanged throws(DesktopInputError) in
            let staged = try stage(desired, revalidateAll: changed || systemChanged, cacheTTL: input.reservedShortcutCacheTTL)
            try record(ownership, over: pending)
            try remap(input.hyperKey)
            return staged
        }
        commit(staged, cancelHeld: changed || previousMapping != mapping?.policy)
        self.eventTap = eventTap
        layout = nextLayout
        retryUnavailable()
        return BindingStore(bindings: resolved)
    }

    func reconcile(_ desired: some Sequence<HotKeyBinding>) throws(DesktopInputError) {
        let wanted = Array(desired)
        try validate(wanted)
        commit(try stage(wanted), cancelHeld: false)
        retryUnavailable()
    }

    private func validate(_ desired: [HotKeyBinding]) throws(DesktopInputError) {
        let uses = Dictionary(desired.map { binding in (binding.shortcut, 1) }, uniquingKeysWith: +)
        switch desired.first(where: { binding in uses[binding.shortcut, default: 0] > 1 }) {
        case let duplicate?: throw .init(subject: "binding \(duplicate.id)", reason: .duplicateBinding(duplicate.shortcut))
        case nil: break
        }
    }

    private func stage(_ desired: [HotKeyBinding], revalidateAll: Bool = false, cacheTTL: Duration = .zero) throws(DesktopInputError) -> OrderedDictionary<SystemShortcut, Registration> {
        reserved = revalidateAll ? nil : reserved
        let checked = desired.filter { binding in !binding.allowReserved && (revalidateAll || registered[binding.shortcut]?.binding != binding) }
        let shortcuts = checked.isEmpty ? [] : try reservedShortcuts(cacheTTL: cacheTTL)
        switch checked.first(where: { binding in shortcuts.contains(binding.shortcut) }) {
        case let claimed?: throw .init(subject: "binding \(claimed.id)", reason: .reservedShortcut(claimed.shortcut))
        case nil: break
        }
        let entries = try desired.map { binding throws(DesktopInputError) -> (SystemShortcut, Registration) in
            let shortcut = binding.shortcut
            switch registered[shortcut] {
            case let current? where current.native?.availability != .cancelled:
                let held = current.binding.id == binding.id && current.held
                return (shortcut, Registration(binding: binding, generation: current.generation, token: current.token, held: held))
            case .some, nil:
                let generation = UUID()
                let token = try DesktopInputError.catching(as: DesktopInputError.Reason.keyLayout) { () throws(KeyboardError) in
                    try client.register(shortcut) { [weak self] kind in self?.deliver(shortcut, generation: generation, kind: kind) }
                }
                let entry = Registration(binding: binding, generation: generation, token: token)
                entry.native?.observeAvailability { [weak self] in
                    switch self {
                    case let owner? where owner.registered[shortcut]?.generation == generation: owner.broadcast.yield(.hotKeyAvailabilityChanged)
                    default: break
                    }
                }
                return (shortcut, entry)
            }
        }
        return OrderedDictionary(uniqueKeysWithValues: entries)
    }

    private func reservedShortcuts(cacheTTL: Duration) throws(DesktopInputError) -> Set<SystemShortcut> {
        let now = ContinuousClock.now
        switch reserved {
        case let cached? where now - cached.fetchedAt < cacheTTL: return cached.shortcuts
        case .some, nil:
            let shortcuts = try DesktopInputError.catching(as: DesktopInputError.Reason.keyLayout, client.reservedShortcuts)
            reserved = (shortcuts, now)
            return shortcuts
        }
    }

    private func commit(_ staged: OrderedDictionary<SystemShortcut, Registration>, cancelHeld: Bool) {
        let availability = registrationAvailability
        let previous = registered
        registered = cancelHeld ? staged.mapValues { value in Registration(binding: value.binding, generation: value.generation, token: value.token) } : staged
        previous.values.lazy.filter { entry in entry.held && (cancelHeld || self.registered[entry.binding.shortcut]?.binding.id != entry.binding.id) }.forEach { entry in
            broadcast.yield(.hotKey(bindingID: entry.binding.id, shortcut: entry.binding.shortcut, kind: .cancelled))
        }
        _ = availability == registrationAvailability ? nil : broadcast.yield(.hotKeyAvailabilityChanged)
    }

    func retainPhysicalBindings(_ current: BindingStore<SystemShortcut>, declared: BindingStore<KeyChord>) -> BindingStore<SystemShortcut> {
        let ids = Set(
            declared.bindings.compactMap { link -> UUID? in
                switch link.trigger.key {
                case .character: nil
                case .special, .code: link.id
                }
            })
        commit(registered.filter { _, entry in ids.contains(entry.binding.id) }, cancelHeld: true)
        return BindingStore(bindings: current.bindings.filter { link in ids.contains(link.id) })
    }

    func unregisterAll() {
        commit([:], cancelHeld: true)
        do throws(DesktopInputError) { try remap(nil) } catch { logger.error("Failed to restore user key mapping: \(error.localizedDescription)") }
    }

    func setSuspended(_ active: Bool) {
        let changed = suspended.withLock { value in exchange(&value, with: active) != active }
        switch (active, changed) {
        case (true, true):
            commit(registered, cancelHeld: true)
            broadcast.yield(.hotKeyAvailabilityChanged)
        case (false, true):
            retryUnavailable()
            broadcast.yield(.hotKeyAvailabilityChanged)
        default: break
        }
    }

    func retryUnavailable() { registered.values.forEach { $0.native?.retryRegistration() } }

    private func deliver(_ shortcut: SystemShortcut, generation: UUID, kind: GlobalHotKeyEventKind) {
        switch registered[shortcut] {
        case let entry? where entry.generation == generation && acceptsInput:
            let edge: GlobalHotKeyEventKind? =
                switch (kind, client.runLoopMode(), entry.held) {
                case (.pressed, let mode, false) where mode != .eventTracking: .pressed
                case (.released, let mode, true) where mode != .eventTracking: .released
                case (.pressed, .eventTracking, true), (.released, .eventTracking, true), (.repeated, .eventTracking, true), (.cancelled, _, true): .cancelled
                case (.unavailable, _, _): kind
                default: nil
                }
            _ = edge.map { edge in
                switch (edge, entry.held) {
                case (.unavailable, true): broadcast.yield(.hotKey(bindingID: entry.binding.id, shortcut: shortcut, kind: .cancelled))
                default: break
                }
                registered[shortcut]?.held = edge == .pressed
                switch edge {
                case .pressed where eventTap?.capturedKey(shortcut.keyCode) == true: break
                default: broadcast.yield(.hotKey(bindingID: entry.binding.id, shortcut: shortcut, kind: edge))
                }
            }
        default: break
        }
    }

    // --- [HYPER_KEY]

    func remap(_ desired: HyperKeyPolicy?) throws(DesktopInputError) {
        switch (mapping?.policy, desired) {
        case (nil, nil): break
        case let (old?, new?) where old == new: break
        default:
            let sources = Set([mapping?.policy.source, desired?.source].compactMap(\.self))
            let current = try DesktopInputError.catching(as: DesktopInputError.Reason.keyLayout) { () throws(KeyboardError) in try client.keyMappings(sources) }
            let stillOwned = mapping.flatMap { mapping in current[mapping.policy.source, default: []] == [mapping.policy.destination] ? mapping : nil }
            let next = desired.map { policy in
                let previous = stillOwned.flatMap { prior in prior.policy.source == policy.source ? prior.previous : nil }
                return Mapping(policy: policy, previous: previous ?? current[policy.source, default: []])
            }
            let restore = stillOwned.map { value in [value.policy.source: value.previous] } ?? [:]
            let replace = next.map { value in [value.policy.source: [value.policy.destination]] } ?? [:]
            let changes = restore.merging(replace) { _, replacement in replacement }.compactMap { source, replacement in
                let existing = current[source, default: []]
                return existing == replacement ? nil : (source, UserKeyMappings.Change(expected: existing, replacement: replacement))
            }
            try DesktopInputError.catching(as: DesktopInputError.Reason.keyLayout) { () throws(KeyboardError) in try client.replaceKeyMappings(Dictionary(uniqueKeysWithValues: changes)) }
            mapping = next
        }
    }

    // --- [SYMBOLIC_HOTKEYS]

    func takeOverSymbolicHotKeys(_ hotKeyIDs: some Sequence<UInt32>) throws(DesktopInputError) {
        let desired = try Set(pending().map(\.hotKeyID)).union(hotKeyIDs)
        try withSymbolicHotKeys(desired) { ownership, pending, _ throws(DesktopInputError) in try record(ownership, over: pending) }
    }

    private func withSymbolicHotKeys<Value>(
        _ desired: Set<UInt32>, _ install: ([SymbolicHotKeyJournalEntry], [SymbolicHotKeyJournalEntry], Bool) throws(DesktopInputError) -> Value
    ) throws(DesktopInputError) -> Value {
        let prior = try pending()
        let formerlyOwned = Set(prior.map(\.hotKeyID))
        let captured = try formerlyOwned.union(desired).sorted().map { id throws(DesktopInputError) in try SymbolicHotKeyJournalEntry(hotKeyID: id, wasEnabled: client.isSymbolicHotKeyEnabled(id)) }
        let newEntries = captured.filter { entry in !formerlyOwned.contains(entry.hotKeyID) }
        let provisional = (prior + newEntries).sorted(using: KeyPathComparator(\.hotKeyID))
        let ownership = provisional.filter { entry in desired.contains(entry.hotKeyID) }
        let goals = provisional.map { entry in desired.contains(entry.hotKeyID) ? SymbolicHotKeyJournalEntry(hotKeyID: entry.hotKeyID, wasEnabled: false) : entry }
        try record(provisional, over: prior)
        do throws(DesktopInputError) {
            switch goals.firstNonNil(applySymbolic) {
            case let (_, refusal)?: throw refusal
            case nil: break
            }
            return try install(ownership, provisional, goals != captured)
        } catch {
            let failed = captured.compactMap(applySymbolic)
            let affected = Set(failed.map { entry, _ in entry.hotKeyID })
            let recovered = (prior + newEntries.filter { entry in affected.contains(entry.hotKeyID) }).sorted(using: KeyPathComparator(\.hotKeyID))
            let failures: [DesktopInputError]
            do throws(DesktopInputError) {
                try record(recovered, over: taken)
                failures = failed.map(\.1)
            } catch { failures = failed.map(\.1) + [error] }
            switch failures.first {
            case nil: throw error
            case .some: throw .init(subject: "Hotkey configuration rollback for \(error.subject)", reason: .foundation(AggregateError(first: error, remaining: failures) as NSError))
            }
        }
    }

    @discardableResult func restoreSymbolicHotKeys() throws(DesktopInputError) -> [UInt32] {
        let prior = try pending()
        let failed = prior.compactMap(applySymbolic)
        try record(failed.map(\.0), over: prior)
        failed.forEach { entry, failure in logger.error("Failed to restore symbolic hotkey \(entry.hotKeyID): \(failure.localizedDescription)") }
        let unhandled = Set(failed.map { entry, _ in entry.hotKeyID })
        return prior.map(\.hotKeyID).filter { id in !unhandled.contains(id) }
    }

    private func applySymbolic(_ entry: SymbolicHotKeyJournalEntry) -> (SymbolicHotKeyJournalEntry, DesktopInputError)? {
        let (id, enabled) = (entry.hotKeyID, entry.wasEnabled)
        do throws(DesktopInputError) {
            switch try client.isSymbolicHotKeyEnabled(id) {
            case enabled: return nil
            default:
                reserved = nil
                try client.setSymbolicHotKey(id, enabled)
                return try client.isSymbolicHotKeyEnabled(id) == enabled ? nil : (entry, .init(subject: "symbolic hotkey \(id)", reason: .graphics(GraphicsStatus(.cannotComplete))))
            }
        } catch { return (entry, error) }
    }

    private func pending() throws(DesktopInputError) -> [SymbolicHotKeyJournalEntry] {
        switch journal {
        case let journal?: try DesktopInputError.catching(subject: journal.path.string) { try journal.load() }
        case nil: taken
        }
    }

    private func record(_ entries: [SymbolicHotKeyJournalEntry], over prior: [SymbolicHotKeyJournalEntry]) throws(DesktopInputError) {
        _ = try (entries == prior ? nil : journal).map { journal throws(DesktopInputError) in try DesktopInputError.catching(subject: journal.path.string) { try journal.save(entries) } }
        taken = entries
    }
}
