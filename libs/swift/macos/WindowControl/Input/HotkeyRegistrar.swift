internal import AppKit
internal import Clocks
internal import Concurrency
internal import CoreHID
internal import Desktop
internal import Encoding
internal import Foundation
internal import Host
internal import Keyboard
internal import OrderedCollections
internal import Synchronization
internal import System
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor struct HotKeyClient {
    static let live = Self(
        reservedShortcuts: { () throws(KeyboardError) in try SystemShortcut.reserved }, runLoopMode: { RunLoop.current.currentMode ?? .default },
        symbolicHotKeys: { () throws(WindowControlError) in
            try WindowControlError.catching { try ServerConnection.symbolicHotKeys().mapValues { assigned in SystemShortcut(keyCode: assigned.keyCode, flags: assigned.flags) } }
        }, isSymbolicHotKeyEnabled: { id throws(WindowControlError) in try WindowControlError.require(ServerConnection.isSymbolicHotKeyEnabled(id), or: .graphics(GraphicsStatus(.notImplemented))) },
        setSymbolicHotKey: { id, enabled throws(WindowControlError) in try WindowControlError.catching { try ServerConnection.setSymbolicHotKey(id, enabled: enabled) } },
        keyMappings: { sources throws(KeyboardError) in try UserKeyMappings.allKeyboards.observedDestinations(of: sources) },
        replaceKeyMappings: { changes, allowingUnset, beforeWrite throws(KeyboardError) in try UserKeyMappings.allKeyboards.apply(changes, allowingUnset: allowingUnset, beforeWrite: beforeWrite) },
        register: { shortcut, handler throws(KeyboardError) in
            let registration = try GlobalHotKey(.shortcut(shortcut), handler: handler)
            return ({ registration.availability }, { registration.cancel() })
        }, retryUnavailable: { GlobalHotKey.retryUnavailable() })

    var reservedShortcuts: @MainActor () throws(KeyboardError) -> Set<SystemShortcut>
    var runLoopMode: @MainActor () -> RunLoop.Mode
    var symbolicHotKeys: @MainActor () throws(WindowControlError) -> [UInt32: SystemShortcut]
    var isSymbolicHotKeyEnabled: @MainActor (UInt32) throws(WindowControlError) -> Bool
    var setSymbolicHotKey: @MainActor (UInt32, Bool) throws(WindowControlError) -> Void
    var keyMappings: @MainActor (Set<HIDUsage>) throws(KeyboardError) -> [HIDUsage: [HIDUsage]]?
    var replaceKeyMappings: @MainActor ([HIDUsage: UserKeyMappings.Change], Bool, () throws(KeyboardError) -> Void) throws(KeyboardError) -> Void

    var register:
        @MainActor (SystemShortcut, @escaping @MainActor @Sendable (GlobalHotKey.Phase) -> Void) throws(KeyboardError) -> (
            availability: @MainActor () -> GlobalHotKey.Availability, cancel: @MainActor () -> Void
        )

    var retryUnavailable: @MainActor () -> Void = {}
}

@MainActor final class HotkeyRegistrar {
    private struct Registration {
        let link: BindingLink<SystemShortcut>
        let generation: UUID
        let availability: @MainActor () -> GlobalHotKey.Availability
        let cancel: @MainActor () -> Void
        var isHeld = false

        @MainActor var isLive: Bool { availability() != .cancelled }

        func isSamePress(as other: Self?) -> Bool { other?.generation == generation && other?.link == link }
    }

    private let client: HotKeyClient
    private let clock: AnyClock<Duration>
    private let broadcast: Broadcast<InputEvent>
    private let symbolic: SystemShortcut.Reservations<WindowControlError>
    private let userKeyMapping: UserKeyMappings.Controller<WindowControlError>
    private let logger = Logger()
    private nonisolated let suspended = Atomic(false)
    private var registered: OrderedDictionary<SystemShortcut, Registration> = [:]
    private var layouts: [KeyboardLayout] = []
    private var reserved: (shortcuts: Set<SystemShortcut>, fetchedAt: AnyClock<Duration>.Instant)?
    private weak var eventTap: EventTapRouter?

