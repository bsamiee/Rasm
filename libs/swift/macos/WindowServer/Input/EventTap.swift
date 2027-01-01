internal import Algorithms
public import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
internal import MacOSSPI
internal import Privacy
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let tapHandlers = CallbackRegistry<@Sendable (CGEventType, CGEvent) -> CGEvent?>()

// --- [TYPES] ---------------------------------------------------------------------------

public final class EventTap: Sendable {
    public enum Source: Hashable, Sendable {
        case location(CGEventTapLocation)
        case process(pid_t)
    }

    private static let eventThread = DedicatedRunLoopThread(name: "Event tap", qualityOfService: .userInteractive)

    private struct Installation: Sendable {
        let port: CFMachPort
        let thread: DedicatedRunLoopThread
        let registration: CallbackRegistry<@Sendable (CGEventType, CGEvent) -> CGEvent?>.Registration

        func invalidate() {
            registration.cancel()
            CGEvent.tapEnable(tap: port, enable: false)
            @Sendable func remove() {
                CFMachPortInvalidate(port)
                extendLifetime(thread)
            }
            CFRunLoopGetCurrent() === thread.runLoop ? remove() : thread.runLoop.perform(remove)
        }
    }

    private let live = Mutex<Installation?>(nil)

    public init(
        _ origin: Source, eventsOfInterest: CGEventMask, placement: CGEventTapPlacement = .headInsertEventTap, options: CGEventTapOptions = .defaultTap, enabled: Bool = true,
        thread: DedicatedRunLoopThread? = nil, handler: @escaping @Sendable (EventTap, CGEventType, CGEvent) -> CGEvent?
    ) throws(WindowServerError) {
        let thread = thread ?? Self.eventThread
        let isListenOnly = options == .listenOnly
        let registration = tapHandlers.register { [weak self] type, event in
            switch self {
            case let tap?:
                let result = handler(tap, type, event)
                return isListenOnly ? event : result
            case nil: return event
            }
        }
        let receive: CGEventTapCallBack = { _, type, event, context in
            switch unsafe tapHandlers[context].map({ $0(type, event) }) {
            case .some(nil): return nil
            case .some(let replacement?) where replacement !== event: return unsafe Unmanaged.passRetained(replacement)
            default: return unsafe Unmanaged.passUnretained(event)
            }
        }
        let created: CFMachPort? =
            switch origin {
            case .location(let location):
                unsafe CGEvent.tapCreate(tap: location, place: placement, options: options, eventsOfInterest: eventsOfInterest, callback: receive, userInfo: registration.context)
            case .process(let pid): unsafe CGEvent.tapCreateForPid(pid: pid, place: placement, options: options, eventsOfInterest: eventsOfInterest, callback: receive, userInfo: registration.context)
            }
        let port = try WindowServerError.require(created, or: (isListenOnly ? Permission.listenEvent : .accessibility).missing.map(WindowServerError.privacy) ?? .refused)
        CGEvent.tapEnable(tap: port, enable: false)
        switch CFMachPortCreateRunLoopSource(nil, port, 0) {
        case nil:
            CFMachPortInvalidate(port)
            throw .refused
        case let source?:
            live.withLock { current in
                current = Installation(port: port, thread: thread, registration: registration)
                CFRunLoopAddSource(thread.runLoop, source, .commonModes)
                CFRunLoopWakeUp(thread.runLoop)
                CGEvent.tapEnable(tap: port, enable: enabled)
            }
        }
    }

    deinit { invalidate() }

    public var isEnabled: Bool {
        get { live.withLock { $0.map { CGEvent.tapIsEnabled(tap: $0.port) } ?? false } }
        set {
            live.withLock { current in
                switch current {
                case let tap?: CGEvent.tapEnable(tap: tap.port, enable: newValue)
                case nil: break
                }
            }
        }
    }

    public static func installed(limit: Int = 256) throws(WindowServerError) -> [CGEventTapInformation] {
        let capacity = try WindowServerError.require(UInt32(exactly: limit), or: .refused)
        return try unsafe [CGEventTapInformation](unsafeUninitializedCapacity: limit) { buffer, written throws(WindowServerError) in
            var count: UInt32 = 0
            try WindowServerError.check(unsafe CGGetEventTapList(capacity, buffer.baseAddress, &count))
            written = min(Int(count), buffer.count)
        }
    }

    public func invalidate() { live.withLock { $0.take() }?.invalidate() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public static func symbolicHotKeys(in ids: some Sequence<UInt32> = UInt32.zero..<512) throws(WindowServerError) -> [UInt32: (keyCode: CGKeyCode, flags: CGEventFlags)] {
        let read = try unsafe WindowServerError.require(CGSGetSymbolicHotKeyValue, or: .init(CGError.notImplemented))
        return Dictionary(
            uniqueKeysWithValues: ids.uniqued().compactMap { id -> (UInt32, (keyCode: CGKeyCode, flags: CGEventFlags))? in
                var (character, keyCode, modifiers): (UInt16, CGKeyCode, UInt64) = (0, .max, 0)
                let status = unsafe read(id, &character, &keyCode, &modifiers)
                return status == .success && keyCode != .max ? (id, (keyCode, CGEventFlags(rawValue: modifiers))) : nil
            })
    }

    public static func isSymbolicHotKeyEnabled(_ id: UInt32) -> Bool? { CGSIsSymbolicHotKeyEnabled?(id) }
    public static func setSymbolicHotKey(_ id: UInt32, enabled: Bool) throws(WindowServerError) { try WindowServerError.check(CGSSetSymbolicHotKeyEnabled?(id, enabled) ?? .notImplemented) }
}
