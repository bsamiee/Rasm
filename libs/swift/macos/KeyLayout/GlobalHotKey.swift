internal import Carbon.HIToolbox
package import Errors

// --- [TYPES] ---------------------------------------------------------------------------

package enum GlobalHotKeyEventKind: CaseIterable, Equatable, Hashable, Sendable {
    case pressed
    case released

    var eventKind: UInt32 {
        switch self {
        case .pressed: UInt32(kEventHotKeyPressed)
        case .released: UInt32(kEventHotKeyReleased)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

package struct GlobalHotKeyEvent: Equatable, Hashable, Sendable {
    package let shortcut: SystemShortcut
    package let kind: GlobalHotKeyEventKind

    package init(shortcut: SystemShortcut, kind: GlobalHotKeyEventKind) { (self.shortcut, self.kind) = (shortcut, kind) }
}

// --- [SERVICES] ------------------------------------------------------------------------

@safe @MainActor package final class GlobalHotKey {
    // --- [SUSPENSION]

    @MainActor package final class Suspension {
        private let epoch: Int

        package init() { (epoch, GlobalHotKey.suspension.depth) = (GlobalHotKey.suspension.epoch, GlobalHotKey.suspension.depth + 1) }

        isolated deinit { GlobalHotKey.suspension.depth -= epoch == GlobalHotKey.suspension.epoch ? 1 : 0 }
    }

    private static var suspension = (epoch: 0, depth: 0)
    private static var hold: Suspension?

    package static var isSuspended: Bool {
        get { suspension.depth > 0 }
        set {
            hold = newValue ? hold ?? Suspension() : nil
            suspension = newValue ? suspension : (suspension.epoch + 1, 0)
        }
    }

    package static func withSuspended<Value, E: Error>(_ body: () async throws(E) -> Value) async throws(E) -> Value {
        let suspension = Suspension()
        defer { withExtendedLifetime(suspension) {} }
        return try await body()
    }

    // --- [DISPATCH]

    @safe @MainActor private final class Dispatcher {
        private(set) static weak var current: Dispatcher?

        private nonisolated static let callback: EventHandlerUPP = { _, event, _ in unsafe Dispatcher.deliver(event) }

        var handlers: [UInt32: @MainActor @Sendable (GlobalHotKeyEventKind) -> Void] = [:]
        private let reference: EventHandlerRef

        init() throws(DomainError<KeyLayoutReason>) {
            let specs = GlobalHotKeyEventKind.allCases.map { kind in EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: kind.eventKind) }
            unsafe reference = try DomainError.checking(subject: "global hot key event handler") { (installed: inout EventHandlerRef?) -> OSStatus in
                unsafe InstallEventHandler(GetApplicationEventTarget(), Self.callback, specs.count, specs, nil, &installed)
            }
            Self.current = self
        }

        isolated deinit { _ = unsafe RemoveEventHandler(reference) }

        private nonisolated static func deliver(_ event: EventRef?) -> OSStatus {
            let target: (id: UInt32, kind: GlobalHotKeyEventKind)? = unsafe event.flatMap { (event: EventRef) -> (id: UInt32, kind: GlobalHotKeyEventKind)? in
                var hotKeyID = EventHotKeyID()
                let read = unsafe GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                let carbon = unsafe GetEventKind(event)
                let kind: GlobalHotKeyEventKind? = GlobalHotKeyEventKind.allCases.first { kind in kind.eventKind == carbon }
                return (read, hotKeyID.signature) == (noErr, GlobalHotKey.signature) ? kind.map { kind in (hotKeyID.id, kind) } : nil
            }
            return switch target {
            case let (id, kind)?:
                MainActor.assumeIsolated {
                    _ = (GlobalHotKey.isSuspended ? nil : current?.handlers[id]).map { handler in handler(kind) }
                    return noErr
                }
            case nil: OSStatus(eventNotHandledErr)
            }
        }
    }

    // --- [STATE]

    private nonisolated static let signature: OSType = 0x4B4C_5954

    package let shortcut: SystemShortcut
    private let id: UInt32
    private let reference: EventHotKeyRef
    private let dispatcher: Dispatcher

    // --- [LIFECYCLE]

    package init(shortcut: SystemShortcut, handler: @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void) throws(DomainError<KeyLayoutReason>) {
        let (code, mask) = (UInt32(shortcut.keyCode), shortcut.modifierMask)
        let id = code << 8 | UInt32(mask.rawValue)
        let dispatcher =
            switch Dispatcher.current {
            case let current?: current
            case nil: try Dispatcher()
            }
        unsafe reference = try DomainError.checking(subject: "global hot key \(shortcut.chord)") { (registered: inout EventHotKeyRef?) -> OSStatus in
            switch dispatcher.handlers[id] {
            case nil: unsafe RegisterEventHotKey(code, mask.carbonModifiers, EventHotKeyID(signature: Self.signature, id: id), GetApplicationEventTarget(), 0, &registered)
            case .some: OSStatus(eventHotKeyExistsErr)
            }
        }
        (self.shortcut, self.id, self.dispatcher) = (shortcut, id, dispatcher)
        dispatcher.handlers[id] = handler
    }

    isolated deinit {
        dispatcher.handlers[id] = nil
        _ = unsafe UnregisterEventHotKey(reference)
    }

    // --- [STREAMS]

    package static func events(for shortcuts: some Sequence<SystemShortcut>) throws(DomainError<KeyLayoutReason>) -> AsyncStream<GlobalHotKeyEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: GlobalHotKeyEvent.self)
        let registrations = try shortcuts.map { (shortcut: SystemShortcut) throws(DomainError<KeyLayoutReason>) -> GlobalHotKey in
            try GlobalHotKey(shortcut: shortcut) { kind in continuation.yield(GlobalHotKeyEvent(shortcut: shortcut, kind: kind)) }
        }
        continuation.onTermination = { _ in withExtendedLifetime(registrations) {} }
        return stream
    }
}