    init(
        broadcast: Broadcast<InputEvent>, client: HotKeyClient = .live, journal: FilePath? = nil, recovery: (executable: FilePath, arguments: [String])? = nil,
        boot: UUID? = try? ProcessInfo.processInfo.bootSessionUUID, clock: any Clock<Duration> = ContinuousClock()
    ) {
        let overrides = SystemOverrideJournal(at: journal, boot: boot, recovery: recovery)
        (self.client, self.broadcast, self.clock) = (client, broadcast, AnyClock(clock))
        symbolic = SystemShortcut.Reservations(
            read: client.isSymbolicHotKeyEnabled, write: client.setSymbolicHotKey, pending: { () throws(WindowControlError) in try overrides.pending().symbolicHotKeys },
            record: { entries, intent throws(WindowControlError) in try overrides.record(\.symbolicHotKeys, as: entries, isIntent: intent) }, refused: .graphics(GraphicsStatus(.cannotComplete)))
        userKeyMapping = UserKeyMappings.Controller(
            read: client.keyMappings, write: client.replaceKeyMappings, pending: { () throws(WindowControlError) in try overrides.pending().keyMappings },
            record: { entries, intent throws(WindowControlError) in try overrides.record(\.keyMappings, as: entries, isIntent: intent) })
    }

    isolated deinit { restore() }

    nonisolated var acceptsInput: Bool { !suspended.load(ordering: .acquiring) }

    var registrationAvailability: [SystemShortcut: GlobalHotKey.Availability] {
        let admitsInput = acceptsInput
        return Dictionary(
            uniqueKeysWithValues: registered.lazy.map { shortcut, entry in
                let availability = entry.availability()
                return (shortcut, !admitsInput && [.registered, .appLocalWhileTracking].contains(availability) ? .suspended : availability)
            })
    }

    // --- [BINDINGS]

    func configure(
        bindings: BindingStore<KeyChord>, input: WindowSettings.Input, eventTap: EventTapRouter? = nil, layouts observed: [KeyboardLayout]? = nil, onConsole: Bool = true, compensating: Bool = false,
        whileCurrent isCurrent: @Sendable () -> Bool = { true }
    ) throws(WindowControlError) -> BindingStore<SystemShortcut> {
        let nextLayouts = observed ?? (bindings.bindings.contains { link in link.trigger.key.followsLayout } ? KeyboardLayout.layouts() : [])
        let resolved = try WindowControlError.catching {
            let links = try bindings.bindings.map { link in try link.resolved(on: nextLayouts) }
            return try OrderedDictionary(links.lazy.map { link in (link.trigger, link) }, uniquingKeysWith: { _, duplicate in throw WindowControlError.duplicateBinding(duplicate.trigger) })
        }
        let changesLayout = !layouts.elementsEqual(nextLayouts) { former, next in former.matches(next) }
        let claimed = Set(resolved.values.lazy.filter(\.allowsReservedShortcut).map(\.trigger))
        let taken: Set<UInt32> = claimed.isEmpty ? [] : try Set(client.symbolicHotKeys().lazy.compactMap { id, shortcut in claimed.overlaps(shortcut) ? id : nil })
        let (staged, isRemapped) = try symbolic.claiming(taken) { isRewritten throws(WindowControlError) in
            let revalidating = changesLayout || isRewritten
            reserved = revalidating ? nil : reserved
            let reusable = registered.filter { _, entry in entry.isLive }
            let checked = resolved.values.lazy.filter { link in !link.allowsReservedShortcut && (revalidating || reusable[link.trigger]?.link != link) }
            let unavailable = checked.isEmpty ? [] : try reservedShortcuts(cacheTTL: input.reservedShortcutCacheTTL)
            try checked.map(\.trigger).first(where: unavailable.overlaps).map(WindowControlError.reservedShortcut)?.raise()
            var acquired: [Registration] = []
            do {
                let staged = try resolved.mapValues { link in
                    try WindowControlError.checkCancellation()
                    switch reusable[link.trigger] {
                    case let held?: return Registration(link: link, generation: held.generation, availability: held.availability, cancel: held.cancel)
                    case nil:
                        let entry = try register(link)
                        acquired.append(entry)
                        return entry
                    }
                }
                try WindowControlError.require(staged.values.allSatisfy(\.isLive), .cancelled)
                return try (staged, userKeyMapping.remap(input.userKeyMapping, onConsole: onConsole, unwinding: !compensating, compensating: compensating, whileCurrent: isCurrent))
            } catch {
                reserved = nil
                acquired.lazy.filter { entry in entry.isLive }.forEach { entry in entry.cancel() }
                throw WindowControlError(error)
            }
        }
        (self.eventTap, layouts) = (eventTap, nextLayouts)
        commit(staged, cancellingHolds: changesLayout || isRemapped)
        client.retryUnavailable()
        return BindingStore(bindings: registered.values.map(\.link))
    }

