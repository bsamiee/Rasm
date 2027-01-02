internal import Algorithms
internal import AppKit
internal import Carbon.HIToolbox
internal import Concurrency
internal import CoreFoundation
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import OrderedCollections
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

        @Init(.ignore) fileprivate weak var held: Press?

        var repeats: Bool { options.repeats == .systemCadence }
        var takesMenuKeys: Bool { options.menu == .appLocalWhileTracking }

        fileprivate func receive(_ phase: GlobalHotKey.Phase, for press: Press?) {
            let owns = press != nil && held === press
            let live = availability != .cancelled && press?.participants.isEmpty == false
            switch phase {
            case .pressed where held == nil && live: held = press
            case .repeated where owns && live, .availability(availability):
                handler(phase)
                return
            case .released where owns, .cancelled where owns: held = nil
            default: return
            }
            handler(phase)
        }
    }

    @MainActor final class Followers {
        private let changes: Task<Void, Never>
        private var keys: OrderedDictionary<ObjectIdentifier, @MainActor () -> GlobalHotKey?> = [:]
        fileprivate(set) var layouts: [KeyboardLayout]

        fileprivate init(_ operations: Operations, onChange: @escaping @MainActor () -> Void) {
            let notifications = operations.notifications()
            layouts = operations.layouts()
            changes = Task { await notifications.prefix { _ in !Task.isCancelled }.forEach { _ in onChange() } }
        }

        deinit { changes.cancel() }

        func add(_ key: GlobalHotKey) { keys[ObjectIdentifier(key)] = { [weak key] in key } }
        func remove(_ key: GlobalHotKey) { keys[ObjectIdentifier(key)] = nil }

        fileprivate func refresh(_ next: [KeyboardLayout]) -> Bool { exchange(&layouts, with: next) != next }

        fileprivate func move() -> [(key: GlobalHotKey, former: GlobalHotKey.Availability)] { GlobalHotKey.move(keys.values.compactMap { key in key() }, to: layouts) }
    }

    private enum Mode {
        case global
        case menu
        case suspended
    }

    @MainActor fileprivate final class Press {
        var participants: [Listener]
        var stopRepeating: (@MainActor () -> Void)?

        init(_ participants: [Listener]) { self.participants = participants }

        isolated deinit { stopRepeating?() }
    }

    private struct Registration {
        var listeners: [Listener] = []
        struct Handle {
            let id: UInt32
            let sharing: GlobalHotKey.Options.Sharing
            let unregister: @MainActor () -> OSStatus
        }

        enum State {
            case idle
            case installed(Handle)
            case refused(OSStatus, retained: Handle?)
        }

        var state = State.idle
        var press: Press?

        var handle: Handle? {
            switch state {
            case .idle: nil
            case .installed(let handle): handle
            case .refused(_, let handle): handle
            }
        }

        var refusal: OSStatus? {
            switch state {
            case .refused(let status, _): status
            case .installed, .idle: nil
            }
        }
    }

    static let shared = HotKeyDispatcher()
    nonisolated static let acceptsInput = Mutex(true)

    private nonisolated static let signature = OSType.random(in: 1 ... .max)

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
    private var menuShortcuts: Set<SystemShortcut> = []
    private var publishesMode = false
    private var removeHandler: (@MainActor () -> Void)?
    private var observers: [NotificationCenter.ObservationToken] = []
    private var registrations: [SystemShortcut: Registration] = [:]
    private var work = SerialQueue<@MainActor @Sendable () -> Void>()
    private weak var followers: Followers?

    private lazy var menuKeys = MenuKeyTracker(
        operations: operations, accepts: { [weak self] shortcut in self?.menuShortcuts.contains(shortcut) == true }, send: { [weak self] prior, claim in self?.receiveMenu(prior, claim) })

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
        registrations.values.forEach { registration in _ = registration.handle?.unregister() }
        removeHandler?()
    }

    // --- [MODES]

    func tracking(_ menu: ObjectIdentifier, active: Bool) { _ = active ? trackingMenus.update(with: menu) : trackingMenus.remove(menu) }

    func deactivate() {
        menuKeys.cancel()
        switch mode {
        case .menu: cancelPresses()
        case .global, .suspended: return
        }
    }

    private func transition() {
        let next: Mode = suspensions > 0 ? .suspended : trackingMenus.isEmpty ? .global : .menu
        switch exchange(&mode, with: next) {
        case next: return
        default:
            Self.acceptsInput.withLock { accepts in accepts = publishesMode ? next == .global : accepts }
            endPresses()
            moveFollowers(refreshingAll: true)
        }
    }

    // --- [LAYOUTS]

    func followLayouts() -> Followers {
        let current = followers ?? Followers(operations) { [weak self] in self?.retryUnavailable() }
        followers = current
        return current
    }

    func retryUnavailable() {
        defer { moveFollowers(refreshingAll: true) }
        switch followers {
        case let followers? where followers.refresh(operations.layouts()): endPresses()
        default: return
        }
    }

    private func moveFollowers(refreshingAll: Bool) {
        let moved = followers?.move() ?? []
        settle(refreshingAll ? Array(registrations.keys) : Array(moved.compactMap(\.key.shortcut).uniqued()))
        moved.lazy.filter { key, former in key.availability != former }.forEach { key, _ in work.append { [weak key, state = key.availability] in key?.report(state) } }
        deliver()
    }

    // --- [REGISTRATION]

    func add(_ listener: Listener, immediately: Bool) throws(KeyboardError) -> Listener {
        let shortcut = listener.shortcut
        var registration = registrations[shortcut] ?? Registration()
        try KeyboardError.require(registration.listeners.first.map { $0.options.sharing == listener.options.sharing } ?? true, .sharingConflict(shortcut))
        removeHandler =
            switch removeHandler {
            case let installed?: installed
            case nil:
                try KeyboardError.checking(as: KeyboardError.eventHandler) { remove in
                    let status = operations.install(&remove)
                    switch status {
                    case noErr: return status
                    default:
                        remove.take()?()
                        return status
                    }
                }
            }
        registration.listeners.append(listener)
        registrations[shortcut] = registration
        return try immediately ? activate(listener) : listener
    }

    private func activate(_ listener: Listener) throws(KeyboardError) -> Listener {
        settle([listener.shortcut])
        switch registrations[listener.shortcut]?.refusal {
        case let status?:
            remove(listener)
            throw .hotKeyRegistration(listener.shortcut, status)
        case nil: return listener
        }
    }

    func cancel(_ listeners: [Listener]) {
        listeners.forEach { listener in remove(listener) }
        let vacancies = listeners.map(\.shortcut).uniqued().filter { shortcut in registrations[shortcut]?.listeners.isEmpty != false }
        vacancies.forEach { shortcut in
            switch registrations[shortcut] {
            case let registration? where registration.refusal == nil: store(withdrawn(registration), for: shortcut)
            default: return
            }
        }
        switch followers {
        case .some where !vacancies.isEmpty: moveFollowers(refreshingAll: false)
        default:
            settle([])
            deliver()
        }
    }

    func remove(_ listener: Listener) {
        var registration = registrations[listener.shortcut] ?? Registration()
        listener.availability = .cancelled
        registration.listeners.removeAll { other in other === listener }
        registration.press?.participants.removeAll { other in other === listener }
        let stop = registration.press?.participants.contains(where: \.repeats) == true ? nil : registration.press?.stopRepeating.take()
        post(.cancelled, to: [listener], for: registration.press)
        store(registration, for: listener.shortcut)
        stop?()
    }

    private func store(_ registration: Registration, for shortcut: SystemShortcut) {
        registrations[shortcut] = registration.listeners.isEmpty && registration.handle == nil ? nil : registration
        let eligible = registration.refusal == nil && registration.listeners.contains(where: \.takesMenuKeys)
        _ = eligible ? menuShortcuts.update(with: shortcut) : menuShortcuts.remove(shortcut)
    }

    private func settle(_ changed: [SystemShortcut]) {
        changed.forEach { shortcut in store(placed(registrations[shortcut] ?? Registration(), for: shortcut), for: shortcut) }
        let wasListening = menuKeys.isListening
        menuKeys.track(mode == .menu && !menuShortcuts.isEmpty)
        let affected = wasListening == menuKeys.isListening ? changed : Array(registrations.keys)
        affected.lazy.compactMap { [self] shortcut in registrations[shortcut] }.forEach { registration in
            registration.listeners.forEach { listener in
                let next = availability(of: listener, in: registration)
                let former = exchange(&listener.availability, with: next)
                post(.availability(next), to: [.unmapped, next].contains(former) ? [] : [listener])
            }
        }
    }

    private func placed(_ registration: Registration, for shortcut: SystemShortcut) -> Registration {
        let sharing = mode == .global ? registration.listeners.first?.options.sharing : nil
        let kept = registration.refusal == nil && registration.handle?.sharing == sharing && registration.press?.participants.isEmpty != true
        let cleared = kept ? registration : withdrawn(registration)
        return switch (sharing, cleared.handle) {
        case (let sharing?, nil): registered(cleared, as: shortcut, sharing: sharing)
        case (_, _): cleared
        }
    }

    private func withdrawn(_ registration: Registration) -> Registration {
        var next = registration
        next.press = nil
        switch registration.handle {
        case nil: next.state = .idle
        case let handle?:
            issuedShortcuts[handle.id] = .some(nil)
            let status = handle.unregister()
            issuedShortcuts[handle.id] = status == noErr ? nil : .some(nil)
            next.state = status == noErr ? .idle : .refused(status, retained: handle)
        }
        return next
    }

    private func registered(_ registration: Registration, as shortcut: SystemShortcut, sharing: GlobalHotKey.Options.Sharing) -> Registration {
        let candidates = sequence(first: issued &+ 1) { (previous: UInt32) -> UInt32? in previous &+ 1 }
        let id: UInt32 = candidates.prefix(issuedShortcuts.count + 2).first { candidate in candidate != 0 && issuedShortcuts[candidate] == nil } ?? 0
        issued = id
        var next = registration
        var unregister: (@MainActor () -> OSStatus)?
        let status = id == 0 ? OSStatus(paramErr) : operations.register(shortcut, sharing, id, &unregister)
        let handle = unregister.map { Registration.Handle(id: id, sharing: sharing, unregister: $0) }
        switch (status, handle) {
        case (noErr, let handle?):
            issuedShortcuts[id] = shortcut
            next.state = .installed(handle)
        case (_, let handle?):
            next.state = .installed(handle)
            next.state = .refused(status, retained: withdrawn(next).handle)
        case (_, nil): next.state = .refused(status == noErr ? OSStatus(paramErr) : status, retained: nil)
        }
        return next
    }

    private func availability(of listener: Listener, in registration: Registration) -> GlobalHotKey.Availability {
        switch (registration.refusal, registration.handle, mode) {
        case (let status?, _, _): .unavailable(status)
        case (nil, .some, _): .registered
        case (nil, nil, .menu) where listener.takesMenuKeys && menuKeys.isListening: .appLocalWhileTracking
        case (nil, nil, _): .suspended
        }
    }

    // --- [PRESSES]

    func receive(_ kind: UInt32, for id: UInt32) -> OSStatus {
        switch (mode, issuedShortcuts[id] ?? nil, Int(kind)) {
        case (.global, let shortcut?, kEventHotKeyPressed): begin(shortcut)
        case (.global, let shortcut?, kEventHotKeyReleased): end(shortcut, as: .released)
        default: return OSStatus(eventNotHandledErr)
        }
        deliver()
        return noErr
    }

    private func receiveMenu(_ prior: SystemShortcut?, _ claim: (GlobalHotKey.Phase, SystemShortcut)?) {
        let events = [prior.map { (GlobalHotKey.Phase.released, $0) }, claim].compactMap(\.self)
        events.filter { _ in mode == .menu }.forEach { phase, shortcut in
            switch phase {
            case .pressed: begin(shortcut)
            case .repeated: repeatPress(registrations[shortcut]?.press, of: shortcut)
            case .released, .cancelled: end(shortcut, as: phase)
            case .availability: return
            }
        }
        deliver()
    }

    private func begin(_ shortcut: SystemShortcut) {
        switch registrations[shortcut] {
        case let registration? where registration.press == nil:
            let required: GlobalHotKey.Availability = mode == .global ? .registered : .appLocalWhileTracking
            let press = Press(registration.listeners.filter { listener in listener.availability == required })
            registrations[shortcut]?.press = press
            post(.pressed, to: press.participants, for: press)
            let isTimed = mode == .global && press.participants.contains(where: \.repeats)
            press.stopRepeating = isTimed ? operations.repeating { [weak self, weak press] in self?.repeatPress(press, of: shortcut) } : nil
        case .some, nil: return
        }
    }

    private func repeatPress(_ press: Press?, of shortcut: SystemShortcut) {
        switch press {
        case let press? where registrations[shortcut]?.press === press:
            post(.repeated, to: press.participants.filter(\.repeats), for: press)
            deliver()
        default: return
        }
    }

    private func end(_ shortcut: SystemShortcut, as phase: GlobalHotKey.Phase) {
        switch registrations[shortcut]?.press.take() {
        case let press?:
            post(phase, to: press.participants, for: press)
            press.participants = phase == .cancelled ? [] : press.participants
            press.stopRepeating.take()?()
        case nil: return
        }
    }

    private func endPresses() { registrations.keys.forEach { shortcut in end(shortcut, as: .cancelled) } }

    private func cancelPresses() {
        endPresses()
        deliver()
    }

    // --- [DELIVERY]

    private func post(_ phase: GlobalHotKey.Phase, to listeners: [Listener], for press: Press? = nil) { listeners.forEach { listener in work.append { listener.receive(phase, for: press) } } }
    func deliver() { sequence(state: false) { [self] owns in work.next(&owns) }.forEach { operation in operation() } }
}
