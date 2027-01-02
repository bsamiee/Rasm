internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import HIDDevices
@testable internal import Trackpad
@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TrackpadDouble: Sendable {
    struct Attached: Sendable {
        var devices: Result<[MultitouchDevice], TrackpadError> = .success([MultitouchDevice(id: 1)])
        var refused: Set<UInt64> = []
        var senders: [UInt64: UInt64] = [:]
        var receivers: [UInt64: @Sendable (Duration) -> @Sendable (MultitouchDevice.Frame?) -> Void] = [:]
        var frames: UInt64 = 0
    }

    let attached = Mutex(Attached())
    let events = Broadcast<InputEvent>()
    let (opened, closed, haptics) = (Recorded<UInt64>(), Recorded<UInt64>(), Recorded<MultitouchDevice.Haptic>())
    let senders = Recorded<[UInt64: GestureSender]>()
    let lookups = Recorded<@Sendable (Bool) -> Void>()
    let feedback = Recorded<@Sendable () -> Bool>()

    func recognizer(
        _ policy: MultitouchPolicy = MultitouchPolicy(), frames: Broadcast<MultitouchDevice.Frame>? = nil, at location: CGPoint = CGPoint(x: 200, y: 120), hit: Bool? = nil,
        duringStart: @escaping @Sendable () -> Void = {}
    ) -> MultitouchRecognizer {
        let client = MultitouchClient(
            attachedDevices: { [self] () throws(TrackpadError) in try attached.withLock(\.devices).get() },
            startDevice: { [self] device, makeReceiver throws(WindowControlError) in
                let sender = attached.withLock { attached in
                    attached.receivers[device.id] = makeReceiver
                    return attached.senders[device.id]
                }
                duringStart()
                try WindowControlError.require(!attached.withLock(\.refused).contains(device.id), .windowServer(.refused))
                opened.append(device.id)
                return (sender, { [self] in closed.append(device.id) })
            },
            actuateHaptic: { [self] haptic, _, current in
                haptics.append(haptic)
                feedback.append(current)
            },
            lookup: { [lookups] _, answer in
                lookups.append(answer)
                return hit.map { result in Task.immediate { answer(result) } }
            }, uptime: { .zero }, pointer: { (location, []) })
        let window = WindowSnapshot(1)
        let bindings: [GestureBinding] = [
            GestureBinding(.right, fingerCount: 2), GestureBinding(.right, fingerCount: 3), GestureBinding(.down, fingerCount: 2), GestureBinding(.outward, fingerCount: 2),
            GestureBinding(.counterclockwise, fingerCount: 2)
        ]
        let projection = TrackpadGestureEvent.Projection(
            bindings: Dictionary(uniqueKeysWithValues: bindings.map { binding in (binding, .execute(.place(.half(.right)))) }), focused: window, windows: [window.id: window],
            displays: [primaryDisplay], surfaces: [1: primarySurface])
        return MultitouchRecognizer(client: client, policy: policy, broadcast: events, projection: projection, frames: frames, sendersChanged: senders.append)
    }

    func pendingFrame(_ positions: [(Double, Double)], on device: UInt64 = 1) -> @Sendable () -> Void {
        let contacts = positions.enumerated().map { index, point in MultitouchContact(pathID: Int32(index + 1), fingerID: Int32(index + 1), state: .touching, position: CGPoint(x: point.0, y: point.1))
        }
        var number: UInt64 = 0
        let receiver = attached.withLock { attached in
            attached.frames += 1
            number = attached.frames
            return attached.receivers[device]
        }
        let accept = receiver?(.zero)
        let frame = MultitouchDevice.Frame(deviceID: device, contacts: contacts, timestamp: .milliseconds(50 * Int(number)), number: number)
        return { accept?(frame) }
    }

    func touch(_ positions: [(Double, Double)], on device: UInt64 = 1) { pendingFrame(positions, on: device)() }

    func gestures(during work: () throws -> Void) async rethrows -> [TrackpadGestureEvent] { try await events.delivered(during: work).compactMap { event in event[case: \.trackpadGesture] } }
}

