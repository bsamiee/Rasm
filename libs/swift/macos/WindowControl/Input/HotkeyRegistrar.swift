internal import Algorithms
internal import AppKit
internal import Concurrency
internal import CoreGraphics
public import CoreHID
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Host
public import Keyboard
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

public struct HyperKeyPolicy: Codable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case source
        case destination
    }

    public static let `default` = Self()

    public var source = HIDUsage.keyboardOrKeypad(.keyboardCapsLock)
    public var destination = HIDUsage.keyboardOrKeypad(.keyboardF18)

    init() {}

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let usage = { (key: CodingKeys) throws(any Error) in
            switch HIDUsage(mapping: try fields.decode(UInt64.self, forKey: key)) {
            case let usage?: usage
            case nil: throw DecodingError.dataCorruptedError(forKey: key, in: fields, debugDescription: "Expected a HID usage page and usage")
            }
        }
        (source, destination) = try (usage(.source), usage(.destination))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(source.mapping, forKey: .source)
        try fields.encode(destination.mapping, forKey: .destination)
    }
}

struct HotKeyBinding: Hashable, Sendable {
    let id: UUID
    let shortcut: SystemShortcut
    var allowReserved = false
}

struct SystemOverrides: Codable, Hashable, Sendable {
    struct SymbolicHotKey: Codable, Hashable, Sendable {
        let id: UInt32
        let wasEnabled: Bool
    }

    struct KeyMapping: Codable, Hashable, Sendable {
        let source: UInt64
        let installed: UInt64
        let previous: [UInt64]
    }

    var boot: UUID?
    var symbolicHotKeys: [SymbolicHotKey] = []
    var keyMappings: [KeyMapping] = []
}

@MainActor struct HotKeyClient {
    var reservedShortcuts: @MainActor () throws(KeyboardError) -> Set<SystemShortcut>
    var runLoopMode: @MainActor () -> RunLoop.Mode
    var symbolicHotKeys: @MainActor () -> [UInt32: SystemShortcut]
    var isSymbolicHotKeyEnabled: @MainActor (UInt32) throws(WindowControlError) -> Bool
    var setSymbolicHotKey: @MainActor (UInt32, Bool) throws(WindowControlError) -> Void
    var keyMappings: @MainActor (Set<HIDUsage>) throws(KeyboardError) -> [HIDUsage: [HIDUsage]]
    var replaceKeyMappings: @MainActor ([HIDUsage: UserKeyMappings.Change]) throws(KeyboardError) -> Void
    var register: @MainActor (SystemShortcut, @escaping @MainActor @Sendable (GlobalHotKey.Phase) -> Void) throws(KeyboardError) -> AnyObject

    static let carbon = Self(
        reservedShortcuts: { () throws(KeyboardError) in try SystemShortcut.reserved }, runLoopMode: { RunLoop.current.currentMode ?? .default },
        symbolicHotKeys: { ServerConnection.symbolicHotKeys.mapValues { assigned in SystemShortcut(keyCode: assigned.keyCode, flags: assigned.flags) } },
        isSymbolicHotKeyEnabled: { id throws(WindowControlError) in
            switch ServerConnection.isSymbolicHotKeyEnabled(id) {
            case let enabled?: enabled
            case nil: throw .graphics(GraphicsStatus(.notImplemented))
            }
        }, setSymbolicHotKey: { id, enabled throws(WindowControlError) in try WindowControlError.catching { try ServerConnection.setSymbolicHotKey(id, enabled: enabled) } },
        keyMappings: { sources throws(KeyboardError) in try UserKeyMappings.allKeyboards.destinations(of: sources) },
        replaceKeyMappings: { changes throws(KeyboardError) in try UserKeyMappings.allKeyboards.apply(changes) },
        register: { shortcut, handler throws(KeyboardError) in try GlobalHotKey(.shortcut(shortcut), handler: handler) })
}

