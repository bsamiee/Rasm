internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Pointer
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
        var streams: [UInt64: @Sendable (MultitouchDevice.Frame) -> Void] = [:]
        var distance: Double?
    }

    let state = Mutex(State())

    func makeClient() -> MultitouchClient {
        MultitouchClient(
            attachedDevices: { [self] () throws(TrackpadError) in
                try state.withLock { current throws(TrackpadError) in
                    switch current.available {
                    case true: current.devices.map { id in MultitouchDevice(id: id) }
                    case false: throw TrackpadError.unavailable
                    }
                }
            },
            startDevice: { [self] attachment, deliver throws(WindowControlError) -> @Sendable () -> Void in
                let deviceID = attachment.id
                try state.withLock { current throws(WindowControlError) in
                    switch current.failOnDeviceID {
                    case deviceID: throw WindowControlError.windowServer(WindowServerError.refused)
                    case nil, .some:
                        current.started.append(deviceID)
                        current.streams[deviceID] = deliver
                    }
                }
                return { @Sendable [self] in state.withLock { current in current.stopped.append(deviceID) } }
            }, actuateHaptic: { [self] _, _ in state.withLock { current in current.hapticCount += 1 } }, windowDistanceAtCursor: { [self] in state.withLock(\.distance) })
    }

    func deliver(_ frame: MultitouchDevice.Frame, fromTop distance: Double?) {
        let stream = state.withLock { current in
            current.distance = distance
            return current.streams[frame.deviceID]
        }
        stream?(frame)
    }
}

private struct GestureProbe {
    private let double: TestMultitouchState
    private let events: Broadcast<InputEvent>
    private var received: AsyncStream<InputEvent>.Iterator
    private var sent: UInt64 = 0

    init(_ double: TestMultitouchState, events: Broadcast<InputEvent>) {
        self.double = double
        self.events = events
        received = events.stream().makeAsyncIterator()
    }

    mutating func send(_ contacts: [MultitouchContact], at timestamp: Duration, fromTop distance: Double? = nil) async -> TrackpadGestureEvent? {
        sent += 1
        double.deliver(MultitouchDevice.Frame(deviceID: 1, contacts: contacts, timestamp: timestamp, number: sent), fromTop: distance)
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

        _ = await probe.send(makeTouches(positions: [(0.40, 0.50), (0.50, 0.50), (0.60, 0.50)], state: .makeTouch), at: .seconds(1.0))
        let swipeBegin = await probe.send(Array(makeTouches(positions: [(0.78, 0.50), (0.88, 0.50), (0.98, 0.50)]).reversed()), at: .seconds(1.05))
        let swipeEnd = await probe.send(makeTouches(positions: [(0.50, 0.50)], state: .breakTouch), at: .seconds(1.10))

        expectNoDifference(swipeBegin?.kind, .swipe(direction: .right, fingerCount: 3))
        expectNoDifference(swipeBegin?.phase, .began)
        expectNoDifference(swipeEnd?.phase, .ended)
        expectNoDifference(double.state.withLock(\.hapticCount), 1)

        _ = await probe.send(makeTouches(positions: [(0.45, 0.50), (0.55, 0.50)]), at: .seconds(2.0))
        let pinch = await probe.send(makeTouches(positions: [(0.35, 0.50), (0.65, 0.50)]), at: .seconds(2.05))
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
        expectNoDifference(refused?[case: \.windowServer], WindowServerError.refused)
        expectNoDifference(double.state.withLock(\.started), [10])
        expectNoDifference(double.state.withLock(\.stopped), [])

        double.state.withLock { current in current.available = false }
        let unavailable = #expect(throws: WindowControlError.self) { try recognizer.start() }
        expectNoDifference(unavailable?[case: \.trackpad], .unavailable)
    }

    private func recognize(_ frames: [(contacts: [MultitouchContact], fromTop: Double?)], policy: MultitouchPolicy = MultitouchPolicy(swipeThreshold: 0.05)) async throws -> [TrackpadGestureEvent?] {
        let double = TestMultitouchState()
        let events = Broadcast<InputEvent>()
        let recognizer = MultitouchRecognizer(client: double.makeClient(), policy: policy, broadcast: events)
        var probe = GestureProbe(double, events: events)
        try recognizer.start()
        var recognized: [TrackpadGestureEvent?] = []
        await frames.enumerated().async.forEach { index, frame in
            recognized.append(await probe.send(frame.contacts, at: .milliseconds(1_000 + 50 * index), fromTop: frame.fromTop))
        }
        withExtendedLifetime(recognizer) {}
        return recognized
    }

    private func fingers(_ x: Double..., state: MultitouchContact.State = .touching) -> [MultitouchContact] { makeTouches(positions: x.map { x in (x, 0.5) }, state: state) }

    @Test func aFingerLiftedEndsTheGestureAndTheRestStartNoneUntilAllAreUp() async throws {
        let recognized = try await recognize([
            (fingers(0.4, 0.5, 0.6), nil), (fingers(0.5, 0.6, 0.7), nil), (fingers(0.5, 0.6), nil), (fingers(0.6, 0.7), nil), (fingers(0.8, 0.9), nil), ([], nil), (fingers(0.4, 0.5), nil),
            (fingers(0.5, 0.6), nil)
        ])
        expectNoDifference(recognized.map { event in event?.phase }, [nil, .began, .ended, nil, nil, nil, nil, .began])
        expectNoDifference(recognized[2]?.kind, .swipe(direction: .right, fingerCount: 3))
        expectNoDifference(recognized[7]?.kind, .swipe(direction: .right, fingerCount: 2))
    }

    @Test(arguments: [
        MultitouchContact(pathID: 9, fingerID: 9, state: .touching, position: CGPoint(x: 0.8, y: 0.5), majorAxis: 22),
        MultitouchContact(pathID: 9, fingerID: 9, state: .makeTouch, position: CGPoint(x: 0.01, y: 0.5), majorAxis: 5)
    ]) func aPalmOrATouchAtTheEdgeIsNoFinger(stray: MultitouchContact) async throws {
        let recognized = try await recognize([(fingers(0.4, 0.5, 0.6) + [stray], nil), (fingers(0.5, 0.6, 0.7) + [stray], nil)])
        expectNoDifference(recognized.last??.kind, .swipe(direction: .right, fingerCount: 3))
    }

    @Test(arguments: [(24.0, 2, true), (120.0, 2, false), (120.0, 3, true)]) func twoFingersOutsideATitlebarBelongToTheApp(fromTop: Double, count: Int, isRecognized: Bool) async throws {
        let start = (0..<count).map { index in (0.3 + 0.1 * Double(index), 0.5) }
        let end = start.map { x, y in (x + 0.1, y) }
        let recognized = try await recognize(
            [(makeTouches(positions: start), fromTop), (makeTouches(positions: end), fromTop)], policy: MultitouchPolicy(swipeThreshold: 0.05, activationRegion: .titlebar(height: 50)))
        expectNoDifference(recognized.last??.phase, isRecognized ? .began : nil)
    }
}
