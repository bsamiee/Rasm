internal import Algorithms
internal import AppKit
internal import Carbon.HIToolbox
internal import Concurrency
internal import CoreFoundation
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class HotKeyDispatcher {
    @MainActor struct Operations {
        static let live = Self(
            install: { remove in
                let kinds = [kEventHotKeyPressed, kEventHotKeyReleased].map { kind in EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kind)) }
                var handler: EventHandlerRef?
                let status = unsafe InstallEventHandler(GetApplicationEventTarget(), HotKeyDispatcher.callback, kinds.count, kinds, nil, &handler)
                remove = unsafe handler.map { handler in { @MainActor in _ = unsafe RemoveEventHandler(handler) } }
                (status == noErr ? nil : remove.take())?()
                return status
            },
            register: { shortcut, sharing, id, unregister in
                let options = sharing == .shared ? kEventHotKeyNoOptions : kEventHotKeyExclusive
                var reference: EventHotKeyRef?
                let status = unsafe RegisterEventHotKey(
                    UInt32(shortcut.keyCode), shortcut.flags.carbon, EventHotKeyID(signature: HotKeyDispatcher.signature, id: id), GetApplicationEventTarget(), OptionBits(options), &reference)
                unregister = unsafe reference.map { reference in { @MainActor in unsafe UnregisterEventHotKey(reference) } }
                return status
            },
            local: { receive in
                NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in receive(event) ? nil : event }.map { token in { @MainActor in NSEvent.removeMonitor(token) } }
            },
            tracking: { drain in
                CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeSources.rawValue, true, 0) { _, _ in MainActor.assumeIsolated { drain() } }.map { observer in
                    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
                    return { @MainActor in CFRunLoopObserverInvalidate(observer) }
                }
            }, nextEvent: { dequeue in NSApplication.shared.nextEvent(matching: .any, until: .distantPast, inMode: .eventTracking, dequeue: dequeue) }, heldModifiers: { PhysicalKeys.heldModifiers },
            repeating: { fire in
                let (delay, interval) = (NSEvent.keyRepeatDelay, NSEvent.keyRepeatInterval)
                let isTimed = [delay, interval].allSatisfy { seconds in seconds.isFinite && seconds > 0 }
                let timer = isTimed ? Timer(fire: Date(timeIntervalSinceNow: delay), interval: interval, repeats: true) { _ in MainActor.assumeIsolated { fire() } } : nil
                return timer.map { timer in
                    RunLoop.main.add(timer, forMode: .common)
                    return { @MainActor in timer.invalidate() }
                }
            }, layouts: { KeyboardLayout.layouts() }, notifications: { KeyboardLayout.inputSourceNotifications })

        let install: @MainActor (inout (@MainActor () -> Void)?) -> Int32
        let register: @MainActor (SystemShortcut, GlobalHotKey.Options.Sharing, UInt32, inout (@MainActor () -> Int32)?) -> Int32
        let local: @MainActor (@escaping @MainActor (NSEvent) -> Bool) -> (@MainActor () -> Void)?
        let tracking: @MainActor (@escaping @MainActor () -> Void) -> (@MainActor () -> Void)?
        let nextEvent: @MainActor (Bool) -> NSEvent?
        let heldModifiers: @MainActor () -> NSEvent.ModifierFlags
        let repeating: @MainActor (@escaping @MainActor @Sendable () -> Void) -> (@MainActor () -> Void)?
        let layouts: @MainActor () -> [KeyboardLayout]
        let notifications: @MainActor () -> AsyncStream<Void>
    }

    @MemberwiseInit(.internal) @MainActor final class Listener {
        let shortcut: SystemShortcut
        let options: GlobalHotKey.Options
        let handler: @MainActor @Sendable (GlobalHotKey.Phase) -> Void

        @Init(.ignore) var availability = GlobalHotKey.Availability.unmapped

        @Init(.ignore) fileprivate var held: Press?

        var repeats: Bool { options.repeats == .systemCadence }
        var takesMenuKeys: Bool { options.menu == .appLocalWhileTracking }

        fileprivate func receive(_ phase: GlobalHotKey.Phase, for press: Press?) {
            let owns = held === press && press != nil
            let (next, admitted): (Press?, Bool) =
                switch phase {
                case .pressed where held == nil && availability != .cancelled: (press, true)
                case .pressed: (held, false)
                case .repeated: (held, owns && availability != .cancelled)
                case .released, .cancelled: (owns ? nil : held, owns)
                case .availability(let state): (held, state == availability)
                }
            held = next
            (admitted ? handler : nil)?(phase)
        }
    }

    @MainActor final class Followers {
        private let changes: Task<Void, Never>
        private var keys: [@MainActor () -> GlobalHotKey?] = []
        fileprivate(set) var layouts: [KeyboardLayout]

        fileprivate init(_ operations: Operations, onChange: @escaping @MainActor () -> Void) {
            let notifications = operations.notifications()
            layouts = operations.layouts()
            changes = Task { await notifications.prefix { _ in !Task.isCancelled }.forEach { _ in onChange() } }
        }

        deinit { changes.cancel() }

        fileprivate func add(_ key: GlobalHotKey) {
            keys.removeAll { key in key() == nil }
            keys.append { [weak key] in key }
        }

        fileprivate func move() -> [(key: GlobalHotKey, former: GlobalHotKey.Availability)] { GlobalHotKey.move(keys.compactMap { key in key() }, to: layouts) }
    }

    private enum Mode {
        case global
        case menu
        case suspended
    }

    @MainActor fileprivate final class Press {
        var stopRepeating: (@MainActor () -> Void)?

        isolated deinit { stopRepeating?() }
    }

    private struct Registration {
        var listeners: [Listener] = []
        var unregister: (@MainActor () -> OSStatus)?
        var refusal: OSStatus?
        var press: Press?

        @MainActor func withdrawn() -> Self {
            let status = unregister?() ?? noErr
            return Self(listeners: listeners, unregister: status == noErr ? nil : unregister, refusal: status == noErr ? nil : status, press: press)
        }
    }

    static let shared = HotKeyDispatcher()
    nonisolated static let acceptsInput = Mutex(true)

    private nonisolated static let signature: OSType = 0x4B4C_5954

    private nonisolated static let callback: EventHandlerUPP = { _, event, _ in
        var target = EventHotKeyID()
        let status = unsafe event.map { event in
            unsafe GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &target)
        }
        let kind = unsafe status == noErr && target.signature == signature && target.id != 0 ? GetEventKind(event) : nil
        let id = target.id
        return kind.map { kind in MainActor.assumeIsolated { shared.receive(kind, for: id) } } ?? OSStatus(eventNotHandledErr)
    }

    private let operations: Operations
    var suspensions = 0 { didSet { transition() } }

    private var trackingMenus: Set<ObjectIdentifier> = [] { didSet { transition() } }
    private var mode = Mode.global
    private var issued: UInt32 = 0
    private var issuedShortcuts: [UInt32: SystemShortcut?] = [:]
    private var menuListeners = 0
    private var publishesMode = false
    private var removeHandler: (@MainActor () -> Void)?
    private var observers: [NotificationCenter.ObservationToken] = []
    private var registrations: [SystemShortcut: Registration] = [:]
    private var work = SerialQueue<@MainActor @Sendable () -> Void>()
    private weak var followers: Followers?

    private lazy var menuKeys = MenuKeyTracker(
        operations: operations, accepts: { [weak self] shortcut in self?.registrations[shortcut]?.listeners.contains(where: \.takesMenuKeys) == true },
        send: { [weak self] phase, shortcut in self?.receive(phase, for: shortcut, in: .menu) })

    init(operations: Operations) { self.operations = operations }

    private convenience init() {
        self.init(operations: .live)
        publishesMode = true
        let center = NotificationCenter.default
        observers = [
            center.addObserver(for: NSMenu.DidBeginTrackingMessage.self) { [weak self] message in self?.tracking(ObjectIdentifier(message.menu), active: true) },
            center.addObserver(for: NSMenu.DidEndTrackingMessage.self) { [weak self] message in self?.tracking(ObjectIdentifier(message.menu), active: false) },
            center.addObserver(for: NSApplication.DidResignActiveMessage.self) { [weak self] _ in self?.deactivate() },
            center.addObserver(for: NSTextInputContext.KeyboardSelectionDidChangeMessage.self) { [weak self] _ in self?.cancelPresses() }
        ]
    }

    isolated deinit {
        registrations.values.forEach { registration in _ = registration.unregister?() }
        removeHandler?()
    }

    // --- [MODES]

    func tracking(_ menu: ObjectIdentifier, active: Bool) { _ = active ? trackingMenus.update(with: menu) : trackingMenus.remove(menu) }

    func deactivate() {
        menuKeys.cancel()
        switch mode {
        case .menu: cancelPresses()
        case .global, .suspended: break
        }
    }

    private func transition() {
        let next: Mode = suspensions > 0 ? .suspended : trackingMenus.isEmpty ? .global : .menu
        switch exchange(&mode, with: next) {
        case next: break
        default:
            Self.acceptsInput.withLock { accepts in accepts = publishesMode ? next == .global : accepts }
            endPresses()
            refresh()
        }
    }

    // --- [LAYOUTS]

    func follow(_ key: GlobalHotKey) -> Followers {
        let current = followers ?? Followers(operations) { [weak self] in self?.retryUnavailable() }
        current.add(key)
        followers = current
        return current
    }

    func retryUnavailable() {
        followers?.layouts = operations.layouts()
        refresh()
    }

    private func refresh() {
        work.append { [self] in moveFollowers(refreshingAll: true) }
        deliver()
    }

    private func moveFollowers(refreshingAll: Bool) {
        let moved = followers?.move() ?? []
        settle(refreshingAll ? Array(registrations.keys) : Array(moved.compactMap(\.key.shortcut).uniqued()))
        moved.forEach { key, former in work.append { [weak key] in key?.report(since: former) } }
    }

    // --- [REGISTRATION]

    func add(_ listener: Listener, immediately: Bool) throws(KeyboardError) -> Listener {
        let shortcut = listener.shortcut
        var registration = registrations[shortcut] ?? Registration()
        try KeyboardError.require(registration.listeners.first.map { $0.options.sharing == listener.options.sharing } ?? true, .sharingConflict(shortcut))
        removeHandler =
            switch removeHandler {
            case let installed?: installed
            case nil: try KeyboardError.checking(as: KeyboardError.eventHandler, operations.install)
            }
        registration.listeners.append(listener)
        registrations[shortcut] = registration
        menuListeners += listener.takesMenuKeys ? 1 : 0
        return try immediately ? activate(listener) : listener
    }

    private func activate(_ listener: Listener) throws(KeyboardError) -> Listener {
        let shortcut = listener.shortcut
        settle([shortcut])
        switch registrations[shortcut]?.refusal {
        case let status?:
            remove(listener, retryingFollowers: false)
            throw .hotKeyRegistration(shortcut, status)
        case nil: return listener
        }
    }

    func remove(_ listener: Listener, retryingFollowers: Bool) {
        var registration = registrations[listener.shortcut] ?? Registration()
        listener.availability = .cancelled
        registration.listeners.removeAll { other in other === listener }
        menuListeners -= listener.takesMenuKeys ? 1 : 0
        (registration.listeners.contains(where: \.repeats) ? nil : registration.press?.stopRepeating.take())?()
        registration.press = registration.listeners.isEmpty ? nil : registration.press
        registrations[listener.shortcut] = registration
        post(.cancelled, to: [listener], for: listener.held)
        switch followers {
        case .some where retryingFollowers && registration.listeners.isEmpty: work.append { [self] in moveFollowers(refreshingAll: false) }
        default: break
        }
        settle(registration.listeners.isEmpty ? [listener.shortcut] : [])
    }

    private func settle(_ changed: [SystemShortcut]) {
        changed.forEach { shortcut in
            let next = placed(registrations[shortcut] ?? Registration(), for: shortcut)
            registrations[shortcut] = next.listeners.isEmpty && next.unregister == nil ? nil : next
        }
        let wasListening = menuKeys.isListening
        menuKeys.track(mode == .menu && menuListeners > 0)
        let affected = menuKeys.isListening == wasListening ? changed : Array(registrations.keys)
        affected.lazy.compactMap { [self] shortcut in registrations[shortcut] }.forEach { registration in
            registration.listeners.forEach { listener in
                let next = availability(of: listener, in: registration)
                let former = exchange(&listener.availability, with: next)
                post(.availability(next), to: [.unmapped, next].contains(former) ? [] : [listener])
            }
        }
        deliver()
    }

    private func placed(_ registration: Registration, for shortcut: SystemShortcut) -> Registration {
        let sharing = mode == .global ? registration.listeners.first?.options.sharing : nil
        let isRegistered = registration.unregister != nil && registration.refusal == nil
        let cleared = sharing != nil && isRegistered ? registration : registration.withdrawn()
        return switch (sharing, cleared.unregister) {
        case (let sharing?, nil): registered(cleared, as: shortcut, sharing: sharing)
        case (_, _): cleared
        }
    }

    private func registered(_ registration: Registration, as shortcut: SystemShortcut, sharing: GlobalHotKey.Options.Sharing) -> Registration {
        let candidates = sequence(first: issued &+ 1) { (previous: UInt32) -> UInt32? in previous &+ 1 }
        let id: UInt32 = candidates.prefix(issuedShortcuts.count + 2).first { candidate in candidate != 0 && issuedShortcuts[candidate] == nil } ?? 0
        issued = id
        var next = registration
        var unregister: (@MainActor () -> OSStatus)?
        let status = id == 0 ? OSStatus(paramErr) : operations.register(shortcut, sharing, id, &unregister)
        switch (status, unregister) {
        case (_, let unregister?):
            next.refusal = status == noErr ? nil : status
            issuedShortcuts[id] = .some(status == noErr ? shortcut : nil)
            next.unregister = { [weak self] in
                self?.issuedShortcuts[id] = .some(nil)
                let result = unregister()
                self?.issuedShortcuts[id] = result == noErr ? nil : .some(nil)
                return result
            }
            next.unregister = status == noErr ? next.unregister : next.withdrawn().unregister
        case (noErr, nil): next.refusal = OSStatus(paramErr)
        case (_, nil): next.refusal = status
        }
        return next
    }

    private func availability(of listener: Listener, in registration: Registration) -> GlobalHotKey.Availability {
        switch (registration.refusal, registration.unregister, mode) {
        case (let status?, _, _): .unavailable(status)
        case (nil, .some, _): .registered
        case (nil, nil, .menu) where listener.takesMenuKeys && menuKeys.isListening: .appLocalWhileTracking
        case (nil, nil, _): .suspended
        }
    }

    // --- [PRESSES]

    func receive(_ kind: UInt32, for id: UInt32) -> OSStatus {
        switch (issuedShortcuts[id] ?? nil, Int(kind)) {
        case (let shortcut?, kEventHotKeyPressed): receive(.pressed, for: shortcut, in: .global)
        case (let shortcut?, kEventHotKeyReleased): receive(.released, for: shortcut, in: .global)
        case (_, _): return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    private func receive(_ phase: GlobalHotKey.Phase, for shortcut: SystemShortcut, in source: Mode) {
        switch phase {
        case _ where source != mode: return
        case .pressed: begin(shortcut)
        case .repeated: repeatPress(registrations[shortcut]?.press, of: shortcut)
        case .released, .cancelled, .availability: end(shortcut, as: phase)
        }
        deliver()
    }

    private func begin(_ shortcut: SystemShortcut) {
        switch registrations[shortcut] {
        case let registration? where registration.press == nil:
            let (press, listeners) = (Press(), registration.listeners.filter { listener in mode == .global || listener.takesMenuKeys })
            let isTimed = mode == .global && listeners.contains(where: \.repeats)
            press.stopRepeating = isTimed ? operations.repeating { [weak self, weak press] in self?.repeatPress(press, of: shortcut) } : nil
            registrations[shortcut]?.press = press
            post(.pressed, to: listeners, for: press)
        case .some, nil: break
        }
    }

    private func repeatPress(_ press: Press?, of shortcut: SystemShortcut) {
        let registration = registrations[shortcut]
        post(.repeated, to: press != nil && registration?.press === press ? registration?.listeners.filter(\.repeats) ?? [] : [], for: press)
        deliver()
    }

    private func end(_ shortcut: SystemShortcut, as phase: GlobalHotKey.Phase) {
        let press = registrations[shortcut]?.press.take()
        press?.stopRepeating.take()?()
        post(phase, to: press == nil ? [] : registrations[shortcut]?.listeners ?? [], for: press)
    }

    private func endPresses() { registrations.keys.forEach { shortcut in end(shortcut, as: .cancelled) } }

    private func cancelPresses() {
        endPresses()
        deliver()
    }

    // --- [DELIVERY]

    private func post(_ phase: GlobalHotKey.Phase, to listeners: [Listener], for press: Press? = nil) { listeners.forEach { listener in work.append { listener.receive(phase, for: press) } } }
    private func deliver() { sequence(state: false) { [self] owns in work.next(&owns) }.forEach { operation in operation() } }
}
