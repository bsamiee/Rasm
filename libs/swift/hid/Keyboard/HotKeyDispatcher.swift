internal import AppKit
internal import Carbon.HIToolbox
internal import CoreFoundation
internal import CoreGraphics
internal import Foundation
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe @MainActor final class HotKeyDispatcher {
    @MemberwiseInit(.internal) @MainActor final class Listener {
        let shortcut: SystemShortcut
        let menu: GlobalHotKey.MenuPolicy
        let repeats: GlobalHotKey.RepeatPolicy
        let handler: @MainActor @Sendable (GlobalHotKey.Phase) -> Void
        @Init(.ignore) var availability = GlobalHotKey.Availability.suspended
        @Init(.ignore) private var isDown = false

        func receive(_ phase: GlobalHotKey.Phase, isHeld: Bool) {
            switch phase {
            case .pressed where isHeld && !isDown && availability != .cancelled: isDown = true
            case .repeated where isHeld && isDown && availability != .cancelled: ()
            case .released where isDown, .cancelled where isDown: isDown = false
            case .availability(availability): ()
            case .pressed, .repeated, .released, .cancelled, .availability: return
            }
            handler(phase)
        }
    }

    private enum Mode {
        case global
        case menu
        case suspended
    }

    private enum PressSource {
        case carbon
        case menu
    }

    @safe @MainActor private final class Handle {
        let id: UInt32
        private let reference: EventHotKeyRef

        init(id: UInt32, reference: EventHotKeyRef) { unsafe (self.id, self.reference) = (id, reference) }

        isolated deinit { unsafe UnregisterEventHotKey(reference) }
    }

    private enum Native {
        case inactive
        case registered(Handle)
        case failed(OSStatus)
    }

    @MemberwiseInit(.fileprivate) @MainActor private final class Press {
        fileprivate let source: PressSource
        fileprivate var repeats: Timer?

        isolated deinit { repeats?.invalidate() }
    }

    private struct Registration {
        let sharing: GlobalHotKey.Sharing
        var listeners: [Listener] = []
        var native = Native.inactive
        var press: Press?

        @MainActor var id: UInt32? {
            switch native {
            case .registered(let handle): handle.id
            case .inactive, .failed: nil
            }
        }

        @MainActor var takesMenuEvents: Bool { listeners.contains { listener in listener.menu == .appLocalWhileTracking } }

        @MainActor func availability(of listener: Listener, in mode: Mode) -> GlobalHotKey.Availability {
            switch (native, mode) {
            case (.registered, _): .registered
            case (.failed(let status), _): .unavailable(status)
            case (.inactive, .menu) where listener.menu == .appLocalWhileTracking: .appLocalWhileTracking
            case (.inactive, _): .suspended
            }
        }
    }

    @MainActor private final class MenuMonitors {
        private let local: Any?
        private let tracking: CFRunLoopObserver

        init(_ dispatcher: HotKeyDispatcher) {
            local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak dispatcher] event in dispatcher?.takes(event) == true ? nil : event }
            tracking = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeSources.rawValue, true, 0) { [weak dispatcher] _, _ in MainActor.assumeIsolated { dispatcher?.drainMenuEvents() }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), tracking, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        }

        isolated deinit {
            CFRunLoopObserverInvalidate(tracking)
            switch local {
            case let local?: NSEvent.removeMonitor(local)
            case nil: ()
            }
        }
    }

    static let shared = HotKeyDispatcher()
    nonisolated static let acceptsInput = Mutex(true)
    private nonisolated static let signature: OSType = 0x4B4C_5954
    private nonisolated static let callback: EventHandlerUPP = { _, event, _ in
        var target = EventHotKeyID()
        unsafe GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &target)
        let (id, kind) = unsafe (target, GetEventKind(event))
        return MainActor.assumeIsolated { shared.receive(kind, for: id) }
    }

    var suspensions = 0 { didSet { admit() } }
    private var trackingMenus: Set<ObjectIdentifier> = [] { didSet { admit() } }
    private var issued: UInt32 = 0
    private var handler: EventHandlerRef?
    private var observers: [NotificationCenter.ObservationToken] = []
    private var registrations: [SystemShortcut: Registration] = [:]
    private var deliveries: [(listener: Listener, phase: GlobalHotKey.Phase)] = []
    private var isDelivering = false
    private var claims: [CGKeyCode: SystemShortcut] = [:] { didSet { settle() } }
    private var monitors: MenuMonitors?

    private init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(for: NSMenu.DidBeginTrackingMessage.self) { [weak self] message in self?.trackingMenus.insert(ObjectIdentifier(message.menu)) },
            center.addObserver(for: NSMenu.DidEndTrackingMessage.self) { [weak self] message in self?.trackingMenus.remove(ObjectIdentifier(message.menu)) },
            center.addObserver(for: NSApplication.DidResignActiveMessage.self) { [weak self] _ in
                self?.claims.removeAll()
                self?.cancelPresses()
            }, center.addObserver(for: NSTextInputContext.KeyboardSelectionDidChangeMessage.self) { [weak self] _ in self?.cancelPresses() }
        ]
    }

    private var mode: Mode { suspensions > 0 ? .suspended : trackingMenus.isEmpty ? .global : .menu }

    // --- [REGISTRATION]

    func add(_ listener: Listener, sharing: GlobalHotKey.Sharing, keepingRefused keepsRefused: Bool = false) throws(KeyboardError) {
        let shortcut = listener.shortcut
        var registration =
            switch registrations[shortcut] {
            case let existing? where existing.sharing != sharing: throw KeyboardError.sharingConflict(shortcut)
            case let existing?: existing
            case nil: Registration(sharing: sharing)
            }
        unsafe handler = try installedHandler()
        registration.native = native(for: shortcut, in: registration)
        switch registration.native {
        case .failed(let status) where !keepsRefused: throw .hotKeyRegistration(shortcut, status)
        case .registered, .inactive, .failed:
            registration.listeners.append(listener)
            listener.availability = registration.availability(of: listener, in: mode)
            registrations[shortcut] = registration
            settle()
        }
    }

    func remove(_ listener: Listener) {
        let shortcut = listener.shortcut
        listener.availability = .cancelled
        deliveries.append((listener, .cancelled))
        registrations[shortcut]?.listeners.removeAll { other in other === listener }
        switch registrations[shortcut] {
        case let registration? where registration.listeners.isEmpty: registrations[shortcut] = nil
        case let registration? where !registration.listeners.contains(where: { $0.repeats == .systemCadence }): registration.press?.repeats.take()?.invalidate()
        default: ()
        }
        settle()
    }

    private func admit() {
        let admits = mode == .global
        Self.acceptsInput.withLock { accepts in accepts = admits }
        cancelPresses()
        GlobalHotKey.retryUnavailable()
    }

    func update() {
        registrations.forEach { shortcut, registration in registrations[shortcut]?.native = native(for: shortcut, in: registration) }
        settle()
    }

    private func settle() {
        let watches = !claims.isEmpty || mode == .menu && registrations.values.contains(where: \.takesMenuEvents)
        monitors = watches ? monitors ?? MenuMonitors(self) : nil
        deliveries += registrations.values.flatMap { registration in
            registration.listeners.compactMap { listener in
                let next = registration.availability(of: listener, in: mode)
                return exchange(&listener.availability, with: next) == next ? nil : (listener, .availability(next))
            }
        }
        deliver()
    }

    private func native(for shortcut: SystemShortcut, in registration: Registration) -> Native {
        switch (mode, registration.native) {
        case (.global, .registered): registration.native
        case (.global, .inactive), (.global, .failed): register(shortcut, sharing: registration.sharing)
        case (.menu, _), (.suspended, _): .inactive
        }
    }

    private func register(_ shortcut: SystemShortcut, sharing: GlobalHotKey.Sharing) -> Native {
        let options =
            switch sharing {
            case .shared: kEventHotKeyNoOptions
            case .exclusive: kEventHotKeyExclusive
            }
        issued &+= 1
        var reference: EventHotKeyRef?
        let status = unsafe RegisterEventHotKey(
            UInt32(shortcut.keyCode), shortcut.flags.carbon, EventHotKeyID(signature: Self.signature, id: issued), GetApplicationEventTarget(), OptionBits(options), &reference)
        return unsafe reference.map { reference in unsafe .registered(Handle(id: issued, reference: reference)) } ?? .failed(status)
    }

    private func installedHandler() throws(KeyboardError) -> EventHandlerRef {
        switch unsafe handler {
        case let installed?: unsafe installed
        case nil:
            try unsafe KeyboardError.checking(as: KeyboardError.eventHandler) { (installed: inout EventHandlerRef?) -> OSStatus in
                let kinds = [kEventHotKeyPressed, kEventHotKeyReleased].map { kind in EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kind)) }
                return unsafe InstallEventHandler(GetApplicationEventTarget(), Self.callback, kinds.count, kinds, nil, &installed)
            }
        }
    }

    // --- [PRESSES]

    private func receive(_ kind: UInt32, for target: EventHotKeyID) -> OSStatus {
        let shortcut = target.signature == Self.signature ? registrations.first { _, registration in registration.id == target.id }?.key : nil
        switch (shortcut, Int(kind)) {
        case (let shortcut?, kEventHotKeyPressed): begin(shortcut, from: .carbon)
        case (let shortcut?, _): end(shortcut, as: .released)
        case (nil, _): return OSStatus(eventNotHandledErr)
        }
        deliver()
        return noErr
    }

    private func begin(_ shortcut: SystemShortcut, from source: PressSource) {
        switch registrations[shortcut]?.press {
        case nil:
            let listeners = registrations[shortcut]?.listeners.filter { listener in source == .carbon || listener.menu == .appLocalWhileTracking } ?? []
            let timed = source == .carbon && listeners.contains { listener in listener.repeats == .systemCadence }
            registrations[shortcut]?.press = Press(source: source, repeats: timed ? repeats(of: shortcut) : nil)
            deliveries += listeners.map { listener in (listener, .pressed) }
        case .some: ()
        }
    }

    private func end(_ shortcut: SystemShortcut, as phase: GlobalHotKey.Phase) {
        registrations[shortcut]?.press = nil
        deliveries += registrations[shortcut]?.listeners.map { listener in (listener, phase) } ?? []
    }

    private func cancelPresses() {
        registrations.keys.forEach { shortcut in end(shortcut, as: .cancelled) }
        deliver()
    }

    private func repeatPress(of shortcut: SystemShortcut) {
        deliveries += registrations[shortcut]?.listeners.filter { listener in listener.repeats == .systemCadence }.map { listener in (listener, .repeated) } ?? []
        deliver()
    }

    private func repeats(of shortcut: SystemShortcut) -> Timer? {
        let (delay, interval) = (NSEvent.keyRepeatDelay, NSEvent.keyRepeatInterval)
        let cadence = delay.isFinite && interval.isFinite && delay > 0 && interval > 0 ? (delay, interval) : nil
        return cadence.map { delay, interval in
            let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: interval, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.repeatPress(of: shortcut) } }
            RunLoop.main.add(timer, forMode: .common)
            return timer
        }
    }

    private func deliver() {
        switch exchange(&isDelivering, with: true) {
        case true: ()
        case false:
            sequence(state: ()) { [self] _ in deliveries.isEmpty ? nil : exchange(&deliveries, with: []) }.joined().forEach { listener, phase in
                listener.receive(phase, isHeld: registrations[listener.shortcut]?.press != nil)
            }
            isDelivering = false
        }
    }

    // --- [MENU_EVENTS]

    private func takes(_ event: NSEvent) -> Bool { target(for: event).map { shortcut in take(event, as: shortcut) } != nil }

    private func drainMenuEvents() {
        let next = { (dequeue: Bool) in NSApplication.shared.nextEvent(matching: .any, until: .distantPast, inMode: .eventTracking, dequeue: dequeue) }
        sequence(state: ()) { [self] _ in next(false).flatMap(target(for:)).flatMap { shortcut in next(true).map { event in (event, shortcut) } } }.forEach { event, shortcut in
            take(event, as: shortcut)
        }
    }

    private func target(for event: NSEvent) -> SystemShortcut? {
        switch event.type {
        case .keyDown where !event.isARepeat && claims[event.keyCode].flatMap({ shortcut in registrations[shortcut]?.press?.source }) != .menu:
            claims[event.keyCode] = nil
            let functionHeld = event.modifierFlags.contains(.function) && CGEventSource.keyState(.combinedSessionState, key: Key.Special.fn.codes.key)
            let pressed = mode == .menu ? SystemShortcut(event: event, functionHeld: functionHeld) : nil
            return pressed.flatMap { pressed in [pressed, pressed.ignoringCapsLock].first { shortcut in registrations[shortcut]?.takesMenuEvents == true } }
        case .keyDown, .keyUp: return claims[event.keyCode]
        default: return nil
        }
    }

    private func take(_ event: NSEvent, as shortcut: SystemShortcut) {
        let isHeld = registrations[shortcut]?.press?.source == .menu
        switch (event.type, event.isARepeat, isHeld) {
        case (.keyDown, false, false): begin(shortcut, from: .menu)
        case (.keyDown, true, true): repeatPress(of: shortcut)
        case (.keyUp, _, true): end(shortcut, as: .released)
        default: ()
        }
        claims[event.keyCode] = event.type == .keyUp ? nil : shortcut
    }
}
