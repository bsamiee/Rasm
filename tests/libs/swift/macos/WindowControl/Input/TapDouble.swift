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

// --- [TYPES] ---------------------------------------------------------------------------

final class TapDouble: Sendable {
    struct Installed: Sendable {
        let mask: CGEventMask
        let options: CGEventTapOptions
        let handler: @Sendable (CGEventType, CGEvent) -> Bool
        var isEnabled = false
        var isStopped = false

        func receives(_ kind: CGEventType) -> Bool { [.tapDisabledByTimeout, .tapDisabledByUserInput].contains(kind) || mask & 1 << kind.rawValue != 0 }
    }

    let taps = Mutex<[Installed]>([])
    let switches = Recorded<Bool>()
    let replays = Recorded<CGEventType>()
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

    static func started(_ policy: EventTapPolicy = EventTapPolicy(drag: nil)) throws -> (double: TapDouble, router: EventTapRouter) {
        let double = TapDouble()
        let router = EventTapRouter(broadcast: double.events, policy: policy, clock: double.clock, client: double.client)
        try router.start(secureInputActive: false)
        return (double, router)
    }

    var now: Duration { origin.duration(to: clock.now) }

    var stopped: [Bool] { taps.withLock { taps in taps.map(\.isStopped) } }

    private var client: EventTapClient {
        EventTapClient(
            start: { [self] _, mask, options, handler in
                whileStarting.withLock(\.self)?()
                let index = taps.withLock { taps in
                    taps.append(Installed(mask: mask, options: options, handler: handler))
                    return taps.count - 1
                }
                return EventTapClient.Tap(
                    stop: { [self] in taps.withLock { taps in taps[index].isStopped = true } },
                    setEnabled: { [self] isEnabled in
                        taps.withLock { taps in taps[index].isEnabled = isEnabled }
                        [isEnabled].filter { _ in options == .defaultTap }.forEach(switches.append)
                    }, isEnabled: { [self] in taps.withLock { taps in taps[index].isEnabled } },
                    replay: { [self] packet in
                        let kind = CGEvent(withDataAllocator: nil, data: packet as CFData)?.type
                        [kind].compactMap(\.self).forEach(replays.append)
                        return kind != nil
                    })
            }, heldFlags: { [self] in heldFlags.withLock(\.self) },
            uptime: { [self] in
                defer { clock.advance(by: hold.withLock { hold in exchange(&hold, with: .zero) }) }
                return now
            })
    }

    func installed(_ options: CGEventTapOptions) -> Installed? { taps.withLock { taps in taps.last { tap in tap.options == options } } }

    @discardableResult func deliver(
        _ event: CGEvent, as kind: CGEventType? = nil, after pause: Duration = .milliseconds(1), holding length: Duration = .zero, to options: CGEventTapOptions = .defaultTap
    ) -> Bool {
        clock.advance(by: pause)
        event.timestamp = CGEventTimestamp(now / .nanoseconds(1))
        hold.withLock { hold in hold = length }
        let kind = kind ?? event.type
        return installed(options).map { tap in tap.receives(kind) && tap.handler(kind, event) } == true
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
