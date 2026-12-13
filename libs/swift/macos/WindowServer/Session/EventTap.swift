internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Foundation
internal import PrivateSPI
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

package struct DockSwipe: Equatable, Sendable {
    package enum Motion: Int64, Equatable, Sendable { case horizontal = 1, vertical = 2, pinch = 3 }

    package enum Phase: Int64, Equatable, Sendable { case began = 1, changed = 2, ended = 4, cancelled = 8 }

    private static let hidType = CGEventField(rawValue: 110)
    private static let motionField = CGEventField(rawValue: 123)
    private static let phaseField = CGEventField(rawValue: 132)
    private static let dockSwipeHIDType: Int64 = 23

    package let senderID: UInt64
    package let motion: Motion
    package let phase: Phase

    package init(senderID: UInt64, motion: Motion, phase: Phase) { (self.senderID, self.motion, self.phase) = (senderID, motion, phase) }

    package init?(_ event: CGEvent) {
        switch unsafe (
            Self.hidType.map(event.getIntegerValueField), Self.motionField.map(event.getIntegerValueField).flatMap(Motion.init(rawValue:)),
            Self.phaseField.map(event.getIntegerValueField).flatMap(Phase.init(rawValue:)), event.getIntegerValueField(.eventSourceUnixProcessID), CGEventCopyIOHIDEvent, IOHIDEventGetSenderID
        ) {
        case let (type?, motion?, phase?, 0, copy?, senderID?) where event.type == .dockControl && type == Self.dockSwipeHIDType:
            let sender = unsafe copy(event).map { hid in unsafe senderID(hid.takeRetainedValue()) } ?? 0
            switch sender {
            case 0: return nil
            default: self.init(senderID: sender, motion: motion, phase: phase)
            }
        default: return nil
        }
    }
}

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
    ) throws(WindowServerError) {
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
            case nil: throw WindowServerError(subject: "CGEventTapCreate", reason: .refused)
            }
        let source: RunLoopSource
        switch CFMachPortCreateRunLoopSource(nil, port, 0) {
        case let created?: source = RunLoopSource(source: created, runLoop: thread.runLoop, port: port)
        case nil:
            CFMachPortInvalidate(port)
            throw WindowServerError(subject: "CFMachPortCreateRunLoopSource", reason: .refused)
        }
        CGEvent.tapEnable(tap: port, enable: true)
        live = Mutex(Live(port: port, source: source, registration: registration, thread: thread))
    }

    // --- [CONTROL]

    package func invalidate() { _ = live.withLock { live in live.take() } }
}