@MainActor final class HotkeyRegistrar {
    private struct Registration {
        var binding: HotKeyBinding
        let generation: UUID
        let token: AnyObject
        var held = false

        var native: GlobalHotKey? { token as? GlobalHotKey }
    }

    private let client: HotKeyClient
    private let journal: JSONFile<SystemOverrides>?
    private let recovery: (executable: FilePath, arguments: [String])?
    private let boot: UUID?
    private let broadcast: Broadcast<InputEvent>
    private let logger = Logger()
    private nonisolated let suspended = Mutex(false)
    private var registered: OrderedDictionary<SystemShortcut, Registration> = [:]
    private var overrides: SystemOverrides
    private var exitCommand: ExitCommand?
    private var hyperKey: HyperKeyPolicy?
    private var layouts: [KeyboardLayout] = []
    private var reserved: (shortcuts: Set<SystemShortcut>, fetchedAt: ContinuousClock.Instant)?
    private weak var eventTap: EventTapRouter?

    init(
        broadcast: Broadcast<InputEvent>, client: HotKeyClient = .carbon, journal: FilePath? = nil, recovery: (executable: FilePath, arguments: [String])? = nil,
        boot: UUID? = try? ProcessInfo.processInfo.bootSessionUUID
    ) {
        self.client = client
        self.boot = boot
        self.recovery = recovery
        overrides = SystemOverrides(boot: boot)
        self.journal = journal.map { path in JSONFile(path.url) }
        self.broadcast = broadcast
    }

    isolated deinit { restore() }

    @discardableResult func restore() -> WindowControlError? { WindowControlError([unregisterAll()] + restoreSymbolicHotKeys().failures.map(Optional.some)) }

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

    // --- [BINDINGS]

    func configure(
        bindings: BindingStore<KeyChord>, input: WindowSettings.Input, eventTap: EventTapRouter? = nil, layouts observed: [KeyboardLayout]? = nil
    ) throws(WindowControlError) -> BindingStore<SystemShortcut> {
        let nextLayouts = bindings.bindings.contains { link in link.trigger.key.followsLayout } ? observed ?? KeyboardLayout.layouts() : []
        let resolved = try WindowControlError.catching {
            try bindings.bindings.map { link throws(KeyboardError) in
                let shortcut = try link.trigger.shortcut(on: nextLayouts)
                return BindingLink(trigger: shortcut, command: link.command, id: link.id, sequenceOriginID: link.sequenceOriginID, allowsReservedShortcut: link.allowsReservedShortcut)
            }
        }
        let desired = resolved.map { link in HotKeyBinding(id: link.id, shortcut: link.trigger, allowReserved: link.allowsReservedShortcut) }
        try validate(desired)
        let changed = !layouts.elementsEqual(nextLayouts) { former, next in former.matches(next) }
        let previousHyperKey = hyperKey
        let claimed = Set(desired.filter(\.allowReserved).map(\.shortcut))
        let taken = claimed.isEmpty ? [] : Set(client.symbolicHotKeys().filter { _, shortcut in claimed.contains(shortcut) }.keys)
        let staged = try withSymbolicHotKeys(taken) { ownership, systemChanged throws(WindowControlError) in
            let staged = try stage(desired, revalidateAll: changed || systemChanged, cacheTTL: input.reservedShortcutCacheTTL)
            try record(\.symbolicHotKeys, as: ownership)
            try remap(input.hyperKey)
            return staged
        }
        commit(staged, cancelHeld: changed || previousHyperKey != hyperKey)
        self.eventTap = eventTap
        layouts = nextLayouts
        GlobalHotKey.retryUnavailable()
        return BindingStore(bindings: resolved)
    }

    private func validate(_ desired: [HotKeyBinding]) throws(WindowControlError) {
        let uses = Dictionary(desired.map { binding in (binding.shortcut, 1) }, uniquingKeysWith: +)
        switch desired.first(where: { binding in uses[binding.shortcut, default: 0] > 1 }) {
        case let duplicate?: throw .duplicateBinding(duplicate.shortcut)
        case nil: ()
        }
    }

