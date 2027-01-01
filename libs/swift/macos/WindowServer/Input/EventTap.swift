internal import Algorithms
public import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
internal import MacOSSPI
internal import Privacy
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class EventTap: Sendable {
    public enum Source: Hashable, Sendable {
        case location(CGEventTapLocation)
        case process(pid_t)
    }

    private final class Callback: Sendable {
        let receive: @Sendable (CGEventType, CGEvent) -> CGEvent?

        init(_ tap: EventTap, listenOnly: Bool, handler: @escaping @Sendable (EventTap, CGEventType, CGEvent) -> CGEvent?) {
            receive = { [weak tap] type, event in
                switch tap {
                case let tap? where !tap.invalidated.load(ordering: .acquiring):
                    let result = handler(tap, type, event)
                    return listenOnly ? event : result
                default: return event
                }
            }
        }
    }

    private struct Installation: Sendable {
        let port: CFMachPort
        let callback: Callback
        let thread: DedicatedRunLoopThread

        var isEnabled: Bool {
            get { CGEvent.tapIsEnabled(tap: port) }
            nonmutating set { CGEvent.tapEnable(tap: port, enable: newValue) }
        }

        func invalidate() {
            isEnabled = false
            thread.perform {
                CFMachPortInvalidate(port)
                extendLifetime(callback)
            }
        }
    }

    private static let eventThread = DedicatedRunLoopThread(name: String(reflecting: EventTap.self), qualityOfService: .userInteractive)
    private let invalidated = Atomic(false)
    private let live = Mutex<Installation?>(nil)

    public init(
        _ origin: Source, eventsOfInterest: CGEventMask, placement: CGEventTapPlacement = .headInsertEventTap, options: CGEventTapOptions = .defaultTap, enabled: Bool = true,
        thread: DedicatedRunLoopThread? = nil, handler: @escaping @Sendable (EventTap, CGEventType, CGEvent) -> CGEvent?
    ) throws(WindowServerError) {
        let thread = thread ?? Self.eventThread
        let listenOnly = options == .listenOnly
        try thread.run { [self] () throws(WindowServerError) in
            let callback = Callback(self, listenOnly: listenOnly, handler: handler)
            defer { extendLifetime(callback) }
            let context = unsafe Unmanaged.passUnretained(callback).toOpaque()
            let created: CFMachPort? =
                switch origin {
                case .location(let location): unsafe CGEvent.tapCreate(tap: location, place: placement, options: options, eventsOfInterest: eventsOfInterest, callback: Self.receive, userInfo: context)
                case .process(let pid): unsafe CGEvent.tapCreateForPid(pid: pid, place: placement, options: options, eventsOfInterest: eventsOfInterest, callback: Self.receive, userInfo: context)
                }
            let port = try WindowServerError.require(created, or: (listenOnly ? Permission.listenEvent : .accessibility).missing.map(WindowServerError.privacy) ?? .refused)
            CGEvent.tapEnable(tap: port, enable: enabled)
            switch CFMachPortCreateRunLoopSource(nil, port, 0) {
            case nil:
                CFMachPortInvalidate(port)
                throw .refused
            case let source?:
                live.withLock { $0 = Installation(port: port, callback: callback, thread: thread) }
                CFRunLoopAddSource(thread.runLoop, source, .commonModes)
            }
        }
    }

    private static let receive: CGEventTapCallBack = { _, type, event, context in
        let callback = unsafe context.map { address in unsafe Unmanaged<Callback>.fromOpaque(address).takeUnretainedValue() }
        defer { extendLifetime(callback) }
        switch callback.map({ $0.receive(type, event) }) {
        case .some(nil): return nil
        case .some(let replacement?) where replacement !== event: return unsafe Unmanaged.passRetained(replacement)
        default: return unsafe Unmanaged.passUnretained(event)
        }
    }

    deinit { invalidate() }

    public var isEnabled: Bool {
        get { live.withLock { $0?.isEnabled == true } }
        set { live.withLock { $0?.isEnabled = newValue } }
    }

    public static func installed(limit: Int = 256) throws(WindowServerError) -> [CGEventTapInformation] {
        let capacity = try WindowServerError.require(UInt32(exactly: limit), or: .refused)
        return try unsafe [CGEventTapInformation](unsafeUninitializedCapacity: limit) { buffer, written throws(WindowServerError) in
            var count: UInt32 = 0
            try WindowServerError.check(unsafe CGGetEventTapList(capacity, buffer.baseAddress, &count))
            written = min(Int(count), buffer.count)
        }
    }

    public func invalidate() {
        invalidated.store(true, ordering: .releasing)
        live.withLock { $0.take() }?.invalidate()
    }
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
