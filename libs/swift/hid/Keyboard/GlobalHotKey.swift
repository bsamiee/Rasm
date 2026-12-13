internal import AppKit
internal import Carbon.HIToolbox
internal import CoreFoundation
internal import CoreGraphics
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum GlobalHotKeyEventKind: Hashable, Sendable {
    case pressed
    case repeated
    case released
    case cancelled
    case unavailable(Int32)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct GlobalHotKeyEvent: Equatable, Hashable, Sendable {
    public let shortcut: SystemShortcut
    public let kind: GlobalHotKeyEventKind
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class GlobalHotKey {
    // --- [OWNERSHIP]

    public enum Sharing: Sendable {
        /// Carbon can accept a shared registration while an exclusive registration in another process receives delivery.
        case shared
        case exclusive

        fileprivate var options: OptionBits {
            switch self {
            case .shared: OptionBits(kEventHotKeyNoOptions)
            case .exclusive: OptionBits(kEventHotKeyExclusive)
            }
        }
    }

    public enum MenuPolicy: Sendable {
        case menusTakePrecedence
        case appLocalWhileTracking
    }

    public enum RepeatPolicy: Sendable {
        case oncePerPress
        case systemCadence
    }

    public enum Availability: Equatable, Sendable {
        /// Carbon accepted the registration under the requested sharing policy.
        case registered
        case appLocalWhileTracking
        case suspended
        case unavailable(Int32)
        case cancelled
    }

    @MainActor public final class Suspension {
        private let id = UUID()

        public init() {
            GlobalHotKey.suspensions.insert(id)
            GlobalHotKey.updateAdmission()
        }

        public func resume() {
            switch GlobalHotKey.suspensions.remove(id) {
            case .some: GlobalHotKey.updateAdmission()
            case nil: ()
            }
        }

        isolated deinit { resume() }
    }

    private static var suspensions: Set<UUID> = []
    private static var manuallySuspended = false
    private nonisolated static let input = Mutex(true)

    public static var isSuspended: Bool {
        get { manuallySuspended || !suspensions.isEmpty }
        set {
            manuallySuspended = newValue
            updateAdmission()
        }
    }

    public nonisolated static var acceptsInput: Bool { input.withLock { $0 } }

    public static func retryUnavailable() { Dispatcher.current?.update() }

    private static func updateAdmission() {
        switch Dispatcher.current {
        case let dispatcher?: dispatcher.update()
        case nil:
            let admissible = !isSuspended
            input.withLock { $0 = admissible }
        }
    }

    public let shortcut: SystemShortcut
    private let id = UUID()
    private let dispatcher: Dispatcher

    public var availability: Availability { dispatcher.availability(of: id, for: shortcut) }

    public init(
        shortcut: SystemShortcut, sharing: Sharing = .shared, menu: MenuPolicy = .menusTakePrecedence, repeats: RepeatPolicy = .oncePerPress,
        handler: @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void
    ) throws(KeyboardError) {
        self.shortcut = shortcut
        dispatcher =
            switch Dispatcher.current {
            case let current?: current
            case nil: try Dispatcher()
            }
        try dispatcher.add(Listener(id: id, menu: menu, repeats: repeats, deliver: handler), to: shortcut, sharing: sharing)
    }

    public func cancel() { dispatcher.remove(id, from: shortcut) }

    /// Replaces this token's observer. Pass `nil` to clear it. Read `availability` for the initial state or from the callback.
    public func observeAvailability(_ onChange: (@MainActor @Sendable () -> Void)?) { dispatcher.observeAvailability(of: id, for: shortcut, onChange) }

    public func retryRegistration() {
        switch availability {
        case .unavailable: dispatcher.update(for: shortcut)
        case .registered, .appLocalWhileTracking, .suspended, .cancelled: ()
        }
    }

    isolated deinit { cancel() }

    // --- [DISPATCH]

    private struct Listener {
        let id: UUID
        let menu: MenuPolicy
        let repeats: RepeatPolicy
        let deliver: @MainActor @Sendable (GlobalHotKeyEventKind) -> Void
        var availabilityChanged: (@MainActor @Sendable () -> Void)?
    }

    @safe @MainActor private final class Dispatcher {
        // --- [STATE]

        @safe private struct Handle {
            let id: UInt32
            let reference: EventHotKeyRef
        }

        private enum Native {
            case inactive
            case registered(Handle)
            case registrationFailed(OSStatus)
            case removalFailed(Handle, OSStatus)

            var failure: OSStatus? {
                switch self {
                case .inactive, .registered: nil
                case .registrationFailed(let status), .removalFailed(_, let status): status
                }
            }

            func error(for shortcut: SystemShortcut) -> KeyboardError? {
                switch self {
                case .inactive, .registered: nil
                case .registrationFailed(let status): KeyboardError(.hotKeyRegistration(shortcut, status))
                case .removalFailed(_, let status): KeyboardError(.hotKeyRemoval(shortcut, status))
                }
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

        private struct Registration {
            struct Press {
                let source: PressSource
                let id = UUID()
                var entered: Set<UUID> = []
                var repeatTimer: Timer?
            }

            let sharing: Sharing
            var listeners: [Listener] = []
            var native: Native = .inactive
            var press: Press?

            var acceptsMenuEvents: Bool { native.failure == nil && listeners.contains { $0.menu == .appLocalWhileTracking } }
        }

        private enum Delivery {
            case pressed(SystemShortcut, UUID, Listener)
            case repeated(SystemShortcut, UUID, Listener)
            case immediate(Listener, GlobalHotKeyEventKind)
            case availabilityChanged(SystemShortcut, Listener, Availability)
        }

        private(set) static var current: Dispatcher?
        private nonisolated static let signature: OSType = 0x4B4C_5954
        private nonisolated static let callback: EventHandlerUPP = { _, event, _ in unsafe Dispatcher.receive(event) }
        private var generation: UInt32 = 0
        private var observers: [NotificationCenter.ObservationToken] = []
        private var trackingMenus: Set<ObjectIdentifier> = []
        private var mode: Mode = GlobalHotKey.isSuspended ? .suspended : .global
        private var routes: [UInt32: SystemShortcut] = [:]
        private var registrations: [SystemShortcut: Registration] = [:]
        private var deliveries: ArraySlice<Delivery>?

        init() throws(KeyboardError) {
            let specs = [kEventHotKeyPressed, kEventHotKeyReleased].map { kind in EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kind)) }
            let _: EventHandlerRef = try unsafe KeyboardError.checking(as: KeyboardError.Reason.eventHandler) { (installed: inout EventHandlerRef?) -> OSStatus in
                unsafe InstallEventHandler(GetApplicationEventTarget(), Self.callback, specs.count, specs, nil, &installed)
            }
            let center = NotificationCenter.default
            observers = [
                center.addObserver(for: NSMenu.DidBeginTrackingMessage.self) { [weak self] message in
                    self?.trackingMenus.insert(ObjectIdentifier(message.menu))
                    self?.update()
                },
                center.addObserver(for: NSMenu.DidEndTrackingMessage.self) { [weak self] message in
                    self?.trackingMenus.remove(ObjectIdentifier(message.menu))
                    self?.update()
                },
                center.addObserver(for: NSApplication.DidResignActiveMessage.self) { [weak self] _ in
                    self?.localClaims.removeAll()
                    self?.updateMenuMonitors()
                    self?.cancelPresses()
                }, center.addObserver(for: NSTextInputContext.KeyboardSelectionDidChangeMessage.self) { [weak self] _ in self?.cancelPresses() }
            ]
            Self.current = self
        }

        // --- [REGISTRATION]

        func availability(of id: UUID, for shortcut: SystemShortcut) -> Availability {
            switch registrations[shortcut] {
            case let registration?: registration.listeners.first { $0.id == id }.map { availability(for: $0, native: registration.native, in: mode) } ?? .cancelled
            case nil: .cancelled
            }
        }

        func observeAvailability(of id: UUID, for shortcut: SystemShortcut, _ onChange: (@MainActor @Sendable () -> Void)?) {
            switch registrations[shortcut]?.listeners.firstIndex(where: { $0.id == id }) {
            case let index?: registrations[shortcut]?.listeners[index].availabilityChanged = onChange
            case nil: ()
            }
        }

        private func availability(for listener: Listener, native: Native, in mode: Mode) -> Availability {
            switch (native, mode) {
            case (.registrationFailed(let status), _), (.removalFailed(_, let status), _): .unavailable(status)
            case (.registered, .global): .registered
            case (.inactive, .menu) where listener.menu == .appLocalWhileTracking: .appLocalWhileTracking
            case (.registered, _), (.inactive, _): .suspended
            }
        }

        private func availabilityChanges(for shortcut: SystemShortcut, from previous: Registration, in previousMode: Mode, to native: Native) -> [Delivery] {
            previous.listeners.compactMap { listener in
                let next = availability(for: listener, native: native, in: mode)
                return availability(for: listener, native: previous.native, in: previousMode) == next ? nil : .availabilityChanged(shortcut, listener, next)
            }
        }

        func add(_ listener: Listener, to shortcut: SystemShortcut, sharing: Sharing) throws(KeyboardError) {
            let existing = registrations[shortcut]
            switch existing {
            case let registration? where !registration.listeners.isEmpty && registration.sharing != sharing: throw .init(.sharingConflict(shortcut))
            default: ()
            }
            let native = reconcile(existing?.native ?? .inactive, for: shortcut, sharing: mode == .global ? sharing : nil)
            let changes = existing.map { availabilityChanges(for: shortcut, from: $0, in: mode, to: native) } ?? []
            switch native.error(for: shortcut) {
            case let failure?:
                registrations[shortcut]?.native = native
                emit(changes)
                throw failure
            case nil:
                switch existing?.listeners.first {
                case nil: registrations[shortcut] = Registration(sharing: sharing)
                case .some: ()
                }
                registrations[shortcut]?.native = native
                registrations[shortcut]?.listeners.append(listener)
                updateMenuMonitors()
                emit(changes)
            }
        }

        func remove(_ id: UUID, from shortcut: SystemShortcut) {
            switch registrations[shortcut]?.listeners.first(where: { $0.id == id }) {
            case let listener?:
                let cancelled = registrations[shortcut]?.press?.entered.remove(id).map { _ in Delivery.immediate(listener, .cancelled) }
                registrations[shortcut]?.listeners.removeAll { $0.id == id }
                let failure: Delivery?
                switch registrations[shortcut] {
                case var registration? where registration.listeners.isEmpty:
                    registration.press.take()?.repeatTimer?.invalidate()
                    failure = refresh(registration, for: shortcut)?.native.failure.map { Delivery.immediate(listener, .unavailable($0)) }
                default: failure = nil
                }
                updateMenuMonitors()
                emit([cancelled, failure].compactMap(\.self) + [.availabilityChanged(shortcut, listener, .cancelled)])
            case nil: ()
            }
        }

        func update(for shortcut: SystemShortcut? = nil) {
            let previousMode = mode
            let desired: Mode = GlobalHotKey.isSuspended ? .suspended : trackingMenus.isEmpty ? .global : .menu
            let affected = (previousMode == desired ? shortcut : nil).map { [$0] } ?? Array(registrations.keys)
            let closing = previousMode == desired ? [] : affected.flatMap { endPress(for: $0, with: .cancelled) }
            mode = desired
            let changes = affected.flatMap { shortcut -> [Delivery] in
                switch registrations[shortcut] {
                case let previous?:
                    let next = refresh(previous, for: shortcut)
                    return next.map { availabilityChanges(for: shortcut, from: previous, in: previousMode, to: $0.native) } ?? []
                case nil: return []
                }
            }
            updateMenuMonitors()
            let admissible = mode == .global
            GlobalHotKey.input.withLock { $0 = admissible }
            emit(closing + changes)
        }

        private func refresh(_ registration: Registration, for shortcut: SystemShortcut) -> Registration? {
            var next = registration
            let sharing = mode == .global && !registration.listeners.isEmpty ? registration.sharing : nil
            next.native = reconcile(registration.native, for: shortcut, sharing: sharing)
            let kept = next.listeners.isEmpty && next.native.failure == nil ? nil : next
            registrations[shortcut] = kept
            return kept
        }

        private func reconcile(_ native: Native, for shortcut: SystemShortcut, sharing: Sharing?) -> Native {
            switch (native, sharing) {
            case (.registered, .some): return native
            case (.registered(let handle), nil), (.removalFailed(let handle, _), _):
                routes[handle.id] = nil
                switch unsafe UnregisterEventHotKey(handle.reference) {
                case noErr: return sharing.map { register(shortcut, sharing: $0) } ?? .inactive
                case let status: return .removalFailed(handle, status)
                }
            case (.inactive, let sharing?), (.registrationFailed, let sharing?): return register(shortcut, sharing: sharing)
            case (.inactive, nil), (.registrationFailed, nil): return .inactive
            }
        }

        private func register(_ shortcut: SystemShortcut, sharing: Sharing) -> Native {
            switch UInt32(exactly: UInt64(generation) + 1) {
            case let id?:
                generation = id
                var reference: EventHotKeyRef?
                let status = unsafe RegisterEventHotKey(
                    UInt32(shortcut.keyCode), shortcut.modifierMask.carbonModifiers, EventHotKeyID(signature: Self.signature, id: id), GetApplicationEventTarget(), sharing.options, &reference)
                switch unsafe (status, reference) {
                case (noErr, let reference?):
                    routes[id] = shortcut
                    return unsafe .registered(Handle(id: id, reference: reference))
                case (noErr, nil): return .registrationFailed(OSStatus(paramErr))
                case (let failure, _): return .registrationFailed(failure)
                }
            case nil: return .registrationFailed(OSStatus(memFullErr))
            }
        }

        // --- [PRESSES]

        private func emit(_ events: [Delivery]) {
            switch (deliveries, events.first) {
            case (.some, .some): deliveries?.append(contentsOf: events)
            case (nil, .some):
                deliveries = events[...]
                sequence(state: ()) { [self] _ in deliveries?.popFirst() }.forEach(deliver)
                deliveries = nil
            case (_, nil): ()
            }
        }

        private func deliver(_ delivery: Delivery) {
            switch delivery {
            case .pressed(let shortcut, let press, let listener):
                switch registrations[shortcut] {
                case let current? where current.press?.id == press && current.listeners.contains(where: { $0.id == listener.id }):
                    registrations[shortcut]?.press?.entered.insert(listener.id)
                    listener.deliver(.pressed)
                default: ()
                }
            case .repeated(let shortcut, let press, let listener):
                switch registrations[shortcut]?.press {
                case let current? where current.id == press && current.entered.contains(listener.id): listener.deliver(.repeated)
                default: ()
                }
            case .immediate(let listener, let kind): listener.deliver(kind)
            case .availabilityChanged(let shortcut, let listener, let status) where availability(of: listener.id, for: shortcut) == status:
                listener.availabilityChanged?()
                switch status {
                case .unavailable(let failure) where availability(of: listener.id, for: shortcut) == status: listener.deliver(.unavailable(failure))
                default: ()
                }
            case .availabilityChanged: ()
            }
        }

        private func beginPress(for shortcut: SystemShortcut, source: PressSource) -> Bool {
            switch registrations[shortcut] {
            case let registration? where registration.press != nil: return true
            case let registration?:
                let listeners = source == .menu ? registration.listeners.filter { $0.menu == .appLocalWhileTracking } : registration.listeners
                switch listeners.first {
                case .some:
                    let press = Registration.Press(source: source)
                    registrations[shortcut]?.press = press
                    switch (source, listeners.first { $0.repeats == .systemCadence }) {
                    case (.carbon, .some): scheduleRepeats(for: shortcut, press: press.id)
                    default: ()
                    }
                    emit(listeners.map { .pressed(shortcut, press.id, $0) })
                    return true
                case nil: return false
                }
            case nil: return false
            }
        }

        private func endPress(for shortcut: SystemShortcut, with kind: GlobalHotKeyEventKind) -> [Delivery] {
            switch registrations[shortcut]?.press.take() {
            case let press?:
                press.repeatTimer?.invalidate()
                return registrations[shortcut]?.listeners.compactMap { press.entered.contains($0.id) ? .immediate($0, kind) : nil } ?? []
            case nil: return []
            }
        }

        private func cancelPresses() { emit(registrations.keys.flatMap { endPress(for: $0, with: .cancelled) }) }

        private func repeatPress(for shortcut: SystemShortcut, press: UUID) {
            let pending = registrations[shortcut]?.listeners.compactMap { $0.repeats == .systemCadence ? Delivery.repeated(shortcut, press, $0) : nil } ?? []
            emit(pending)
        }

        private func scheduleRepeats(for shortcut: SystemShortcut, press: UUID) {
            let (delay, interval) = (NSEvent.keyRepeatDelay, NSEvent.keyRepeatInterval)
            let cadence = delay.isFinite && interval.isFinite && delay > 0 && interval > 0 ? (delay, interval) : nil
            switch cadence {
            case (let delay, let interval)?:
                let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.repeatPress(for: shortcut, press: press) } }
                timer.fireDate = Date(timeIntervalSinceNow: delay)
                RunLoop.main.add(timer, forMode: .common)
                RunLoop.main.add(timer, forMode: .eventTracking)
                registrations[shortcut]?.press?.repeatTimer = timer
            case nil: ()
            }
        }

        // --- [MENUS]

        private struct MenuMonitors {
            let local: Any?
            let tracking: CFRunLoopObserver?
        }

        private var menuMonitors: MenuMonitors?
        private var localClaims: [CGKeyCode: SystemShortcut] = [:]

        private func updateMenuMonitors() {
            let available = mode == .menu ? registrations.first(where: \.value.acceptsMenuEvents)?.key : nil
            switch (localClaims.first?.value ?? available, menuMonitors) {
            case (_?, nil):
                let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                    switch (self, self?.localTarget(for: event)) {
                    case (let owner?, let shortcut?):
                        owner.handleLocal(event, as: shortcut)
                        return nil
                    default: return event
                    }
                }
                let tracking = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeSources.rawValue, true, 0) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.drainMenuEvents() }
                }
                switch tracking {
                case let tracking?: CFRunLoopAddObserver(CFRunLoopGetMain(), tracking, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
                case nil: ()
                }
                menuMonitors = MenuMonitors(local: local, tracking: tracking)
            case (nil, let monitors?):
                menuMonitors = nil
                switch monitors.local {
                case let local?: NSEvent.removeMonitor(local)
                case nil: ()
                }
                switch monitors.tracking {
                case let tracking?: CFRunLoopObserverInvalidate(tracking)
                case nil: ()
                }
            default: ()
            }
        }

        private func drainMenuEvents() {
            sequence(state: NSApplication.shared) { [self] app -> (NSEvent, SystemShortcut)? in
                let head = app.nextEvent(matching: .any, until: .distantPast, inMode: .eventTracking, dequeue: false)
                return head.flatMap(localTarget(for:)).flatMap { shortcut in
                    app.nextEvent(matching: .any, until: .distantPast, inMode: .eventTracking, dequeue: true).map { event in (event, shortcut) }
                }
            }.forEach { event, shortcut in handleLocal(event, as: shortcut) }
        }

        private func localTarget(for event: NSEvent) -> SystemShortcut? {
            switch event.type {
            case .keyDown where !event.isARepeat:
                let claimed = localClaims[event.keyCode]
                switch (claimed, claimed.flatMap { registrations[$0]?.press?.source }) {
                case (let shortcut?, .menu?): return shortcut
                case (_?, _):
                    localClaims[event.keyCode] = nil
                    updateMenuMonitors()
                case (nil, _): ()
                }
                let observed =
                    mode == .menu
                    ? SystemShortcut(event: event, functionHeld: event.modifierFlags.contains(.function) && CGEventSource.keyState(.combinedSessionState, key: Key.Special.fn.codes.key))
                    : nil
                return observed.flatMap { candidate in
                    let ordinary =
                        candidate.modifierMask.contains(.capsLock)
                        ? SystemShortcut(keyCode: candidate.keyCode, modifierMask: candidate.modifierMask.subtracting(.capsLock))
                        : nil
                    return registrations[candidate]?.acceptsMenuEvents == true
                        ? candidate
                        : ordinary.flatMap { registrations[$0]?.acceptsMenuEvents == true ? $0 : nil }
                }
            case .keyDown, .keyUp: return localClaims[event.keyCode]
            default: return nil
            }
        }

        private func handleLocal(_ event: NSEvent, as shortcut: SystemShortcut) {
            switch event.type {
            case .keyDown where localClaims[event.keyCode] == nil:
                localClaims[event.keyCode] = shortcut
                _ = beginPress(for: shortcut, source: .menu)
            case .keyDown where event.isARepeat:
                switch registrations[shortcut]?.press {
                case let press? where press.source == .menu: repeatPress(for: shortcut, press: press.id)
                default: ()
                }
            case .keyUp:
                localClaims[event.keyCode] = nil
                updateMenuMonitors()
                switch registrations[shortcut]?.press?.source {
                case .menu?: emit(endPress(for: shortcut, with: .released))
                case .carbon?, nil: ()
                }
            default: ()
            }
        }

        // --- [CARBON]

        private func dispatch(_ kind: GlobalHotKeyEventKind, from id: UInt32) -> OSStatus {
            switch (mode, routes[id], kind) {
            case (.global, let shortcut?, .pressed): beginPress(for: shortcut, source: .carbon) ? noErr : OSStatus(eventNotHandledErr)
            case (.global, let shortcut?, .released): release(shortcut)
            default: OSStatus(eventNotHandledErr)
            }
        }

        private func release(_ shortcut: SystemShortcut) -> OSStatus {
            let claimed = registrations[shortcut]?.press != nil
            emit(endPress(for: shortcut, with: .released))
            return claimed ? noErr : OSStatus(eventNotHandledErr)
        }

        private nonisolated static func receive(_ event: EventRef?) -> OSStatus {
            let target: (id: UInt32, kind: GlobalHotKeyEventKind)? = unsafe event.flatMap { (event: EventRef) in
                var hotKeyID = EventHotKeyID()
                let status = unsafe GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                let kind: GlobalHotKeyEventKind? =
                    switch Int(unsafe GetEventKind(event)) {
                    case kEventHotKeyPressed: .pressed
                    case kEventHotKeyReleased: .released
                    default: nil
                    }
                return (status, hotKeyID.signature) == (noErr, signature) ? kind.map { (hotKeyID.id, $0) } : nil
            }
            return switch (target, Thread.isMainThread) {
            case (let target?, true): MainActor.assumeIsolated { current?.dispatch(target.kind, from: target.id) ?? OSStatus(eventNotHandledErr) }
            default: OSStatus(eventNotHandledErr)
            }
        }
    }
}
