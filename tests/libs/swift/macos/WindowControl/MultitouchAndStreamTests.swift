internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Synchronization
internal import Testing
internal import Trackpad

@testable internal import WindowControl
@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TestMultitouchState: Sendable {
    struct State: Sendable {
        var available = true
        var devices: [UInt64] = [1]
        var failOnDeviceID: UInt64?
        var started: [UInt64] = []
        var stopped: [UInt64] = []
        var hapticCount = 0
        var streams: [UInt64: @Sendable (MultitouchFrame) -> Void] = [:]
    }

    let state = Mutex(State())

    func makeClient() -> MultitouchClient {
        MultitouchClient(
            attachedDevices: { [self] () throws(TrackpadError) in
                try state.withLock { current throws(TrackpadError) in
                    switch current.available {
                    case true: current.devices.map { id in MultitouchDevice(id: id) }
                    case false: throw TrackpadError(.unavailable)
                    }
                }
            },
            startDevice: { [self] attachment, deliver throws(WindowControlError) -> @Sendable () -> Void in
                let deviceID = attachment.id
                try state.withLock { current throws(WindowControlError) in
                    switch current.failOnDeviceID {
                    case deviceID: throw WindowControlError(.windowServer(WindowServerError(.refused)))
                    case nil, .some:
                        current.started.append(deviceID)
                        current.streams[deviceID] = deliver
                    }
                }
                return { @Sendable [self] in state.withLock { current in current.stopped.append(deviceID) } }
            }, actuateHaptic: { [self] _, _ in state.withLock { current in current.hapticCount += 1 } })
    }

    func deliver(_ frame: MultitouchFrame) { state.withLock { current in current.streams[frame.deviceID] }?(frame) }
}

private struct GestureProbe {
    private let double: TestMultitouchState
    private let events: Broadcast<InputEvent>
    private var received: AsyncStream<InputEvent>.Iterator

    init(_ double: TestMultitouchState, events: Broadcast<InputEvent>) {
        self.double = double
        self.events = events
        received = events.stream().makeAsyncIterator()
    }

    mutating func send(_ frame: MultitouchFrame) async -> TrackpadGestureEvent? {
        double.deliver(frame)
        events.yield(.hotKeyAvailabilityChanged)
        return await drained().lazy.compactMap { event in event[case: \.trackpadGesture] }.first
    }

    private mutating func drained() async -> [InputEvent] {
        switch await received.next(isolation: #isolation) {
        case .hotKeyAvailabilityChanged?, nil: []
        case let event?: [event] + (await drained())
        }
    }
}

