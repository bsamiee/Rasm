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

    private final class Live: Sendable {
        let port: CFMachPort
        let source: Mutex<RunLoopSource?>
        let registration: CallbackRegistry<@Sendable (CGEventType, CGEvent) -> CGEvent?>.Registration
        let thread: DedicatedRunLoopThread

        init(port: CFMachPort, source: consuming RunLoopSource, registration: CallbackRegistry<@Sendable (CGEventType, CGEvent) -> CGEvent?>.Registration, thread: DedicatedRunLoopThread) {
            (self.port, self.registration, self.thread) = (port, registration, thread)
            self.source = Mutex(consume source)
        }

        var isEnabled: Bool {
            get { CGEvent.tapIsEnabled(tap: port) }
            set { CGEvent.tapEnable(tap: port, enable: newValue) }
        }

        func retire() {
            registration.cancel()
            isEnabled = false
            CFRunLoopGetCurrent() === thread.runLoop ? remove() : thread.runLoop.perform { [self] in remove() }
        }

        private func remove() {
            CFMachPortInvalidate(port)
            _ = source.withLock { $0.take() }
        }
    }

    private static let eventThread = DedicatedRunLoopThread(name: "Event tap", qualityOfService: .userInteractive)

    private let live = Mutex<Live?>(nil)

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
        do throws(WindowServerError) {
            let port = try WindowServerError.require(created, or: (isListenOnly ? Permission.listenEvent : .accessibility).missing.map(WindowServerError.privacy) ?? .refused)
            CGEvent.tapEnable(tap: port, enable: false)
            let source = try WindowServerError.require(CFMachPortCreateRunLoopSource(nil, port, 0), or: .refused)
            let installed = Live(port: port, source: RunLoopSource(source: source, runLoop: thread.runLoop), registration: registration, thread: thread)
            live.withLock { $0 = installed }
            installed.isEnabled = enabled
        } catch {
            registration.cancel()
            created.map(CFMachPortInvalidate)
            throw error
        }
    }

    deinit { invalidate() }

    public var isEnabled: Bool {
        get { live.withLock { $0 }?.isEnabled == true }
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

    public func invalidate() { live.withLock { $0.take() }?.retire() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public static var symbolicHotKeys: [UInt32: (keyCode: CGKeyCode, flags: CGEventFlags)] {
        get throws(WindowServerError) {
            switch unsafe CGSGetSymbolicHotKeyValue {
            case nil: throw WindowServerError(CGError.notImplemented)
            case let read?:
                let assigned = (0..<512 as Range<UInt32>).compactMap { id -> (UInt32, (keyCode: CGKeyCode, flags: CGEventFlags))? in
                    var (character, keyCode, modifiers): (UInt16, CGKeyCode, UInt64) = (0, .max, 0)
                    return switch unsafe read(id, &character, &keyCode, &modifiers) {
                    case .success where keyCode != .max: (id, (keyCode, CGEventFlags(rawValue: modifiers)))
                    default: nil
                    }
                }
                return Dictionary(uniqueKeysWithValues: assigned)
            }
        }
    }

    public static func isSymbolicHotKeyEnabled(_ id: UInt32) -> Bool? { CGSIsSymbolicHotKeyEnabled?(id) }
    public static func setSymbolicHotKey(_ id: UInt32, enabled: Bool) throws(WindowServerError) { try WindowServerError.check(CGSSetSymbolicHotKeyEnabled?(id, enabled) ?? .notImplemented) }
}
