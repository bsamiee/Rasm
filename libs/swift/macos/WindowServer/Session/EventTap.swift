public import Errors
@unsafe @preconcurrency public import CoreFoundation
public import CoreGraphics
public import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum EventTapDisposition: ~Sendable {
    case passThrough
    case swallow
    case replace(CGEvent)
}

// --- [SERVICES] ------------------------------------------------------------------------

private enum EventTapRegistry {
    struct State: Sendable {
        var nextToken: UInt = 1
        var handlers: [UInt: @Sendable (CGEventType, CGEvent) -> EventTapDisposition] = [:]
    }

    static let state = Mutex(State())

    static func register(_ handler: @escaping @Sendable (CGEventType, CGEvent) -> EventTapDisposition) -> UInt {
        state.withLock { current in
            let token = current.nextToken
            current.nextToken &+= 1
            current.handlers[token] = handler
            return token
        }
    }

    static func unregister(_ token: UInt) {
        _ = state.withLock { current in current.handlers.removeValue(forKey: token) }
    }

    @unsafe
    static func dispatch(type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
        guard let userInfo = unsafe userInfo else { return unsafe Unmanaged.passUnretained(event) }
        let token = UInt(bitPattern: userInfo)
        guard let handler = state.withLock({ current in current.handlers[token] }) else {
            return unsafe Unmanaged.passUnretained(event)
        }
        return switch handler(type, event) {
            case .passThrough: unsafe Unmanaged.passUnretained(event)
            case .swallow: nil
            case .replace(let replacement): unsafe Unmanaged.passUnretained(replacement)
        }
    }
}

public final class EventTap: Sendable {
    // --- [TYPES]

    private struct TapState: ~Copyable {
        var port: CFMachPort?
        var source: RunLoopSource?
        var ownedThread: DedicatedRunLoopThread?
        var token: UInt?
    }

    // --- [STATE]

    private let state: Mutex<TapState>

    // --- [INITIALIZATION]

    public init(
        location: CGEventTapLocation,
        eventsOfInterest: CGEventMask,
        placement: CGEventTapPlacement = .headInsertEventTap,
        options: CGEventTapOptions = .defaultTap,
        thread: DedicatedRunLoopThread? = nil,
        threadName: String = "rasm.windowserver.eventtap",
        qualityOfService: QualityOfService = .userInteractive,
        handler: @escaping @Sendable (CGEventType, CGEvent) -> EventTapDisposition,
    ) throws(DomainError<WindowServerReason>) {
        let ownedThread: DedicatedRunLoopThread? =
            if thread != nil {
                nil
            } else {
                DedicatedRunLoopThread(name: threadName, qualityOfService: qualityOfService)
            }
        guard let activeRunLoop = (thread ?? ownedThread)?.runLoop else {
            throw DomainError<WindowServerReason>(subject: "DedicatedRunLoopThread", reason: .refused)
        }
        let token = EventTapRegistry.register(handler)
        let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
        guard
            let port = unsafe CGEvent.tapCreate(
                tap: location,
                place: placement,
                options: options,
                eventsOfInterest: eventsOfInterest,
                callback: eventTapTrampoline,
                userInfo: context,
            )
        else {
            EventTapRegistry.unregister(token)
            ownedThread?.stop()
            throw DomainError<WindowServerReason>(subject: "CGEventTapCreate", reason: .refused)
        }
        guard let source = RunLoopSource(port: port, runLoop: activeRunLoop) else {
            CFMachPortInvalidate(port)
            EventTapRegistry.unregister(token)
            ownedThread?.stop()
            throw DomainError<WindowServerReason>(subject: "CFMachPortCreateRunLoopSource", reason: .refused)
        }
        CGEvent.tapEnable(tap: port, enable: true)
        state = Mutex(TapState(port: port, source: source, ownedThread: ownedThread, token: token))
    }

    deinit {
        invalidate()
    }

    // --- [CONTROL]

    public var isEnabled: Bool {
        state.withLock { current in current.port }.map(CGEvent.tapIsEnabled(tap:)) ?? false
    }

    public func setEnabled(_ enabled: Bool) {
        if let port = state.withLock({ current in current.port }) {
            CGEvent.tapEnable(tap: port, enable: enabled)
        }
    }

    public func invalidate() {
        let teardown: (token: UInt?, ownedThread: DedicatedRunLoopThread?) = state.withLock { current in
            current.port = nil
            current.source = nil
            return (current.token.take(), current.ownedThread.take())
        }
        if let token = teardown.token {
            EventTapRegistry.unregister(token)
        }
        teardown.ownedThread?.stop()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private let eventTapTrampoline: CGEventTapCallBack = { _, type, event, userInfo in
    unsafe EventTapRegistry.dispatch(type: type, event: event, userInfo: userInfo)
}
