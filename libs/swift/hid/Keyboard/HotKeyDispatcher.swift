internal import AppKit
internal import Carbon.HIToolbox
internal import Concurrency
internal import CoreFoundation
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class HotKeyDispatcher {
    @MainActor struct Operations {
        let install: @MainActor (inout (@MainActor () -> Void)?) -> Int32
        let register: @MainActor (SystemShortcut, GlobalHotKey.Options.Sharing, UInt32, inout (@MainActor () -> Int32)?) -> Int32
        let local: @MainActor (@escaping @MainActor (NSEvent) -> Bool) -> (@MainActor () -> Void)?
        let tracking: @MainActor (@escaping @MainActor () -> Void) -> (@MainActor () -> Void)?
        let nextEvent: @MainActor (Bool) -> NSEvent?
        let heldModifiers: @MainActor () -> NSEvent.ModifierFlags
        let repeating: @MainActor (@escaping @MainActor @Sendable () -> Void) -> (@MainActor () -> Void)?
        let layouts: @MainActor () -> [KeyboardLayout]
        let notifications: @MainActor () -> AsyncStream<Void>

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
                NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in receive(event) ? nil : event }.map { token in { @MainActor in NSEvent.removeMonitor(token) } }
            },
            tracking: { drain in
                CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeSources.rawValue, true, 0) { _, _ in MainActor.assumeIsolated { drain() } }.map { observer in
                    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
                    return { @MainActor in CFRunLoopObserverInvalidate(observer) }
                }
            }, nextEvent: { dequeue in NSApplication.shared.nextEvent(matching: .any, until: .distantPast, inMode: .eventTracking, dequeue: dequeue) },
            heldModifiers: { PhysicalKeys.heldModifiers },
            repeating: { fire in
                let (delay, interval) = (NSEvent.keyRepeatDelay, NSEvent.keyRepeatInterval)
                let isTimed = [delay, interval].allSatisfy { seconds in seconds.isFinite && seconds > 0 }
                let timer = isTimed ? Timer(fire: Date(timeIntervalSinceNow: delay), interval: interval, repeats: true) { _ in MainActor.assumeIsolated { fire() } } : nil
                return timer.map { timer in
                    RunLoop.main.add(timer, forMode: .common)
                    return { @MainActor in timer.invalidate() }
                }
            }, layouts: { KeyboardLayout.layouts() }, notifications: { KeyboardLayout.inputSourceNotifications })
    }

    @MemberwiseInit(.internal) @MainActor final class Listener {
        let shortcut: SystemShortcut
        let options: GlobalHotKey.Options
        let handler: @MainActor @Sendable (GlobalHotKey.Phase) -> Void
        @Init(.ignore) var availability = GlobalHotKey.Availability.unmapped
        @Init(.ignore) private var isDown = false

        var repeats: Bool { options.repeats == .systemCadence }

        var takesMenuKeys: Bool { options.menu == .appLocalWhileTracking }

        func receive(_ phase: GlobalHotKey.Phase) {
            switch phase {
            case .pressed where !isDown && availability != .cancelled: isDown = true
            case .repeated where isDown && availability != .cancelled: ()
            case .released where isDown, .cancelled where isDown: isDown = false
            case .availability(availability): ()
            case .pressed, .repeated, .released, .cancelled, .availability: return
            }
            handler(phase)
        }
    }

    @MainActor final class Followers {
        private let read: @MainActor () -> [KeyboardLayout]
        private let changes: Task<Void, Never>
        private var keys: [@MainActor () -> GlobalHotKey?] = []
        private(set) var layouts: [KeyboardLayout]

        fileprivate init(notifications: AsyncStream<Void>, read: @escaping @MainActor () -> [KeyboardLayout], onChange: @escaping @MainActor () -> Void) {
            (self.read, layouts) = (read, read())
            changes = Task { await notifications.forEach { _ in onChange() } }
        }

        deinit { changes.cancel() }

        fileprivate func add(_ key: GlobalHotKey) {
            keys.removeAll { key in key() == nil }
            keys.append { [weak key] in key }
        }

        fileprivate func reload() { layouts = read() }

        fileprivate func move() { GlobalHotKey.move(keys.compactMap { key in key() }, to: layouts) }
    }

    private enum Mode {
        case global
        case menu
        case suspended
    }

    @MainActor private final class Press {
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
        unsafe GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &target)
        let (id, kind) = unsafe (target.signature == signature ? target.id : 0, GetEventKind(event))
        return MainActor.assumeIsolated { shared.receive(kind, for: id) }
    }

    let operations: Operations
    var suspensions = 0 { didSet { transition() } }
    private var trackingMenus: Set<ObjectIdentifier> = [] { didSet { transition() } }
    private var mode = Mode.global
    private var issued: UInt32 = 0
    private var issuedShortcuts: [UInt32: SystemShortcut] = [:]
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

    func tracking(_ menu: ObjectIdentifier, active: Bool) { trackingMenus = active ? trackingMenus.union([menu]) : trackingMenus.subtracting([menu]) }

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
            Self.acceptsInput.withLock { accepts in accepts = next == .global }
            endPresses()
            refresh()
        }
    }

    // --- [LAYOUTS]

    func follow(_ key: GlobalHotKey) -> Followers {
        let current = followers ?? Followers(notifications: operations.notifications(), read: operations.layouts) { [weak self] in self?.retryUnavailable() }
        current.add(key)
        followers = current
        return current
    }

    func retryUnavailable() {
        followers?.reload()
        refresh()
    }

    private func refresh() {
        moveFollowers()
        settle(registrations)
    }

    private func moveFollowers() { work.append { [weak self] in self?.followers?.move() } }

    // --- [REGISTRATION]

    func add(_ listener: Listener, keepingRefused keepsRefused: Bool = false) throws(KeyboardError) {
        let shortcut = listener.shortcut
        var registration = registrations[shortcut] ?? Registration()
        try KeyboardError.require(registration.listeners.allSatisfy { other in other.options.sharing == listener.options.sharing }, .sharingConflict(shortcut))
        removeHandler =
            switch removeHandler {
            case let installed?: installed
            case nil: try KeyboardError.checking(as: KeyboardError.eventHandler) { (installed: inout (@MainActor () -> Void)?) in operations.install(&installed) }
            }
        registration.listeners.append(listener)
        settle([shortcut: registration])
        switch registrations[shortcut]?.refusal {
        case let status? where !keepsRefused:
            remove(listener)
            throw .hotKeyRegistration(shortcut, status)
        case .some, nil: return
        }
    }

    func remove(_ listener: Listener) {
        var registration = registrations[listener.shortcut] ?? Registration()
        listener.availability = .cancelled
        registration.listeners.removeAll { other in other === listener }
        let isRepeating = registration.listeners.contains(where: \.repeats)
        registration.press = registration.listeners.isEmpty ? nil : isRepeating ? registration.press : registration.press.map { _ in Press() }
        post(.cancelled, to: [listener])
        moveFollowers()
        settle([listener.shortcut: registration])
    }

    private func settle(_ changed: [SystemShortcut: Registration]) {
        changed.forEach { shortcut, registration in
            let next = placed(registration, for: shortcut)
            registrations[shortcut] = next.listeners.isEmpty && next.unregister == nil ? nil : next
        }
        menuKeys.isTracking = mode == .menu && registrations.values.contains { registration in registration.listeners.contains(where: \.takesMenuKeys) }
        changed.keys.compactMap { shortcut in registrations[shortcut] }.forEach { registration in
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
        issued += 1
        let id = issued
        var next = registration
        var unregister: (@MainActor () -> OSStatus)?
        let status = operations.register(shortcut, sharing, id, &unregister)
        switch (status, unregister) {
        case (_, let unregister?):
            issuedShortcuts[id] = shortcut
            next.unregister = { [weak self] in
                self?.issuedShortcuts[id] = nil
                return unregister()
            }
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
        switch (issuedShortcuts[id], Int(kind)) {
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
            post(.pressed, to: listeners)
        case .some, nil: return
        }
    }

    private func repeatPress(_ press: Press?, of shortcut: SystemShortcut) {
        let registration = registrations[shortcut]
        post(.repeated, to: press != nil && registration?.press === press ? registration?.listeners.filter(\.repeats) ?? [] : [])
        deliver()
    }

    private func end(_ shortcut: SystemShortcut, as phase: GlobalHotKey.Phase) {
        post(phase, to: registrations[shortcut]?.listeners ?? [])
        registrations[shortcut]?.press = nil
    }

    private func endPresses() { registrations.keys.forEach { shortcut in end(shortcut, as: .cancelled) } }

    private func cancelPresses() {
        endPresses()
        deliver()
    }

    // --- [DELIVERY]

    private func post(_ phase: GlobalHotKey.Phase, to listeners: [Listener]) { listeners.forEach { listener in work.append { listener.receive(phase) } } }

    private func deliver() { sequence(state: false) { [self] owns in work.next(&owns) }.forEach { operation in operation() } }
}
