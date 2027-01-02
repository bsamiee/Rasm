internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

extension Broadcast where Element == InputEvent {
    func delivered(isolation _: isolated (any Actor)? = #isolation, during work: () throws -> Void) async rethrows -> [InputEvent] {
        let events = stream()
        do {
            defer { finish() }
            try work()
        }
        return await Array(events)
    }
}

final class InMemoryEventTap: Sendable {
    struct Installed: Sendable {
        let mask: CGEventMask
        let options: CGEventTapOptions
        let handler: @Sendable (CGEventType, CGEvent) -> CGEvent?
        var isEnabled = false
        var isStopped = false

        func receives(_ kind: CGEventType) -> Bool { [.tapDisabledByTimeout, .tapDisabledByUserInput].contains(kind) || mask & 1 << kind.rawValue != 0 }
    }

    let taps = Mutex<[Installed]>([])
    let switches = Recorded<Bool>()
    let replays = Recorded<CGEventType>()
    let flagReads = Recorded<CGEventFlags>()
    let events = Broadcast<InputEvent>()
    let heldFlags = Mutex<CGEventFlags>([])
    let whileStarting = Mutex<(@Sendable () -> Void)?>(nil)
    let wakes = Deferred<Void, Never>()
    private let hold = Mutex(Duration.zero)
    private let clock: HeldClock
    private let origin: ContinuousClock.Instant

    init() {
        let clock = HeldClock { [wakes] _ in try await wakes.value() }
        (self.clock, origin) = (clock, clock.now)
    }

    var now: Duration { origin.duration(to: clock.now) }
    var stopped: [Bool] { taps.withLock { taps in taps.map(\.isStopped) } }

    private var client: EventTapClient {
        EventTapClient(
            start: { [self] _, mask, options, handler in
                whileStarting.withLock(\.self)?()
                let changes = options == .defaultTap ? switches : nil
                let index = taps.withLock { taps in
                    taps.append(Installed(mask: mask, options: options, handler: handler))
                    return taps.count - 1
                }
                return EventTapClient.Tap(
                    stop: { [self] in taps.withLock { taps in taps[index].isStopped = true } },
                    setEnabled: { [self] isEnabled in
                        taps.withLock { taps in taps[index].isEnabled = isEnabled }
                        changes?.append(isEnabled)
                    }, isEnabled: { [self] in taps.withLock { taps in taps[index].isEnabled } },
                    replay: { [self] packet in
                        let kind = CGEvent(withDataAllocator: nil, data: packet as CFData)?.type
                        return kind.map { kind in
                            replays.append(kind)
                            return true
                        } ?? false
                    })
            },
            heldFlags: { [self] in
                let flags = heldFlags.withLock(\.self)
                flagReads.append(flags)
                return flags
            }, uptime: { [self] in now })
    }

    static func started(
        _ policy: EventTapPolicy = EventTapPolicy(drag: nil), raise: @escaping @Sendable (EventTapRouter.Raise) async throws(WindowControlError) -> Bool = { _ in false }
    ) throws(any Error) -> (double: InMemoryEventTap, router: EventTapRouter) {
        let double = InMemoryEventTap()
        let router = EventTapRouter(
            broadcast: double.events, policy: policy,
            acceptsHeldKeys: {
                double.clock.advance(by: double.hold.withLock { held in exchange(&held, with: .zero) })
                return true
            }, clock: double.clock, client: double.client, raise: raise)
        try router.start(secureInputActive: false)
        return (double, router)
    }

    func disable(_ options: CGEventTapOptions? = nil) {
        taps.withLock { taps in taps.indices.filter { index in options == nil || taps[index].options == options }.forEach { index in taps[index].isEnabled = false } }
    }

    func installed(_ options: CGEventTapOptions) -> Installed? { taps.withLock { taps in taps.last { tap in tap.options == options } } }

    @discardableResult func deliver(
        _ event: CGEvent, as kind: CGEventType? = nil, after pause: Duration = .milliseconds(1), holding length: Duration = .zero, to options: CGEventTapOptions = .defaultTap,
        stamped time: Duration? = nil
    ) -> Bool {
        clock.advance(by: pause)
        event.timestamp = CGEventTimestamp((time ?? now) / .nanoseconds(1))
        hold.withLock { hold in hold = length }
        let kind = kind ?? event.type
        return installed(options).map { tap in tap.receives(kind) && tap.handler(kind, event) == nil } == true
    }
}

extension CGEvent {
    static func keyboard(_ kind: CGEventType, code: CGKeyCode = Key.unmappedCode, flags: CGEventFlags = [], at location: CGPoint = .zero) throws -> CGEvent {
        let event = try #require(CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: code, keyDown: kind != .keyUp))
        (event.type, event.flags, event.location) = (kind, flags, location)
        return event
    }

    static func mouse(_ kind: CGEventType, at location: CGPoint, button: CGMouseButton = .left, flags: CGEventFlags = []) throws -> CGEvent {
        let event = try #require(CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: kind, mouseCursorPosition: location, mouseButton: button))
        event.flags = flags
        return event
    }

    static func notice() throws -> CGEvent { try #require(CGEvent(source: CGEventSource(stateID: .privateState))) }
}