    private func register(_ link: BindingLink<SystemShortcut>) throws(WindowControlError) -> Registration {
        let (generation, shortcut) = (UUID(), link.trigger)
        let token = try WindowControlError.catching { try client.register(shortcut) { [weak self] phase in self?.deliver(phase, for: shortcut, generation: generation) } }
        return Registration(link: link, generation: generation, availability: token.availability, cancel: token.cancel)
    }

    private func reservedShortcuts(cacheTTL: Duration) throws(WindowControlError) -> Set<SystemShortcut> {
        let now = clock.now
        switch reserved {
        case let cached? where cached.fetchedAt.duration(to: now) < cacheTTL: return cached.shortcuts
        case .some, nil:
            let shortcuts = try WindowControlError.catching { try client.reservedShortcuts() }
            reserved = (shortcuts, now)
            return shortcuts
        }
    }

    private func commit(_ staged: OrderedDictionary<SystemShortcut, Registration>, cancellingHolds: Bool = false, replacing availability: [SystemShortcut: GlobalHotKey.Availability]? = nil) {
        let before = availability ?? registrationAvailability
        let previous = registered
        registered = staged.mapValues { entry in
            var next = entry
            let former = previous[entry.link.trigger]
            next.isHeld = !cancellingHolds && former?.isHeld == true && entry.isSamePress(as: former)
            return next
        }
        let ended = previous.values.compactMap { entry in entry.isHeld && registered[entry.link.trigger]?.isHeld != true ? InputEvent.hotKey(entry.link, phase: .cancelled) : nil }
        let deliver = broadcast.enqueue(ended + (registrationAvailability == before ? [] : [.hotKeyAvailabilityChanged]))
        previous.lazy.filter { [registered] shortcut, entry in registered[shortcut]?.generation != entry.generation && entry.isLive }.forEach { _, entry in entry.cancel() }
        deliver?()
    }

    func retainPhysicalBindings(_ current: BindingStore<SystemShortcut>, declared: BindingStore<KeyChord>) -> BindingStore<SystemShortcut> {
        let physical = Set(declared.bindings.lazy.filter { link in !link.trigger.key.followsLayout }.compactMap { link in try? link.resolved(on: []) })
        let retained = current.bindings.filter { link in physical.contains(link) && registered[link.trigger].map { entry in entry.link == link && entry.isLive } == true }
        (reserved, layouts) = (nil, [])
        let links = Set(retained)
        commit(registered.filter { _, entry in links.contains(entry.link) }, cancellingHolds: true)
        return BindingStore(bindings: retained)
    }

    func setSuspended(_ active: Bool) {
        let before = registrationAvailability
        suspended.store(active, ordering: .releasing)
        commit(registered, cancellingHolds: active, replacing: before)
        client.retryUnavailable()
    }

