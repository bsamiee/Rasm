internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
package import Encoding
internal import Foundation
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

private let tapHandlers = CallbackRegistry<@Sendable (CGEventType, CGEvent) -> CGEvent?>()

package final class EventTap: Sendable {
    // --- [STATE]

    private struct Live: ~Copyable {
        let port: CFMachPort
        let source: RunLoopSource
        let registration: CallbackRegistry<@Sendable (CGEventType, CGEvent) -> CGEvent?>.Registration
        let thread: DedicatedRunLoopThread

        deinit { registration.cancel() }
    }

    private let live: Mutex<Live?>

    package var isEnabled: Bool {
        get { live.withLock { live in (live?.port).map(CGEvent.tapIsEnabled(tap:)) ?? false } }
        set { _ = live.withLock { live in (live?.port).map { port in CGEvent.tapEnable(tap: port, enable: newValue) } } }
    }

    // --- [INITIALIZATION]

    package init(
        location: CGEventTapLocation, eventsOfInterest: CGEventMask, placement: CGEventTapPlacement = .headInsertEventTap, options: CGEventTapOptions = .defaultTap,
        thread: DedicatedRunLoopThread = DedicatedRunLoopThread(name: "WindowServer.eventtap", qualityOfService: .userInteractive), handler: @escaping @Sendable (CGEventType, CGEvent) -> CGEvent?
    ) throws(DomainError<WindowServerReason>) {
        let registration = tapHandlers.register(handler)
        let port: CFMachPort =
            switch unsafe CGEvent.tapCreate(
                tap: location, place: placement, options: options, eventsOfInterest: eventsOfInterest,
                callback: { _, type, event, context in
                    let next = unsafe tapHandlers[context].map { handler in handler(type, event) } ?? event
                    return unsafe next.map { next in unsafe next === event ? Unmanaged.passUnretained(next) : Unmanaged.passRetained(next) }
                }, userInfo: registration.context)
            {
            case let port?: port
            case nil: throw DomainError<WindowServerReason>(subject: "CGEventTapCreate", reason: .refused)
            }
        let source: RunLoopSource
        switch CFMachPortCreateRunLoopSource(nil, port, 0) {
        case let created?: source = RunLoopSource(source: created, runLoop: thread.runLoop, port: port)
        case nil:
            CFMachPortInvalidate(port)
            throw DomainError<WindowServerReason>(subject: "CFMachPortCreateRunLoopSource", reason: .refused)
        }
        CGEvent.tapEnable(tap: port, enable: true)
        live = Mutex(Live(port: port, source: source, registration: registration, thread: thread))
    }

    // --- [CONTROL]

    package func invalidate() { _ = live.withLock { live in live.take() } }
}
