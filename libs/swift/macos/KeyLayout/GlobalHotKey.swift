internal import Carbon.HIToolbox
public import Errors
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum GlobalHotKeyEventKind: Equatable, Hashable, Sendable {
    case pressed
    case released
}

public struct GlobalHotKeyEvent: Equatable, Hashable, Sendable {
    public let shortcut: SystemShortcut
    public let kind: GlobalHotKeyEventKind

    public init(shortcut: SystemShortcut, kind: GlobalHotKeyEventKind) {
        (self.shortcut, self.kind) = (shortcut, kind)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@safe @MainActor
public final class GlobalHotKey {
    // --- [CONSTANTS]

    private static let signature: OSType = 0x4B4C_5954

    // --- [DISPATCH]

    @safe @MainActor
    private final class Dispatcher {
        static let shared = Dispatcher()

        private var suspensionDepth = 0
        private var nextID: UInt32 = 1
        private var handlers: [UInt32: @MainActor @Sendable (GlobalHotKeyEventKind) -> Void] = [:]
        private var eventHandler: EventHandlerRef?

        var isSuspended: Bool {
            get { suspensionDepth > 0 }
            set { suspensionDepth = newValue ? max(suspensionDepth, 1) : 0 }
        }

        private static let callback: EventHandlerUPP = { _, event, _ in
            guard let event = unsafe event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let readStatus = unsafe GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID,
            )
            guard readStatus == noErr else { return readStatus }
            let kind: GlobalHotKeyEventKind? =
                switch unsafe GetEventKind(event) {
                    case UInt32(kEventHotKeyPressed): .pressed
                    case UInt32(kEventHotKeyReleased): .released
                    default: nil
                }
            guard let kind else { return OSStatus(eventNotHandledErr) }
            let id = hotKeyID.id
            MainActor.assumeIsolated {
                shared.dispatch(id: id, kind: kind)
            }
            return noErr
        }

        func ensureInstalled() throws(DomainError<KeyLayoutReason>) {
            guard unsafe eventHandler == nil else { return }
            let specs = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
            ]
            var installed: EventHandlerRef?
            let status: OSStatus = unsafe InstallEventHandler(
                GetApplicationEventTarget(),
                Self.callback,
                specs.count,
                specs,
                nil,
                &installed,
            )
            guard status == noErr, let installed = unsafe installed else {
                throw DomainError<KeyLayoutReason>(subject: "global hot key event handler", osStatus: status)
            }
            unsafe eventHandler = installed
        }

        func acquireID() throws(DomainError<KeyLayoutReason>) -> UInt32 {
            try ensureInstalled()
            let start = nextID
            repeat {
                let candidate = nextID
                nextID = nextID == UInt32.max ? 1 : nextID + 1
                if handlers[candidate] == nil { return candidate }
            } while nextID != start
            removeHandlerIfEmpty()
            throw DomainError<KeyLayoutReason>(subject: "global hot key identifier", osStatus: OSStatus(eventInternalErr))
        }

        func register(id: UInt32, handler: @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void) {
            handlers[id] = handler
        }

        func unregister(id: UInt32) {
            handlers[id] = nil
            removeHandlerIfEmpty()
        }

        func removeHandlerIfEmpty() {
            guard handlers.isEmpty, let installed = unsafe eventHandler else { return }
            _ = unsafe RemoveEventHandler(installed)
            unsafe eventHandler = nil
        }

        func withSuspended<Value, E: Error>(_ body: () throws(E) -> Value) throws(E) -> Value {
            suspensionDepth += 1
            defer { suspensionDepth = max(0, suspensionDepth - 1) }
            return try body()
        }

        func withSuspended<Value, E: Error>(_ body: () async throws(E) -> Value) async throws(E) -> Value {
            suspensionDepth += 1
            defer { suspensionDepth = max(0, suspensionDepth - 1) }
            return try await body()
        }

        private func dispatch(id: UInt32, kind: GlobalHotKeyEventKind) {
            guard !isSuspended else { return }
            handlers[id]?(kind)
        }
    }

    // --- [STATE]

    public let shortcut: SystemShortcut
    private let id: UInt32
    private let reference: EventHotKeyRef

    public static var isSuspended: Bool {
        get { Dispatcher.shared.isSuspended }
        set { Dispatcher.shared.isSuspended = newValue }
    }

    public static func withSuspended<Value, E: Error>(_ body: () throws(E) -> Value) throws(E) -> Value {
        try Dispatcher.shared.withSuspended(body)
    }

    public static func withSuspended<Value, E: Error>(_ body: () async throws(E) -> Value) async throws(E) -> Value {
        try await Dispatcher.shared.withSuspended(body)
    }

    public init(shortcut: SystemShortcut, handler: @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void) throws(DomainError<KeyLayoutReason>) {
        let id = try Dispatcher.shared.acquireID()
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var registered: EventHotKeyRef?
        let status: OSStatus = unsafe RegisterEventHotKey(
            UInt32(shortcut.keyCode),
            shortcut.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &registered,
        )
        guard status == noErr, let registered = unsafe registered else {
            Dispatcher.shared.removeHandlerIfEmpty()
            throw DomainError<KeyLayoutReason>(subject: "global hot key \(shortcut.keyCode)", osStatus: status)
        }
        self.shortcut = shortcut
        self.id = id
        unsafe reference = registered
        Dispatcher.shared.register(id: id, handler: handler)
    }

    isolated deinit {
        Dispatcher.shared.unregister(id: id)
        _ = unsafe UnregisterEventHotKey(reference)
    }

    // --- [STREAMS]

    public static func events(for shortcut: SystemShortcut) throws(DomainError<KeyLayoutReason>) -> AsyncStream<GlobalHotKeyEventKind> {
        let (stream, continuation) = AsyncStream<GlobalHotKeyEventKind>.makeStream()
        let registration = try GlobalHotKey(shortcut: shortcut) { kind in
            continuation.yield(kind)
        }
        let owner = Mutex<GlobalHotKey?>(registration)
        continuation.onTermination = { _ in
            _ = owner.withLock { slot in slot.take() }
        }
        return stream
    }
}
