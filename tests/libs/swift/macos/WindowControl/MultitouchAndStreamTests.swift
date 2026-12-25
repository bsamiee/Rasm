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
    private func recognize(
        _ frames: [(contacts: [MultitouchContact], fromTop: Double?)], policy: MultitouchPolicy = MultitouchPolicy(swipeThreshold: 0.05), on double: TestMultitouchState = TestMultitouchState()
    ) async throws -> [TrackpadGestureEvent?] {
        let events = Broadcast<InputEvent>()
        let recognizer = MultitouchRecognizer(client: double.makeClient(), policy: policy, broadcast: events)
        var probe = GestureProbe(double, events: events)
        try recognizer.start()
        var recognized: [TrackpadGestureEvent?] = []
        await frames.enumerated().async.forEach { index, frame in recognized.append(await probe.send(frame.contacts, at: .milliseconds(1_000 + 50 * index), fromTop: frame.fromTop)) }
        withExtendedLifetime(recognizer) {}
        return recognized
    }

    private func fingers(_ x: Double..., state: MultitouchContact.State = .touching) -> [MultitouchContact] { makeTouches(positions: x.map { x in (x, 0.5) }, state: state) }

    @Test(
        arguments: [
            ([(0.4, 0.5), (0.5, 0.5), (0.6, 0.5)], [(0.5, 0.5), (0.6, 0.5), (0.7, 0.5)], .swipe(direction: .right, fingerCount: 3)),
            ([(0.4, 0.5), (0.5, 0.5)], [(0.4, 0.4), (0.5, 0.4)], .swipe(direction: .down, fingerCount: 2)),
            ([(0.4375, 0.5), (0.5625, 0.5)], [(0.375, 0.5), (0.625, 0.5)], .pinch(scale: 2, fingerCount: 2)),
            ([(0.375, 0.5), (0.625, 0.5)], [(0.5, 0.375), (0.5, 0.625)], .rotation(radians: .pi / 2, fingerCount: 2)), ([(0.4, 0.5), (0.5, 0.5)], [(0.41, 0.5), (0.51, 0.5)], nil)
        ] as [([(Double, Double)], [(Double, Double)], TrackpadGestureEvent.Kind?)]) func aGestureIsWhatTheFingersDidTogether(
            start: [(Double, Double)], end: [(Double, Double)], kind: TrackpadGestureEvent.Kind?
        ) async throws
    {
        let recognized = try await recognize([(makeTouches(positions: start), nil), (makeTouches(positions: end), nil)])
        expectNoDifference(recognized.last??.kind, kind)
    }

    @Test func theOrderInWhichFingersAreListedIsNoChangeOfThem() async throws {
        let recognized = try await recognize([(fingers(0.4, 0.6), nil), (fingers(0.5, 0.7).reversed(), nil)])
        expectNoDifference(recognized.last??.kind, .swipe(direction: .right, fingerCount: 2))
    }

    @Test(arguments: [(.alignment, 1), (nil, 0)] as [(MultitouchDevice.Haptic?, Int)]) func aGestureIsFeltOnceAsItBegins(haptic: MultitouchDevice.Haptic?, count: Int) async throws {
        let double = TestMultitouchState()
        _ = try await recognize([(fingers(0.3, 0.4), nil), (fingers(0.4, 0.5), nil), (fingers(0.5, 0.6), nil), ([], nil)], policy: MultitouchPolicy(swipeThreshold: 0.05, haptic: haptic), on: double)
        expectNoDifference(double.state.withLock(\.hapticCount), count)
    }

    @Test func aTrackpadThatRefusesLeavesTheOthersAtWorkAndIsTriedAgain() {
        let double = TestMultitouchState()
        double.state.withLock { current in (current.devices, current.failOnDeviceID) = ([10, 20], 20) }
        let recognizer = MultitouchRecognizer(client: double.makeClient())
        #expect(throws: WindowControlError.windowServer(.refused)) { try recognizer.start() }
        expectNoDifference(recognizer.activeDeviceCount, 1)
        double.state.withLock { current in current.failOnDeviceID = nil }
        #expect(throws: Never.self) { try recognizer.start() }
        expectNoDifference(double.state.withLock(\.started), [10, 20])
    }

    @Test func trackpadsStayAtWorkWhenTheirListCannotBeRead() throws {
        let double = TestMultitouchState()
        let recognizer = MultitouchRecognizer(client: double.makeClient())
        try recognizer.start()
        double.state.withLock { current in current.available = false }
        #expect(throws: WindowControlError.trackpad(.unavailable)) { try recognizer.start() }
        expectNoDifference(double.state.withLock(\.stopped), [])
        expectNoDifference(recognizer.activeDeviceCount, 1)
    }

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