private func fingers(_ x: Double...) -> [(Double, Double)] { x.map { x in (x, 0.5) } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MultitouchRecognizerTests {
    private let double = TrackpadDouble()

    // --- [GESTURES]

    @Test(
        arguments: [
            (fingers(0.4, 0.5, 0.6), fingers(0.5, 0.6, 0.7), GestureBinding(.right, fingerCount: 3)), (fingers(0.4, 0.5), [(0.4, 0.4), (0.5, 0.4)], GestureBinding(.down, fingerCount: 2)),
            (fingers(0.4375, 0.5625), fingers(0.375, 0.625), GestureBinding(.outward, fingerCount: 2)),
            (fingers(0.375, 0.625), [(0.5, 0.375), (0.5, 0.625)], GestureBinding(.counterclockwise, fingerCount: 2)), (fingers(0.4, 0.5), fingers(0.41, 0.51), nil),
            (fingers(0.5, 0.6), fingers(0.4, 0.5), nil)
        ] as [([(Double, Double)], [(Double, Double)], GestureBinding?)]) func aGestureIsWhatTheFingersDidTogetherWhereItIsBound(
            start: [(Double, Double)], end: [(Double, Double)], binding: GestureBinding?
        ) async throws
    {
        let recognizer = double.recognizer()
        let gestures = try await double.gestures {
            try recognizer.start()
            [start, end].forEach { positions in double.touch(positions) }
        }
        expectNoDifference(gestures.map(\.recognized.direction), [binding?.direction].compactMap(\.self))
        expectNoDifference(gestures.map(\.recognized.fingerCount), [binding?.fingerCount].compactMap(\.self))
        extendLifetime(recognizer)
    }

    @Test(arguments: [.alignment, nil] as [MultitouchDevice.Haptic?]) func aGestureIsFeltOnceAsItBegins(haptic: MultitouchDevice.Haptic?) throws {
        var policy = MultitouchPolicy()
        policy.haptic = haptic
        let recognizer = double.recognizer(policy)
        try recognizer.start()
        [fingers(0.3, 0.4), fingers(0.4, 0.5), fingers(0.5, 0.6)].forEach { positions in double.touch(positions) }
        expectNoDifference(double.feedback.elements.map { $0() }, haptic == nil ? [] : [true])
        double.touch([])
        expectNoDifference(double.feedback.elements.map { $0() }, haptic == nil ? [] : [false])
        expectNoDifference(double.haptics.elements, [haptic].compactMap(\.self))
        extendLifetime(recognizer)
    }

    @Test(arguments: [(24.0, 2, true, true), (24.0, 2, false, false), (120.0, 2, nil, false), (120.0, 3, nil, true)] as [(Double, Int, Bool?, Bool)])
    func twoFingersBelongToTheAppUnlessTheyLandOnATitlebar(fromTop: Double, count: Int, isHit: Bool?, begins: Bool) throws {
        var policy = MultitouchPolicy()
        policy.activationRegions[2] = .titlebar(height: 50)
        let recognizer = double.recognizer(policy, at: CGPoint(x: 200, y: 100 + fromTop), hit: isHit)
        let (start, end) = (Array(fingers(0.3, 0.4, 0.5).prefix(count)), Array(fingers(0.4, 0.5, 0.6).prefix(count)))
        try recognizer.start()
        double.touch(start)
        double.touch(end)
        expectNoDifference(double.lookups.elements.count, isHit == nil ? 0 : 1)
        expectNoDifference(double.haptics.elements, begins ? [.alignment] : [])
        extendLifetime(recognizer)
    }

    @Test func aLateTitlebarAnswerCannotAdmitTheNextInitialContact() throws {
        var policy = MultitouchPolicy()
        policy.activationRegions[2] = .titlebar()
        let recognizer = double.recognizer(policy)
        try recognizer.start()
        double.touch(fingers(0.3, 0.4))
        let previous = try #require(double.lookups.elements.first)
        double.touch([])
        double.touch(fingers(0.3, 0.4))
        previous(true)
        double.touch(fingers(0.4, 0.5))
        expectNoDifference(double.haptics.elements, [])
        let current = try #require(double.lookups.elements.last)
        current(true)
        double.touch(fingers(0.5, 0.6))
        expectNoDifference(double.lookups.elements.count, 2)
        expectNoDifference(double.haptics.elements, [.alignment])
        extendLifetime(recognizer)
    }

    @Test func movementCapturedBeforeAnInterruptionCannotStartAGestureAfterIt() async throws {
        let recognizer = double.recognizer()
        let gestures = try await double.gestures {
            try recognizer.start()
            double.touch(fingers(0.3, 0.4))
            let move = double.pendingFrame(fingers(0.4, 0.5))
            recognizer.interrupt()
            move()
            double.touch([])
            double.touch(fingers(0.3, 0.4))
            double.touch(fingers(0.4, 0.5))
            double.touch([])
        }
        expectNoDifference(gestures.map(\.transition), [.began, .ended(.lifted)])
        expectNoDifference(gestures.map(\.timestamp), [.milliseconds(250), .milliseconds(300)])
        expectNoDifference(double.haptics.elements, [.alignment])
        extendLifetime(recognizer)
    }

    // --- [DEVICES]

    @Test(arguments: [true, false]) func inlineFramesWaitForTheOpeningToSucceed(refused: Bool) async throws {
        double.attached.withLock { $0.refused = refused ? [1] : [] }
        let recognizer = double.recognizer { [double] in
            double.touch(fingers(0.3, 0.4))
            double.touch(fingers(0.4, 0.5))
            double.touch([])
            expectNoDifference(double.haptics.elements, [])
        }
        let gestures = await double.gestures {
            let error = WindowControlError.failure { () throws(WindowControlError) in try recognizer.start() }
            expectNoDifference(error, refused ? .windowServer(.refused) : nil)
        }
        expectNoDifference(gestures.map(\.transition), refused ? [] : [.began, .ended(.lifted)])
        expectNoDifference(double.haptics.elements, refused ? [] : [.alignment])
        extendLifetime(recognizer)
    }

    @Test func aTrackpadThatRefusesLeavesTheOthersAtWorkAndIsTriedAgain() {
        double.attached.withLock { attached in (attached.devices, attached.refused) = (.success([10, 20].map { id in MultitouchDevice(id: id) }), [20]) }
        let recognizer = double.recognizer()
        #expect(throws: WindowControlError.windowServer(.refused)) { try recognizer.start() }
        expectNoDifference(recognizer.activeDeviceCount, 1)
        double.attached.withLock { attached in attached.refused = [] }
        #expect(throws: Never.self) { try recognizer.start() }
        expectNoDifference(double.opened.elements, [10, 20])
    }

    @Test func trackpadsStayAtWorkWhenTheirListCannotBeRead() throws {
        let recognizer = double.recognizer()
        try recognizer.start()
        double.attached.withLock { attached in attached.devices = .failure(.unavailable) }
        #expect(throws: WindowControlError.trackpad(.unavailable)) { try recognizer.start() }
        expectNoDifference([recognizer.activeDeviceCount, double.closed.elements.count], [1, 0])
    }

    @Test func aRemovedTrackpadEndsItsGestureOnceAndIsOpenedAfreshWhenItReturns() async throws {
        let recognizer = double.recognizer()
        let gestures = try await double.gestures {
            try recognizer.start()
            [fingers(0.3, 0.4), fingers(0.4, 0.5)].forEach { positions in double.touch(positions) }
            let key = HIDDiscovery.Key(deviceID: 1, isCollection: true, object: 0)
            let device = HIDDiscovery.Attachment(reference: .reportCollection(.init(vendorID: 1)), isProtected: false, key: key)
            recognizer.devicesChanged(.removed(device))
            [fingers(0.3, 0.4), fingers(0.4, 0.5)].forEach { positions in double.touch(positions) }
            try recognizer.start()
        }
        expectNoDifference(gestures.map(\.transition), [.began, .cancelled(.deviceRemoved)])
        expectNoDifference([double.opened.elements, double.closed.elements], [[1, 1], [1]])
        extendLifetime(recognizer)
    }

    // --- [SENDERS]

    @Test func aSenderTwoTrackpadsShareIsClaimedForNeitherUntilOneLeaves() async throws {
        let devices = [MultitouchDevice(id: 1, senderID: 42), MultitouchDevice(id: 2, senderID: 41)]
        double.attached.withLock { attached in (attached.devices, attached.senders) = (.success(devices), [1: 42, 2: 42]) }
        let recognizer = double.recognizer()
        let swipe = { [double] (device: UInt64) in [fingers(0.3, 0.4), fingers(0.4, 0.5), []].forEach { positions in double.touch(positions, on: device) } }
        let gestures = try await double.gestures {
            try recognizer.start()
            [1, 2].forEach(swipe)
            double.attached.withLock { attached in attached.devices = .success([devices[0]]) }
            try recognizer.start()
            swipe(1)
        }
        expectNoDifference(gestures.filter { gesture in gesture.phase == .began }.map { gesture in [gesture.deviceID, gesture.session.sender?.id] }, [[1, nil], [2, nil], [1, 42]])
        expectNoDifference(double.senders.elements.map { senders in Array(senders.keys) }, [[42]])
        extendLifetime(recognizer)
    }

    // --- [POLICY]

    @Test func aRightEdgeBindingDoesNotClaimTheTopOfTheWindow() async throws {
        let policy = MultitouchPolicy(activationRegions: [2: .edge(.right, extent: 25)])
        let recognizer = double.recognizer(policy, at: CGPoint(x: 200, y: 110), hit: true)
        let gestures = try await double.gestures {
            try recognizer.start()
            double.touch(fingers(0.3, 0.4))
            double.touch(fingers(0.4, 0.5))
        }
        #expect(gestures.isEmpty)
        #expect(double.lookups.elements.isEmpty)
        extendLifetime(recognizer)
    }

    @Test func unboundContactsResumeAfterSleepAndClearOnDetach() async throws {
        let frames = Broadcast<MultitouchDevice.Frame>()
        let reports = frames.stream()
        let recognizer = double.recognizer(MultitouchPolicy(devices: .ids([])), frames: frames)
        try recognizer.start()
        double.touch(fingers(0.01, 0.5))
        recognizer.update(.init(), availability: .offline, at: .zero)
        double.touch(fingers(0.3, 0.4))
        recognizer.update(.init(), availability: .contacts, at: .zero)
        double.touch(fingers(0.2, 0.6))
        double.attached.withLock { $0.devices = .success([]) }
        try recognizer.start()
        await recognizer.finish()
        frames.finish()
        let received = await Array(reports)
        expectNoDifference(received.map(\.deviceID), [1, 1, 1, 1])
        expectNoDifference(received.map { $0.contacts.map(\.pathID) }, [[1, 2], [], [1, 2], []])
        expectNoDifference(received.map(\.timestamp), [.zero, .zero, .zero, .zero])
    }

    @Test func onlySelectedTrackpadsOpen() throws {
        double.attached.withLock { $0.devices = .success([MultitouchDevice(id: 1), MultitouchDevice(id: 2)]) }
        let recognizer = double.recognizer(MultitouchPolicy(devices: .ids([2])))
        try recognizer.start()
        expectNoDifference(double.opened.elements, [2])
    }

    @Test func aPolicyUsesTheRecognizersThresholds() {
        var policy = MultitouchPolicy()
        (policy.recognition.swipeThreshold, policy.recognition.axisLockThreshold, policy.recognition.pinchThreshold, policy.recognition.rotationThresholdRadians) = (0, 0, 0, 0)
        (policy.recognition.maxContactMajorAxis, policy.recognition.edgeMargins, policy.recognition.requiredStabilityFrames) = (0, .init(left: 1, bottom: -1), 0)
        let expected = policy.recognition.normalized
        policy.clamp()
        expectNoDifference(policy.recognition, expected)
    }

    @Test func pinchStepsSaturateWithoutRoundingPastTheLimit() {
        var policy = MultitouchPolicy(maximumPinchSteps: .max)
        policy.clamp()
        let steps = [Double.greatestFiniteMagnitude, -.greatestFiniteMagnitude, .nan, 1.005].map { scale in
            let event = TouchRecognizer.Event(
                deviceID: 1, number: 1, startedAt: .zero, timestamp: .zero, fingerCount: 2, gesture: .pinch, transition: .changed, centroid: .zero, translation: .zero, axis: .horizontal, scale: scale,
                rotation: nil, velocity: nil)
            return policy.pinchStep(of: event)
        }
        expectNoDifference(steps, [Int.max / 4, -(Int.max / 4), 0, 0])
    }
}