    private func stage(_ desired: [HotKeyBinding], revalidateAll: Bool, cacheTTL: Duration) throws(WindowControlError) -> OrderedDictionary<SystemShortcut, Registration> {
        reserved = revalidateAll ? nil : reserved
        let checked = desired.filter { binding in !binding.allowReserved && (revalidateAll || registered[binding.shortcut]?.binding != binding) }
        let shortcuts = checked.isEmpty ? [] : try reservedShortcuts(cacheTTL: cacheTTL)
        switch checked.first(where: { binding in shortcuts.contains(binding.shortcut) }) {
        case let claimed?: throw .reservedShortcut(claimed.shortcut)
        case nil: ()
        }
        let entries = try desired.map { binding throws(WindowControlError) -> (SystemShortcut, Registration) in
            let shortcut = binding.shortcut
            switch registered[shortcut] {
            case let current? where current.native?.availability != .cancelled:
                let held = current.binding.id == binding.id && current.held
                return (shortcut, Registration(binding: binding, generation: current.generation, token: current.token, held: held))
            case .some, nil:
                let generation = UUID()
                let token = try WindowControlError.catching { try client.register(shortcut) { [weak self] phase in self?.deliver(shortcut, generation: generation, phase: phase) } }
                return (shortcut, Registration(binding: binding, generation: generation, token: token))
            }
        }
        return OrderedDictionary(uniqueKeysWithValues: entries)
    }

    private func reservedShortcuts(cacheTTL: Duration) throws(WindowControlError) -> Set<SystemShortcut> {
        let now = ContinuousClock.now
        switch reserved {
        case let cached? where now - cached.fetchedAt < cacheTTL: return cached.shortcuts
        case .some, nil:
            let shortcuts = try WindowControlError.catching { try client.reservedShortcuts() }
            reserved = (shortcuts, now)
            return shortcuts
        }
    }

    private func commit(_ staged: OrderedDictionary<SystemShortcut, Registration>, cancelHeld: Bool) {
        let availability = registrationAvailability
        let previous = registered
        registered = cancelHeld ? staged.mapValues { value in Registration(binding: value.binding, generation: value.generation, token: value.token) } : staged
        previous.values.lazy.filter { entry in entry.held && (cancelHeld || self.registered[entry.binding.shortcut]?.binding.id != entry.binding.id) }.forEach { entry in
            broadcast.yield(.hotKey(bindingID: entry.binding.id, shortcut: entry.binding.shortcut, phase: .cancelled))
        }
        switch registrationAvailability {
        case let current where current == availability: ()
        default: broadcast.yield(.hotKeyAvailabilityChanged)
        }
    }

    func retainPhysicalBindings(_ current: BindingStore<SystemShortcut>, declared: BindingStore<KeyChord>) -> BindingStore<SystemShortcut> {
        let ids = Set(declared.bindings.filter { link in !link.trigger.key.followsLayout }.map(\.id))
        commit(registered.filter { _, entry in ids.contains(entry.binding.id) }, cancelHeld: true)
        return BindingStore(bindings: current.bindings.filter { link in ids.contains(link.id) })
    }

    func setSuspended(_ active: Bool) {
        let changed = suspended.withLock { value in exchange(&value, with: active) != active }
        switch (active, changed) {
        case (true, true):
            commit(registered, cancelHeld: true)
            broadcast.yield(.hotKeyAvailabilityChanged)
        case (false, true):
            GlobalHotKey.retryUnavailable()
            broadcast.yield(.hotKeyAvailabilityChanged)
        default: ()
        }
    }

