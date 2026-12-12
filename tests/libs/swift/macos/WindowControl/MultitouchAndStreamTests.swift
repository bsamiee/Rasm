internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Desktop
internal import Synchronization
internal import Testing
@testable internal import WindowControl
@testable internal import WindowServer

// --- [DOUBLES] -------------------------------------------------------------------------

private final class TestMultitouchState: Sendable {
    struct State: Sendable {
        var available = true
        var devices: [UInt64] = [1]
        var failOnDeviceID: UInt64?
        var started: [UInt64] = []
        var stopped: [UInt64] = []
        var hapticCount = 0
    }

    let state = Mutex(State())

    func makeClient() -> MultitouchClient {
        MultitouchClient(
            attachedDevices: { [self] _ in state.withLock { current in current.available ? current.devices.map { .init(id: $0) } : nil } },
            startDevice: { [self] attachment, _ throws(DomainError<DesktopInputReason>) -> @Sendable () -> Void in
                let deviceID = attachment.id
                try state.withLock { current throws(DomainError<DesktopInputReason>) in
                    switch current.failOnDeviceID {
                    case deviceID: throw DomainError<DesktopInputReason>(subject: "device \(deviceID)", reason: .windowServer(DomainError(subject: "MTDeviceStart(\(deviceID))", reason: .refused)))
                    case nil, .some: current.started.append(deviceID)
                    }
                }
                return { @Sendable [self] in state.withLock { current in current.stopped.append(deviceID) } }
            }, actuateHaptic: { [self] _, _ in state.withLock { current in current.hapticCount += 1 } })
    }
}

// --- [CONTACT_FIXTURES] ----------------------------------------------------------------

private func makeTouches(positions: [(Double, Double)], state: TouchContactState = .touching) -> [MultitouchContact] {
    positions.enumerated().map { index, point in MultitouchContact(pathID: Int32(index + 1), fingerID: Int32(index + 1), state: state, x: point.0, y: point.1) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite struct MultitouchAndStreamTests {
    @Test func recognizesThreeFingerSwipeAndTwoFingerPinchWithHapticOnBegin() throws {
        let double = TestMultitouchState()
        let recognizer = MultitouchRecognizer(client: double.makeClient(), policy: MultitouchPolicy(swipeThreshold: 0.05, pinchThreshold: 0.1))
        try recognizer.start()

        _ = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.40, 0.50), (0.50, 0.50), (0.60, 0.50)], state: .makeTouch), timestamp: .seconds(1.0)))
        let swipeBegin = recognizer.process(MultitouchFrame(deviceID: 1, contacts: Array(makeTouches(positions: [(0.78, 0.50), (0.88, 0.50), (0.98, 0.50)]).reversed()), timestamp: .seconds(1.05)))
        let swipeEnd = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.50, 0.50)], state: .breakTouch), timestamp: .seconds(1.10)))

        expectNoDifference(swipeBegin?.kind, .swipe(direction: .right, fingerCount: 3))
        expectNoDifference(swipeBegin?.phase, .began)
        expectNoDifference(swipeEnd?.phase, .ended)
        expectNoDifference(double.state.withLock(\.hapticCount), 1)

        _ = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.45, 0.50), (0.55, 0.50)]), timestamp: .seconds(2.0)))
        let pinch = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.35, 0.50), (0.65, 0.50)]), timestamp: .seconds(2.05)))
        let pinched: (scale: Double, fingers: Int)? =
            switch pinch?.kind {
            case .pinch(let scale, let fingers): (scale, fingers)
            case .rotation, .swipe, nil: nil
            }
        expectNoDifference(pinched?.fingers, 2)
        #expect(try #require(pinched).scale > 2.5)
    }

    @Test func keepsStartedDevicesWhenAnotherFailsAndReportsUnavailable() {
        let double = TestMultitouchState()
        double.state.withLock { current in
            current.devices = [10, 20]
            current.failOnDeviceID = 20
        }
        let recognizer = MultitouchRecognizer(client: double.makeClient())

        #expect(throws: DomainError<DesktopInputReason>(subject: "device 20", reason: .windowServer(DomainError(subject: "MTDeviceStart(20)", reason: .refused)))) { try recognizer.start() }
        expectNoDifference(double.state.withLock(\.started), [10])
        expectNoDifference(double.state.withLock(\.stopped), [])

        double.state.withLock { current in current.available = false }
        #expect(throws: DomainError<DesktopInputReason>(subject: "MultitouchSupport", reason: .multitouchUnavailable)) { try recognizer.start() }
    }

    @Test func multitouchEmitsEndedOnFingerCountTransitionRejectsPalmsEnforcesTitlebarAndFiltersDockEvents() throws {
        let double = TestMultitouchState()
        let policy = MultitouchPolicy(swipeThreshold: 0.05, maxContactMajorAxis: 18, edgeExclusionMargin: 0.04, activationRegion: .titlebar(height: 50))
        let recognizer = MultitouchRecognizer(client: double.makeClient(), policy: policy)
        try recognizer.start()

        _ = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: [
                    MultitouchContact(pathID: 1, fingerID: 1, state: .touching, x: 0.4, y: 0.5, majorAxis: 5),
                    MultitouchContact(pathID: 2, fingerID: 2, state: .touching, x: 0.5, y: 0.5, majorAxis: 5),
                    MultitouchContact(pathID: 3, fingerID: 3, state: .touching, x: 0.6, y: 0.5, majorAxis: 5),
                    MultitouchContact(pathID: 4, fingerID: 4, state: .makeTouch, x: 0.01, y: 0.5, majorAxis: 5),
                    MultitouchContact(pathID: 5, fingerID: 5, state: .touching, x: 0.8, y: 0.5, majorAxis: 22)
                ], timestamp: .seconds(1.0), cursorDistanceFromWindowTop: 120))
        let started = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: makeTouches(positions: [(0.5, 0.5), (0.6, 0.5), (0.7, 0.5)]) + [
                    MultitouchContact(pathID: 4, fingerID: 4, state: .touching, x: 0.3, y: 0.5, majorAxis: 5),
                    MultitouchContact(pathID: 5, fingerID: 5, state: .touching, x: 0.8, y: 0.5, majorAxis: 22)
                ], timestamp: .seconds(1.05), cursorDistanceFromWindowTop: 120))
        expectNoDifference(started?.phase, .began)

        let transition = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.45, 0.5), (0.55, 0.5)]), timestamp: .seconds(1.1), cursorDistanceFromWindowTop: 24))
        expectNoDifference(transition?.phase, .ended)
        expectNoDifference(transition?.kind, .swipe(direction: .right, fingerCount: 3))

        let lockedOut = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.55, 0.5), (0.65, 0.5)]), timestamp: .seconds(1.15), cursorDistanceFromWindowTop: 24))
        expectNoDifference(lockedOut, nil)

        _ = recognizer.process(MultitouchFrame(deviceID: 1, contacts: [], timestamp: .seconds(1.2)))
        _ = recognizer.process(
            MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.35, 0.5), (0.45, 0.5)], state: .makeTouch), timestamp: .seconds(1.25), cursorDistanceFromWindowTop: 24))
        let resumed = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.45, 0.5), (0.55, 0.5)]), timestamp: .seconds(1.3)))
        expectNoDifference(resumed?.phase, .began)
        expectNoDifference(resumed?.kind, .swipe(direction: .right, fingerCount: 2))
    }
}
