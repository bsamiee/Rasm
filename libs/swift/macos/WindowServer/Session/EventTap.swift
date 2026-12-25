internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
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

        deinit { registration.cancel() }
    }

    private let live = Mutex<Live?>(nil)

    public init(
        _ origin: Source, eventsOfInterest: CGEventMask, placement: CGEventTapPlacement = .headInsertEventTap, options: CGEventTapOptions = .defaultTap, thread: DedicatedRunLoopThread? = nil,
        handler: @escaping @Sendable (EventTap, CGEventType, CGEvent) -> CGEvent?
    ) throws(WindowServerError) {
        let thread = thread ?? .eventTaps
        let registration = tapHandlers.register { [weak self] type, event in
            switch self {
            case let tap?: handler(tap, type, event)
            case nil: event
            }
        }
        let receive: CGEventTapCallBack = { _, type, event, context in
            let next = unsafe tapHandlers[context].map { handler in handler(type, event) } ?? event
            return unsafe next.map { next in unsafe next === event ? Unmanaged.passUnretained(next) : Unmanaged.passRetained(next) }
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
            case nil: throw (options == .listenOnly ? Permission.listenEvent : .accessibility).missing.map(WindowServerError.privacy) ?? .refused
            }
        try live.withLock { live throws(WindowServerError) in
            switch CFMachPortCreateRunLoopSource(nil, port, 0) {
            case let source?: live = Live(port: port, source: RunLoopSource(source: source, runLoop: thread.runLoop, port: port), registration: registration, thread: thread)
            case nil:
                CFMachPortInvalidate(port)
                throw WindowServerError.refused
            }
        }
        isEnabled = true
    }

    public static func installed(limit: Int = 256) throws(WindowServerError) -> [CGEventTapInformation] {
        try unsafe [CGEventTapInformation](unsafeUninitializedCapacity: limit) { buffer, written throws(WindowServerError) in
            var count: UInt32 = 0
            try WindowServerError.check(unsafe CGGetEventTapList(UInt32(buffer.count), buffer.baseAddress, &count))
            written = min(Int(count), buffer.count)
        }
    }

    public var isEnabled: Bool {
        get { live.withLock { live in (live?.port).map(CGEvent.tapIsEnabled(tap:)) ?? false } }
        set {
            live.withLock { live in
                switch live?.port {
                case let port?: CGEvent.tapEnable(tap: port, enable: newValue)
                case nil: ()
                }
            }
        }
    }

    public func invalidate() { _ = live.withLock { live in live.take() } }
}