    private func deliver(_ shortcut: SystemShortcut, generation: UUID, phase: GlobalHotKey.Phase) {
        let entry = registered[shortcut].flatMap { entry in entry.generation == generation ? entry : nil }
        let edge: GlobalHotKey.Phase? =
            switch (phase, client.runLoopMode(), entry?.held) {
            case (.pressed, let mode, false?) where mode != .eventTracking: .pressed
            case (.released, let mode, true?) where mode != .eventTracking: .released
            case (.pressed, .eventTracking, true?), (.released, .eventTracking, true?), (.repeated, .eventTracking, true?), (.cancelled, _, true?): .cancelled
            default: nil
            }
        switch (phase, entry, acceptsInput ? edge : nil) {
        case (.availability, _?, _): broadcast.yield(.hotKeyAvailabilityChanged)
        case (_, let entry?, let edge?):
            registered[shortcut]?.held = edge == .pressed
            switch edge {
            case .pressed where eventTap?.capturedKey(shortcut.keyCode) == true || eventTap?.pressSecured(shortcut) == true: ()
            default: broadcast.yield(.hotKey(bindingID: entry.binding.id, shortcut: shortcut, phase: edge))
            }
        default: ()
        }
    }

    @discardableResult func unregisterAll() -> WindowControlError? {
        commit([:], cancelHeld: true)
        do throws(WindowControlError) {
            try remap(nil)
            return nil
        } catch {
            logger.error("Failed to restore user key mapping: \(error.localizedDescription)")
            return error
        }
    }

    // --- [SYSTEM_OVERRIDES]

    func remap(_ desired: HyperKeyPolicy?) throws(WindowControlError) {
        let recorded = try pending().keyMappings
        let sources = Set(recorded.compactMap { entry in HIDUsage(mapping: entry.source) } + [desired?.source].compactMap(\.self))
        let current = try sources.isEmpty ? [:] : WindowControlError.catching { try client.keyMappings(sources) }
        let owned = recorded.filter { entry in HIDUsage(mapping: entry.source).map { source in current[source, default: []].map(\.mapping) == [entry.installed] } == true }
        let next = desired.map { policy in
            let previous = owned.first { entry in entry.source == policy.source.mapping }?.previous
            return SystemOverrides.KeyMapping(source: policy.source.mapping, installed: policy.destination.mapping, previous: previous ?? current[policy.source, default: []].map(\.mapping))
        }
        let kept = [next].compactMap(\.self)
        let restored = owned.filter { entry in entry.source != next?.source }
        let goals = restored.map { entry in (entry.source, entry.previous) } + kept.map { entry in (entry.source, [entry.installed]) }
        let changes = goals.compactMap { source, replacement in
            HIDUsage(mapping: source).flatMap { source in
                let existing = current[source, default: []]
                return existing.map(\.mapping) == replacement ? nil : (source, UserKeyMappings.Change(expected: existing, replacement: replacement.compactMap(HIDUsage.init(mapping:))))
            }
        }
        try record(\.keyMappings, as: restored + kept)
        do throws(WindowControlError) {
            switch changes.isEmpty {
            case true: ()
            case false: try WindowControlError.catching { try client.replaceKeyMappings(Dictionary(uniqueKeysWithValues: changes)) }
            }
        } catch { throw error.adding([WindowControlError.failure { () throws(WindowControlError) in try record(\.keyMappings, as: owned) }]) }
        try record(\.keyMappings, as: kept)
        hyperKey = desired
    }

