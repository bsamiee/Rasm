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
    static let carbon = Self(
        reservedShortcuts: { () throws(KeyboardError) in try SystemShortcut.reserved }, runLoopMode: { RunLoop.current.currentMode ?? .default },
        symbolicHotKeys: { () throws(WindowControlError) in
            try WindowControlError.catching { try ServerConnection.symbolicHotKeys.mapValues { assigned in SystemShortcut(keyCode: assigned.keyCode, flags: assigned.flags) } }
        }, isSymbolicHotKeyEnabled: { id throws(WindowControlError) in try WindowControlError.require(ServerConnection.isSymbolicHotKeyEnabled(id), or: .graphics(GraphicsStatus(.notImplemented))) },
        setSymbolicHotKey: { id, enabled throws(WindowControlError) in try WindowControlError.catching { try ServerConnection.setSymbolicHotKey(id, enabled: enabled) } },
        keyMappings: { sources throws(KeyboardError) in try UserKeyMappings.allKeyboards.observedDestinations(of: sources) },
        replaceKeyMappings: { changes, allowingUnset, beforeWrite throws(KeyboardError) in _ = try UserKeyMappings.allKeyboards.apply(changes, allowingUnset: allowingUnset, beforeWrite: beforeWrite)
        },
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

        @MainActor func retire() {
            switch availability() {
            case .cancelled: ()
            default: cancel()
            }
        }

        func isSamePress(as other: Self?) -> Bool { other?.generation == generation && other?.link == link }
    }

    private let client: HotKeyClient
    private let clock: AnyClock<Duration>
    private let broadcast: Broadcast<InputEvent>
    private let symbolic: SymbolicHotKeyReservation
    private let hyperKey: HyperKeyController
    private let logger = Logger()
    private nonisolated let suspended = Mutex(false)
    private var registered: OrderedDictionary<SystemShortcut, Registration> = [:]
    private var layouts: [KeyboardLayout] = []
    private var reserved: (shortcuts: Set<SystemShortcut>, fetchedAt: AnyClock<Duration>.Instant)?
    private weak var eventTap: EventTapRouter?

    init(
        broadcast: Broadcast<InputEvent>, client: HotKeyClient = .carbon, journal: FilePath? = nil, recovery: (executable: FilePath, arguments: [String])? = nil,
        boot: UUID? = try? ProcessInfo.processInfo.bootSessionUUID, clock: any Clock<Duration> = ContinuousClock()
    ) {
        let overrides = SystemOverrideJournal(at: journal, boot: boot, recovery: recovery)
        (self.client, self.broadcast, self.clock) = (client, broadcast, AnyClock(clock))
        symbolic = SymbolicHotKeyReservation(client: client, journal: overrides)
        hyperKey = HyperKeyController(client: client, journal: overrides)
    }

    isolated deinit { restore() }

    nonisolated var acceptsInput: Bool { suspended.withLock { active in !active } }

    var registrationAvailability: [SystemShortcut: GlobalHotKey.Availability] {
        let admitsInput = acceptsInput
        return Dictionary(
            uniqueKeysWithValues: registered.map { shortcut, entry in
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
        let resolved = try bindings.bindings.map { link throws(WindowControlError) in try WindowControlError.catching { try link.resolved(on: nextLayouts) } }
        var triggers: Set<SystemShortcut> = []
        try resolved.first { link in !triggers.insert(link.trigger).inserted }.map { link in WindowControlError.duplicateBinding(link.trigger) }?.raise()
        let changesLayout = !layouts.elementsEqual(nextLayouts) { former, next in former.matches(next) }
        let claimed = Set(resolved.lazy.filter(\.allowsReservedShortcut).map(\.trigger))
        let taken: Set<UInt32> = claimed.isEmpty ? [] : try Set(client.symbolicHotKeys().filter { _, shortcut in claimed.overlaps(shortcut) }.keys)
        let (staged, isRemapped) = try symbolic.claiming(taken) { isRewritten throws(WindowControlError) in
            reserved = changesLayout || isRewritten ? nil : reserved
            let staged = try stage(resolved, revalidating: changesLayout || isRewritten, cacheTTL: input.reservedShortcutCacheTTL)
            do throws(WindowControlError) {
                try WindowControlError.require(staged.values.allSatisfy(\.isLive), .cancelled)
                return try (staged, hyperKey.remap(input.hyperKey, onConsole: onConsole, unwinding: !compensating, compensating: compensating, whileCurrent: isCurrent))
            } catch {
                reserved = nil
                retire(staged, keeping: registered)
                throw error
            }
        }
        (self.eventTap, layouts) = (eventTap, nextLayouts)
        commit(staged, cancellingHolds: changesLayout || isRemapped)
        client.retryUnavailable()
        return BindingStore(bindings: registered.values.map(\.link))
    }

    private func stage(_ desired: [BindingLink<SystemShortcut>], revalidating: Bool, cacheTTL: Duration) throws(WindowControlError) -> OrderedDictionary<SystemShortcut, Registration> {
        let reusable = registered.filter { _, entry in entry.isLive }
        let checked = desired.filter { link in !link.allowsReservedShortcut && (revalidating || reusable[link.trigger]?.link != link) }
        let taken = checked.isEmpty ? [] : try reservedShortcuts(cacheTTL: cacheTTL)
        try checked.first { link in taken.overlaps(link.trigger) }.map { link in WindowControlError.reservedShortcut(link.trigger) }?.raise()
        var acquired: [Registration] = []
        do throws(WindowControlError) {
            let entries = try desired.map { link throws(WindowControlError) -> (SystemShortcut, Registration) in
                try WindowControlError.checkCancellation()
                switch reusable[link.trigger] {
                case let held?: return (link.trigger, Registration(link: link, generation: held.generation, availability: held.availability, cancel: held.cancel))
                case nil:
                    let entry = try register(link)
                    acquired.append(entry)
                    return (link.trigger, entry)
                }
            }
            return OrderedDictionary(uniqueKeysWithValues: entries)
        } catch {
            acquired.forEach { entry in entry.retire() }
            throw error
        }
    }

    private func register(_ link: BindingLink<SystemShortcut>) throws(WindowControlError) -> Registration {
        let generation = UUID()
        let token = try WindowControlError.catching { try client.register(link.trigger) { [weak self] phase in self?.deliver(phase, for: link.trigger, generation: generation) } }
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

    private func retire(_ entries: OrderedDictionary<SystemShortcut, Registration>, keeping current: OrderedDictionary<SystemShortcut, Registration>) {
        entries.values.filter { entry in current[entry.link.trigger]?.generation != entry.generation }.forEach { entry in entry.retire() }
    }

    private func commit(_ staged: OrderedDictionary<SystemShortcut, Registration>, cancellingHolds: Bool = false, replacing availability: [SystemShortcut: GlobalHotKey.Availability]? = nil) {
        let before = availability ?? registrationAvailability
        let previous = exchange(&registered, with: [:])
        registered = staged.mapValues { entry in
            var next = entry
            let former = previous[entry.link.trigger]
            next.isHeld = !cancellingHolds && former?.isHeld == true && entry.isSamePress(as: former)
            return next
        }
        let ended = previous.values.filter { entry in entry.isHeld && registered[entry.link.trigger]?.isHeld != true }.map { entry in InputEvent.hotKey(entry.link, phase: .cancelled) }
        let deliver = broadcast.enqueue(ended + (registrationAvailability == before ? [] : [.hotKeyAvailabilityChanged]))
        retire(previous, keeping: registered)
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
        switch suspended.withLock({ held in exchange(&held, with: active) }) {
        case active: ()
        default:
            commit(registered, cancellingHolds: active, replacing: before)
            client.retryUnavailable()
        }
    }

    // --- [KEYBOARDS]

    func setKeyboardServicePresent(_ isPresent: Bool) throws(WindowControlError) { commit(registered, cancellingHolds: try hyperKey.setServicePresent(isPresent)) }

    func remap(_ desired: HyperKeyPolicy?, onConsole: Bool = true, whileCurrent isCurrent: @Sendable () -> Bool = { true }) throws(WindowControlError) {
        commit(registered, cancellingHolds: try hyperKey.remap(desired, onConsole: onConsole, whileCurrent: isCurrent))
    }

    // --- [PRESSES]

    private func deliver(_ phase: GlobalHotKey.Phase, for shortcut: SystemShortcut, generation: UUID) {
        let entry = registered[shortcut]
        let transition = entry.flatMap { entry in entry.generation == generation ? delivery(of: phase, for: entry) : nil }
        let current = registered[shortcut]
        let applies = entry?.isSamePress(as: current) == true && entry?.isHeld == current?.isHeld
        let accepted = applies ? transition : nil
        registered[shortcut]?.isHeld = accepted?.isHeld ?? current?.isHeld ?? false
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
            && registered[shortcut].map { current in !current.isHeld && entry.isSamePress(as: current) } == true
        return isEligible ? InputEvent.hotKey(entry.link, phase: .pressed).targeted(at: tap?.desktop.focused) : nil
    }

    // --- [CLEANUP]

    @discardableResult func unregisterAll() -> WindowControlError? {
        let failure = hyperKey.restore()
        (eventTap, layouts, reserved) = (nil, [], nil)
        commit([:], cancellingHolds: true)
        return failure
    }

    @discardableResult func restore() -> WindowControlError? {
        let failure = withTaskCancellationShield { WindowControlError([unregisterAll()] + restoreSymbolicHotKeys().failures.map(Optional.some)) }
        switch failure {
        case let error?: logger.error("System keys await restoration: \(error.localizedDescription)")
        case nil: ()
        }
        return failure
    }

    @discardableResult func restoreSymbolicHotKeys() -> (restored: [UInt32], failures: [WindowControlError]) {
        reserved = nil
        return symbolic.restore()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<SystemShortcut> { fileprivate func overlaps(_ shortcut: Element) -> Bool { contains { other in other.matches(shortcut) || shortcut.matches(other) } } }