private func makeTouches(positions: [(Double, Double)], state: MultitouchContact.State = .touching) -> [MultitouchContact] {
    positions.enumerated().map { index, point in MultitouchContact(pathID: Int32(index + 1), fingerID: Int32(index + 1), state: state, position: CGPoint(x: point.0, y: point.1)) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct MultitouchAndStreamTests {
    @Test func recognizesThreeFingerSwipeAndTwoFingerPinchWithHapticOnBegin() async throws {
        let double = TestMultitouchState()
        let events = Broadcast<InputEvent>()
        let recognizer = MultitouchRecognizer(client: double.makeClient(), policy: MultitouchPolicy(swipeThreshold: 0.05, pinchThreshold: 0.1), broadcast: events)
        var probe = GestureProbe(double, events: events)
        try recognizer.start()

        _ = await probe.send(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.40, 0.50), (0.50, 0.50), (0.60, 0.50)], state: .makeTouch), timestamp: .seconds(1.0)))
        let swipeBegin = await probe.send(MultitouchFrame(deviceID: 1, contacts: Array(makeTouches(positions: [(0.78, 0.50), (0.88, 0.50), (0.98, 0.50)]).reversed()), timestamp: .seconds(1.05)))
        let swipeEnd = await probe.send(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.50, 0.50)], state: .breakTouch), timestamp: .seconds(1.10)))

        expectNoDifference(swipeBegin?.kind, .swipe(direction: .right, fingerCount: 3))
        expectNoDifference(swipeBegin?.phase, .began)
        expectNoDifference(swipeEnd?.phase, .ended)
        expectNoDifference(double.state.withLock(\.hapticCount), 1)

        _ = await probe.send(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.45, 0.50), (0.55, 0.50)]), timestamp: .seconds(2.0)))
        let pinch = await probe.send(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.35, 0.50), (0.65, 0.50)]), timestamp: .seconds(2.05)))
        let pinched: (scale: Double, fingers: Int)? =
            switch pinch?.kind {
            case .pinch(let scale, let fingers): (scale, fingers)
            case .rotation, .swipe, nil: nil
            }
        expectNoDifference(pinched?.fingers, 2)
        #expect(try #require(pinched).scale > 2.5)
        withExtendedLifetime(recognizer) {}
    }

    @Test func keepsStartedDevicesWhenAnotherFailsAndReportsUnavailable() {
        let double = TestMultitouchState()
        double.state.withLock { current in
            current.devices = [10, 20]
            current.failOnDeviceID = 20
        }
        let recognizer = MultitouchRecognizer(client: double.makeClient())

        let refused = #expect(throws: WindowControlError.self) { try recognizer.start() }
        expectNoDifference(refused?.reason[case: \.windowServer], WindowServerError(.refused))
        expectNoDifference(double.state.withLock(\.started), [10])
        expectNoDifference(double.state.withLock(\.stopped), [])

        double.state.withLock { current in current.available = false }
        let unavailable = #expect(throws: WindowControlError.self) { try recognizer.start() }
        expectNoDifference(unavailable?.reason[case: \.trackpad]?.reason, .unavailable)
    }

    @Test func multitouchEmitsEndedOnFingerCountTransitionRejectsPalmsEnforcesTitlebarAndFiltersDockEvents() async throws {
        let double = TestMultitouchState()
        let events = Broadcast<InputEvent>()
        let policy = MultitouchPolicy(swipeThreshold: 0.05, maxContactMajorAxis: 18, edgeExclusionMargin: 0.04, activationRegion: .titlebar(height: 50))
        let recognizer = MultitouchRecognizer(client: double.makeClient(), policy: policy, broadcast: events)
        var probe = GestureProbe(double, events: events)
        try recognizer.start()

        _ = await probe.send(
            MultitouchFrame(
                deviceID: 1,
                contacts: [
                    MultitouchContact(pathID: 1, fingerID: 1, state: .touching, position: CGPoint(x: 0.4, y: 0.5), majorAxis: 5),
                    MultitouchContact(pathID: 2, fingerID: 2, state: .touching, position: CGPoint(x: 0.5, y: 0.5), majorAxis: 5),
                    MultitouchContact(pathID: 3, fingerID: 3, state: .touching, position: CGPoint(x: 0.6, y: 0.5), majorAxis: 5),
                    MultitouchContact(pathID: 4, fingerID: 4, state: .makeTouch, position: CGPoint(x: 0.01, y: 0.5), majorAxis: 5),
                    MultitouchContact(pathID: 5, fingerID: 5, state: .touching, position: CGPoint(x: 0.8, y: 0.5), majorAxis: 22)
                ], timestamp: .seconds(1.0), cursorDistanceFromWindowTop: 120))
        let started = await probe.send(
            MultitouchFrame(
                deviceID: 1,
                contacts: makeTouches(positions: [(0.5, 0.5), (0.6, 0.5), (0.7, 0.5)]) + [
                    MultitouchContact(pathID: 4, fingerID: 4, state: .touching, position: CGPoint(x: 0.3, y: 0.5), majorAxis: 5),
                    MultitouchContact(pathID: 5, fingerID: 5, state: .touching, position: CGPoint(x: 0.8, y: 0.5), majorAxis: 22)
                ], timestamp: .seconds(1.05), cursorDistanceFromWindowTop: 120))
        expectNoDifference(started?.phase, .began)

        let transition = await probe.send(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.45, 0.5), (0.55, 0.5)]), timestamp: .seconds(1.1), cursorDistanceFromWindowTop: 24))
        expectNoDifference(transition?.phase, .ended)
        expectNoDifference(transition?.kind, .swipe(direction: .right, fingerCount: 3))

        let lockedOut = await probe.send(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.55, 0.5), (0.65, 0.5)]), timestamp: .seconds(1.15), cursorDistanceFromWindowTop: 24))
        expectNoDifference(lockedOut, nil)

        _ = await probe.send(MultitouchFrame(deviceID: 1, contacts: [], timestamp: .seconds(1.2)))
        _ = await probe.send(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.35, 0.5), (0.45, 0.5)], state: .makeTouch), timestamp: .seconds(1.25), cursorDistanceFromWindowTop: 24))
        let resumed = await probe.send(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.45, 0.5), (0.55, 0.5)]), timestamp: .seconds(1.3)))
        expectNoDifference(resumed?.phase, .began)
        expectNoDifference(resumed?.kind, .swipe(direction: .right, fingerCount: 2))
        withExtendedLifetime(recognizer) {}
    }
}
