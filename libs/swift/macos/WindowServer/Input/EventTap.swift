public import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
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

    private struct Live: ~Copyable, Sendable {
        let port: CFMachPort
        let source: RunLoopSource
        let registration: CallbackRegistry<@Sendable (CGEventType, CGEvent) -> CGEvent?>.Registration
        let thread: DedicatedRunLoopThread

        deinit {
            registration.cancel()
            CFMachPortInvalidate(port)
        }
    }

    private static let eventThread = DedicatedRunLoopThread(name: "Event tap", qualityOfService: .userInteractive)

    private let live = Mutex<Live?>(nil)

    public init(
        _ origin: Source, eventsOfInterest: CGEventMask, placement: CGEventTapPlacement = .headInsertEventTap, options: CGEventTapOptions = .defaultTap, enabled: Bool = true, thread: DedicatedRunLoopThread? = nil,
        handler: @escaping @Sendable (EventTap, CGEventType, CGEvent) -> CGEvent?
    ) throws(WindowServerError) {
        let thread = thread ?? Self.eventThread
        let registration = tapHandlers.register { [weak self] type, event in
            switch self {
            case let tap?: handler(tap, type, event)
            case nil: event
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
        let port: CFMachPort =
            switch created {
            case let port?: port
            case nil where options == .listenOnly: throw Permission.listenEvent.missing.map(WindowServerError.privacy) ?? .refused
            case nil: throw Permission.accessibility.missing.map(WindowServerError.privacy) ?? .refused
            }
        CGEvent.tapEnable(tap: port, enable: false)
        switch CFMachPortCreateRunLoopSource(nil, port, 0) {
        case let source?:
            live.withLock { $0 = Live(port: port, source: RunLoopSource(source: source, runLoop: thread.runLoop), registration: registration, thread: thread) }
            switch enabled {
            case true: CGEvent.tapEnable(tap: port, enable: true)
            case false: ()
            }
        case nil:
            CFMachPortInvalidate(port)
            throw .refused
        }
    }

    public static func installed(limit: Int = 256) throws(WindowServerError) -> [CGEventTapInformation] {
        let capacity: UInt32 =
            switch UInt32(exactly: limit) {
            case let count?: count
            case nil: throw .refused
            }
        return try unsafe [CGEventTapInformation](unsafeUninitializedCapacity: limit) { buffer, written throws(WindowServerError) in
            var count: UInt32 = 0
            try WindowServerError.check(unsafe CGGetEventTapList(capacity, buffer.baseAddress, &count))
            written = min(Int(count), buffer.count)
        }
    }

    private var port: CFMachPort? { live.withLock { $0?.port } }

    public var isEnabled: Bool {
        get { port.map(CGEvent.tapIsEnabled(tap:)) ?? false }
        set {
            switch port {
            case let port?: CGEvent.tapEnable(tap: port, enable: newValue)
            case nil: ()
            }
        }
    }

    public func invalidate() { _ = live.withLock { live in live.take() } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public static var symbolicHotKeys: [UInt32: (keyCode: CGKeyCode, flags: CGEventFlags)] {
        let assigned = (0..<512 as Range<UInt32>).compactMap { id -> (UInt32, (keyCode: CGKeyCode, flags: CGEventFlags))? in
            var (character, keyCode, modifiers): (UInt16, CGKeyCode, UInt64) = (0, .max, 0)
            let status = unsafe CGSGetSymbolicHotKeyValue?(id, &character, &keyCode, &modifiers)
            return switch status {
            case .success? where keyCode != .max: (id, (keyCode, CGEventFlags(rawValue: modifiers)))
            default: nil
            }
        }
        return Dictionary(uniqueKeysWithValues: assigned)
    }

    public static func isSymbolicHotKeyEnabled(_ id: UInt32) -> Bool? { CGSIsSymbolicHotKeyEnabled?(id) }

    public static func setSymbolicHotKey(_ id: UInt32, enabled: Bool) throws(WindowServerError) { try WindowServerError.check(CGSSetSymbolicHotKeyEnabled?(id, enabled) ?? .notImplemented) }
}