    // --- [KEYBOARDS]

    func setKeyboardServicePresent(_ isPresent: Bool) throws(WindowControlError) { commit(registered, cancellingHolds: try userKeyMapping.setServicePresent(isPresent)) }

    func remap(_ desired: UserKeyMappings.Policy?, onConsole: Bool = true, whileCurrent isCurrent: @Sendable () -> Bool = { true }) throws(WindowControlError) {
        commit(registered, cancellingHolds: try userKeyMapping.remap(desired, onConsole: onConsole, whileCurrent: isCurrent))
    }

    // --- [PRESSES]

    private func deliver(_ phase: GlobalHotKey.Phase, for shortcut: SystemShortcut, generation: UUID) {
        let entry = registered[shortcut]
        let transition = entry.flatMap { entry in entry.generation == generation ? delivery(of: phase, for: entry) : nil }
        let current = registered[shortcut]
        let isUnchanged = entry.map { former in former.isSamePress(as: current) && former.isHeld == current?.isHeld } == true
        let accepted = isUnchanged ? transition : nil
        registered[shortcut]?.isHeld = accepted?.isHeld ?? (current?.isHeld == true)
        broadcast.enqueue(accepted?.events ?? [])?()
    }

    private func delivery(of phase: GlobalHotKey.Phase, for entry: Registration) -> (isHeld: Bool, events: [InputEvent])? {
        let isTracking = client.runLoopMode() == .eventTracking
        let cancelled = InputEvent.hotKey(entry.link, phase: .cancelled)
        switch phase {
        case .availability(let state):
            let ends = entry.isHeld && (isTracking || state != .registered)
            return (entry.isHeld && !ends, (ends ? [cancelled] : []) + [.hotKeyAvailabilityChanged])
        case _ where !acceptsInput: return nil
        case _ where entry.isHeld && (isTracking || phase == .cancelled): return (false, [cancelled])
        case .released where entry.isHeld: return (false, [.hotKey(entry.link, phase: .released)])
        case .pressed where !isTracking && !entry.isHeld && entry.availability() == .registered: return press(entry).map { event in (true, [event]) }
        case .cancelled, .pressed, .repeated, .released: return nil
        }
    }

    private func press(_ entry: Registration) -> InputEvent? {
        let (tap, id, shortcut) = (eventTap, eventTap?.id, entry.link.trigger)
        let isTaken = tap.map { tap in tap.capturedKey(shortcut.keyCode) || tap.pressSecured(shortcut) } == true
        let isEligible =
            !isTaken && client.runLoopMode() != .eventTracking && entry.availability() == .registered && acceptsInput && tap === eventTap && tap?.id == id && tap?.capturedKey(shortcut.keyCode) != true
        return isEligible ? InputEvent.hotKey(entry.link, phase: .pressed).targeted(at: tap?.desktop.focused) : nil
    }

    // --- [CLEANUP]

    @discardableResult func unregisterAll() -> WindowControlError? {
        let failure = userKeyMapping.restore()
        (eventTap, layouts, reserved) = (nil, [], nil)
        commit([:], cancellingHolds: true)
        return failure
    }

    @discardableResult func restore() -> WindowControlError? {
        let failure = withTaskCancellationShield { WindowControlError([unregisterAll()] + restoreSymbolicHotKeys().failures.map(Optional.some)) }
        logger.log(level: failure == nil ? .debug : .error, "Restored system keys: \(failure?.localizedDescription ?? "none left to restore")")
        return failure
    }

    @discardableResult func restoreSymbolicHotKeys() -> (restored: [UInt32], failures: [WindowControlError]) {
        reserved = nil
        return symbolic.restore()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<SystemShortcut> { fileprivate func overlaps(_ shortcut: Element) -> Bool { contains { other in other.matches(shortcut) || shortcut.matches(other) } } }