    private func withSymbolicHotKeys<Value>(_ desired: Set<UInt32>, _ install: ([SystemOverrides.SymbolicHotKey], Bool) throws(WindowControlError) -> Value) throws(WindowControlError) -> Value {
        let prior = try pending().symbolicHotKeys
        let formerlyOwned = Set(prior.map(\.id))
        let captured = try formerlyOwned.union(desired).sorted().map { id throws(WindowControlError) in try SystemOverrides.SymbolicHotKey(id: id, wasEnabled: client.isSymbolicHotKeyEnabled(id)) }
        let newEntries = captured.filter { entry in !formerlyOwned.contains(entry.id) }
        let provisional = (prior + newEntries).sorted(using: KeyPathComparator(\.id))
        let ownership = provisional.filter { entry in desired.contains(entry.id) }
        let goals = provisional.map { entry in desired.contains(entry.id) ? SystemOverrides.SymbolicHotKey(id: entry.id, wasEnabled: false) : entry }
        try record(\.symbolicHotKeys, as: provisional)
        do throws(WindowControlError) {
            switch goals.firstNonNil(applySymbolic) {
            case (_, let refusal)?: throw refusal
            case nil: ()
            }
            return try install(ownership, goals != captured)
        } catch {
            let failed = captured.compactMap(applySymbolic)
            let affected = Set(failed.map { entry, _ in entry.id })
            let recovered = (prior + newEntries.filter { entry in affected.contains(entry.id) }).sorted(using: KeyPathComparator(\.id))
            throw error.adding(failed.map(\.1) + [WindowControlError.failure { () throws(WindowControlError) in try record(\.symbolicHotKeys, as: recovered) }])
        }
    }

    @discardableResult func restoreSymbolicHotKeys() -> (restored: [UInt32], failures: [WindowControlError]) {
        switch Result(catching: pending) {
        case .failure(let failure):
            logger.error("Failed to read symbolic hotkeys pending restoration: \(failure.localizedDescription)")
            return ([], [failure])
        case .success(let prior):
            let failed = prior.symbolicHotKeys.compactMap(applySymbolic)
            let unrecorded = WindowControlError.failure { () throws(WindowControlError) in try record(\.symbolicHotKeys, as: failed.map(\.0)) }
            let unhandled = Set(failed.map { entry, _ in entry.id })
            let failures = failed.map(\.1) + [unrecorded].compactMap(\.self)
            failures.forEach { failure in logger.error("System shortcuts wait to be restored: \(failure.localizedDescription)") }
            return (prior.symbolicHotKeys.map(\.id).filter { id in !unhandled.contains(id) }, failures)
        }
    }

    private func applySymbolic(_ entry: SystemOverrides.SymbolicHotKey) -> (SystemOverrides.SymbolicHotKey, WindowControlError)? {
        let (id, enabled) = (entry.id, entry.wasEnabled)
        do throws(WindowControlError) {
            switch try client.isSymbolicHotKeyEnabled(id) {
            case enabled: return nil
            default:
                reserved = nil
                try client.setSymbolicHotKey(id, enabled)
                return try client.isSymbolicHotKeyEnabled(id) == enabled ? nil : (entry, .graphics(GraphicsStatus(.cannotComplete)))
            }
        } catch { return (entry, error) }
    }

    private func pending() throws(WindowControlError) -> SystemOverrides {
        switch journal {
        case let journal?: try WindowControlError.catching { try journal.read() }.flatMap { recorded in recorded.boot == boot ? recorded : nil } ?? SystemOverrides(boot: boot)
        case nil: overrides
        }
    }

    private func record<Entry: Equatable>(_ field: WritableKeyPath<SystemOverrides, [Entry]>, as entries: [Entry]) throws(WindowControlError) {
        let prior = try pending()
        var next = prior
        next[keyPath: field] = entries
        switch (next == prior, journal) {
        case (false, let journal?): try WindowControlError.catching { try journal.write(next) }
        default: ()
        }
        do throws(Errno) {
            switch (overrides == SystemOverrides(boot: boot), next == SystemOverrides(boot: boot)) {
            case (true, false): exitCommand = try recovery.map { command throws(Errno) in try ExitCommand(command.executable, arguments: command.arguments) }
            case (false, true): try exitCommand.take()?.cancel()
            case (true, true), (false, false): ()
            }
        } catch { logger.error("The recovery of system keys after a crash waits for the next start: \(error)") }
        overrides = next
    }
}
