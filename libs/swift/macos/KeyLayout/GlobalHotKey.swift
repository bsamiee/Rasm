internal import Carbon.HIToolbox
public import Errors

// --- [TYPES] ---------------------------------------------------------------------------

public enum GlobalHotKeyEventKind: CaseIterable, Equatable, Hashable, Sendable {
    case pressed
    case released

    var eventKind: UInt32 {
        switch self {
        case .pressed: UInt32(kEventHotKeyPressed)
        case .released: UInt32(kEventHotKeyReleased)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@safe @MainActor public final class GlobalHotKey {
    // --- [SUSPENSION]

    @MainActor public final class Suspension {
        public init() { GlobalHotKey.suspensions += 1 }

        isolated deinit { GlobalHotKey.suspensions -= 1 }
    }

    public static var isSuspended: Bool { suspensions > 0 }

    // --- [STATE]

    private nonisolated static let signature: OSType = 0x4B4C_5954
    private nonisolated static let handler: EventHandlerUPP = { _, event, _ in unsafe GlobalHotKey.deliver(event) }
    private static var handlers: [UInt32: @MainActor @Sendable (GlobalHotKeyEventKind) -> Void] = [:]
    private static var suspensions = 0
    private static let installation: OSStatus = {
        let specs = GlobalHotKeyEventKind.allCases.map { kind in EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: kind.eventKind) }
        return unsafe InstallEventHandler(GetApplicationEventTarget(), handler, specs.count, specs, nil, nil)
    }()

    public let shortcut: SystemShortcut
    private let id: UInt32
    private let reference: EventHotKeyRef

    // --- [LIFECYCLE]

    public init(shortcut: SystemShortcut, handler: @escaping @MainActor @Sendable (GlobalHotKeyEventKind) -> Void) throws(DomainError<KeyLayoutReason>) {
        let (code, mask) = (UInt32(shortcut.keyCode), shortcut.modifierMask)
        let id = code << 8 | UInt32(mask.rawValue)
        var registered: EventHotKeyRef?
        let status: OSStatus =
            switch (Self.installation, Self.handlers[id]) {
            case (noErr, nil): unsafe RegisterEventHotKey(code, mask.carbonModifiers, EventHotKeyID(signature: Self.signature, id: id), GetApplicationEventTarget(), 0, &registered)
            case (noErr, .some): OSStatus(eventHotKeyExistsErr)
            case (let failed, _): failed
            }
        (self.shortcut, self.id) = (shortcut, id)
        unsafe reference =
            switch (status, unsafe registered) {
            case (noErr, let registered?): unsafe registered
            default: throw DomainError<KeyLayoutReason>(subject: "global hot key \(shortcut.keyCode)", reason: .carbon(status))
            }
        Self.handlers[id] = handler
    }

    isolated deinit {
        Self.handlers[id] = nil
        _ = unsafe UnregisterEventHotKey(reference)
    }

    // --- [STREAMS]

    public static func events(for shortcut: SystemShortcut) throws(DomainError<KeyLayoutReason>) -> AsyncStream<GlobalHotKeyEventKind> {
        let (stream, continuation) = AsyncStream.makeStream(of: GlobalHotKeyEventKind.self)
        let registration = try GlobalHotKey(shortcut: shortcut) { kind in continuation.yield(kind) }
        continuation.onTermination = { _ in withExtendedLifetime(registration) {} }
        return stream
    }

    // --- [DISPATCH]

    private nonisolated static func deliver(_ event: EventRef?) -> OSStatus {
        var hotKeyID = EventHotKeyID()
        let status =
            unsafe event.map { event in
                unsafe GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            } ?? OSStatus(eventNotHandledErr)
        let kind = unsafe event.map(GetEventKind).flatMap { carbon in GlobalHotKeyEventKind.allCases.first { candidate in candidate.eventKind == carbon } }
        let (id, owned) = (hotKeyID.id, hotKeyID.signature == signature)
        return switch (status, kind) {
        case (noErr, let kind?) where owned:
            MainActor.assumeIsolated {
                _ = (suspensions > 0 ? nil : handlers[id]).map { handler in handler(kind) }
                return noErr
            }
        case (noErr, _): OSStatus(eventNotHandledErr)
        case (let failed, _): failed
        }
    }
}
