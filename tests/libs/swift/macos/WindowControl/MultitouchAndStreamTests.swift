internal import AsyncAlgorithms
internal import CoreGraphics
internal import CustomDump
internal import Errors
internal import Foundation
internal import KeyLayout
internal import Synchronization
internal import Testing
internal import WindowLayout

@testable internal import WindowControl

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
            isAvailable: { [self] in
                state.withLock { current in current.available }
            },
            deviceIDs: { [self] _ in
                state.withLock { current in current.devices }
            },
            startDevice: { [self] deviceID, _ throws(DomainError<DesktopInputReason>) -> @Sendable () -> Void in
                let shouldFail = state.withLock { current in current.failOnDeviceID == deviceID }
                if shouldFail {
                    throw DomainError<DesktopInputReason>(subject: "device \(deviceID)", reason: .deviceStartFailed(deviceID))
                }
                state.withLock { current in current.started.append(deviceID) }
                return { @Sendable [self] in
                    state.withLock { current in current.stopped.append(deviceID) }
                }
            },
            actuateHaptic: { [self] _ in
                state.withLock { current in current.hapticCount += 1 }
            },
        )
    }
}

// --- [CONTACT_FIXTURES] ----------------------------------------------------------------

private func makeTouches(positions: [(Double, Double)], state: TouchContactState = .touching) -> [TouchPoint] {
    positions.enumerated().map { index, point in
        TouchPoint(pathID: Int32(index + 1), fingerID: Int32(index + 1), state: state, x: point.0, y: point.1)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite
struct MultitouchAndStreamTests {
    @Test
    func recognizesThreeFingerSwipeAndTwoFingerPinchWithHapticOnBegin() throws {
        let double = TestMultitouchState()
        let recognizer = MultitouchRecognizer(
            client: double.makeClient(),
            policy: MultitouchPolicy(swipeThreshold: 0.05, pinchThreshold: 0.1, hapticOnRecognition: true),
        )
        try recognizer.start()

        _ = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: makeTouches(positions: [(0.40, 0.50), (0.50, 0.50), (0.60, 0.50)], state: .makeTouch),
                timestamp: 1.0,
            )
        )
        let swipeBegin = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: Array(makeTouches(positions: [(0.78, 0.50), (0.88, 0.50), (0.98, 0.50)]).reversed()),
                timestamp: 1.05,
            )
        )
        let swipeEnd = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.50, 0.50)], state: .breakTouch), timestamp: 1.10))

        expectNoDifference(swipeBegin.first?.kind, .swipe(direction: .right, fingerCount: 3))
        expectNoDifference(swipeBegin.first?.phase, .began)
        expectNoDifference(swipeEnd.first?.phase, .ended)
        expectNoDifference(double.state.withLock(\.hapticCount), 1)

        _ = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.45, 0.50), (0.55, 0.50)]), timestamp: 2.0))
        let pinch = recognizer.process(MultitouchFrame(deviceID: 1, contacts: makeTouches(positions: [(0.35, 0.50), (0.65, 0.50)]), timestamp: 2.05))
        guard case .pinch(let scale, let fingers) = pinch.first?.kind else {
            Issue.record("Expected pinch gesture")
            return
        }
        expectNoDifference(fingers, 2)
        #expect(scale > 2.5)
    }

    @Test
    func rollsBackStartedDevicesOnFailureAndReportsUnavailable() {
        let double = TestMultitouchState()
        double.state.withLock { current in
            current.devices = [10, 20]
            current.failOnDeviceID = 20
        }
        let recognizer = MultitouchRecognizer(client: double.makeClient())

        #expect(throws: DomainError<DesktopInputReason>(subject: "device 20", reason: .deviceStartFailed(20))) {
            try recognizer.start()
        }
        expectNoDifference(double.state.withLock(\.stopped), [10])

        double.state.withLock { current in current.available = false }
        #expect(throws: DomainError<DesktopInputReason>(subject: "MultitouchSupport", reason: .multitouchUnavailable)) {
            try recognizer.start()
        }
    }

    @Test
    func mergesInputEventStreamsDeterministically() async {
        let (s1, c1) = AsyncStream<InputEvent>.makeStream()
        let (s2, c2) = AsyncStream<InputEvent>.makeStream()
        let e1 = InputEvent.keyChord(SystemShortcut(keyCode: 123, modifiers: [.control]))
        let e2 = InputEvent.secureInputChanged(enabled: true)

        c1.yield(e1)
        c1.finish()
        c2.yield(e2)
        c2.finish()

        var merged: [InputEvent] = []
        for await event in merge(s1, s2) {
            merged.append(event)
        }
        expectNoDifference(Set(merged), Set([e1, e2]))
    }

    @Test
    func multitouchEmitsEndedOnFingerCountTransitionRejectsPalmsEnforcesTitlebarAndFiltersDockEvents() {
        let double = TestMultitouchState()
        let policy = MultitouchPolicy(
            swipeThreshold: 0.05,
            maxContactMajorAxis: 18,
            edgeExclusionMargin: 0.04,
            activationRegion: .titlebar,
            titlebarHeight: 50,
        )
        let recognizer = MultitouchRecognizer(client: double.makeClient(), policy: policy)

        _ = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: [
                    TouchPoint(pathID: 1, fingerID: 1, state: .touching, x: 0.4, y: 0.5, majorAxis: 5),
                    TouchPoint(pathID: 2, fingerID: 2, state: .touching, x: 0.5, y: 0.5, majorAxis: 5),
                    TouchPoint(pathID: 3, fingerID: 3, state: .touching, x: 0.6, y: 0.5, majorAxis: 5),
                    TouchPoint(pathID: 4, fingerID: 4, state: .makeTouch, x: 0.01, y: 0.5, majorAxis: 5),
                    TouchPoint(pathID: 5, fingerID: 5, state: .touching, x: 0.8, y: 0.5, majorAxis: 22),
                ],
                timestamp: 1.0,
                cursorDistanceFromWindowTop: 120,
            )
        )
        let started = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: makeTouches(positions: [(0.5, 0.5), (0.6, 0.5), (0.7, 0.5)]) + [
                    TouchPoint(pathID: 4, fingerID: 4, state: .touching, x: 0.3, y: 0.5, majorAxis: 5),
                    TouchPoint(pathID: 5, fingerID: 5, state: .touching, x: 0.8, y: 0.5, majorAxis: 22),
                ],
                timestamp: 1.05,
                cursorDistanceFromWindowTop: 120,
            )
        )
        expectNoDifference(started.first?.phase, .began)

        let transition = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: makeTouches(positions: [(0.45, 0.5), (0.55, 0.5)]),
                timestamp: 1.1,
                cursorDistanceFromWindowTop: 24,
            )
        )
        expectNoDifference(transition.first?.phase, .ended)
        expectNoDifference(transition.first?.kind, .swipe(direction: .right, fingerCount: 3))

        let lockedOut = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: makeTouches(positions: [(0.55, 0.5), (0.65, 0.5)]),
                timestamp: 1.15,
                cursorDistanceFromWindowTop: 24,
            )
        )
        #expect(lockedOut.isEmpty)

        _ = recognizer.process(MultitouchFrame(deviceID: 1, contacts: [], timestamp: 1.2))
        _ = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: makeTouches(positions: [(0.35, 0.5), (0.45, 0.5)], state: .makeTouch),
                timestamp: 1.25,
                cursorDistanceFromWindowTop: 24,
            )
        )
        let resumed = recognizer.process(
            MultitouchFrame(
                deviceID: 1,
                contacts: makeTouches(positions: [(0.45, 0.5), (0.55, 0.5)]),
                timestamp: 1.3,
            )
        )
        expectNoDifference(resumed.first?.phase, .began)
        expectNoDifference(resumed.first?.kind, .swipe(direction: .right, fingerCount: 2))

        var filter = SystemGestureFilter(holdDuration: .milliseconds(40))
        filter.recordAppGesture(at: .milliseconds(100))
        expectNoDifference(
            filter.shouldSuppressSystemEvent(rawType: SystemGestureFilter.gestureEventRawValue, subtype: 110, at: .milliseconds(120)),
            true,
        )
        expectNoDifference(
            filter.shouldSuppressSystemEvent(rawType: SystemGestureFilter.gestureEventRawValue, subtype: 110, at: .milliseconds(160)),
            false,
        )
    }

    @Test
    func hyperKeyRemapperAppliesAndRemovesOnlyConfiguredSourceUsage() {
        let recorded = Mutex<(sets: [(UInt64, UInt64)], removals: [UInt64])>(([], []))
        do {
            let remapper = HyperKeyRemapper(
                setMapping: { source, destination in
                    recorded.withLock { current in current.sets.append((source, destination)) }
                    return true
                },
                removeMapping: { source in
                    recorded.withLock { current in current.removals.append(source) }
                    return true
                },
                source: .capsLock,
                destination: .f18,
            )
            #expect(!remapper.isActive)
            #expect(remapper.enable())
            #expect(remapper.isActive)
        }
        let snapshot = recorded.withLock { $0 }
        expectNoDifference(snapshot.sets.count, 1)
        expectNoDifference(snapshot.sets.first?.0, HIDKeyUsage.capsLock.rawValue)
        expectNoDifference(snapshot.sets.first?.1, HIDKeyUsage.f18.rawValue)
        expectNoDifference(snapshot.removals, [HIDKeyUsage.capsLock.rawValue])
    }
}
