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
internal import Trackpad
internal import WindowServer

@testable internal import HIDDevices
@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TrackpadDouble: Sendable {
    struct Attached: Sendable {
        var devices: Result<[MultitouchDevice], TrackpadError> = .success([MultitouchDevice(id: 1)])
        var refused: Set<UInt64> = []
        var senders: [UInt64: UInt64] = [:]
        var receivers: [UInt64: @Sendable () -> @Sendable (MultitouchDevice.Frame?) -> Void] = [:]
        var frames: UInt64 = 0
    }

    let attached = Mutex(Attached())
    let events = Broadcast<InputEvent>()
    let (opened, closed, haptics) = (Recorded<UInt64>(), Recorded<UInt64>(), Recorded<MultitouchDevice.Haptic>())
    let senders = Recorded<[UInt64: GestureSender]>()
    let lookups: AsyncStream<Call<TrackpadGestureEvent.Origin, Bool>>
    private let confirm: @Sendable (TrackpadGestureEvent.Origin) async throws -> Bool

    init() { (lookups, confirm) = Call<TrackpadGestureEvent.Origin, Bool>.held() }

    func recognizer(_ policy: MultitouchPolicy = MultitouchPolicy(), at location: CGPoint = CGPoint(x: 200, y: 120)) -> MultitouchRecognizer {
        let client = MultitouchClient(
            attachedDevices: { [self] () throws(TrackpadError) in try attached.withLock(\.devices).get() },
            startDevice: { [self] device, makeReceiver throws(WindowControlError) in
                try WindowControlError.require(!attached.withLock(\.refused).contains(device.id), .windowServer(.refused))
                opened.append(device.id)
                let sender = attached.withLock { attached in
                    attached.receivers[device.id] = makeReceiver
                    return attached.senders[device.id]
                }
                return (sender, { [self] in closed.append(device.id) })
            }, actuateHaptic: { [self] haptic, _, _ in haptics.append(haptic) }, confirms: { [confirm] origin in (try? await confirm(origin)) == true }, uptime: { .zero }, pointer: { (location, []) })
        let window = DesktopFixtures.makeWindow(id: 1)
        let bindings: [GestureBinding] = [
            .swipe(direction: .right, fingerCount: 2), .swipe(direction: .right, fingerCount: 3), .swipe(direction: .down, fingerCount: 2), .pinchOut(fingerCount: 2),
            .rotateCounterclockwise(fingerCount: 2)
        ]
        let projection = TrackpadGestureEvent.Projection(
            bindings: Dictionary(uniqueKeysWithValues: bindings.map { binding in (binding, .execute(.place(.half(.right)))) }), focused: window, windows: [window.id: window],
            displays: [DesktopFixtures.primaryDisplay], surfaces: [1: ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10)])
        return MultitouchRecognizer(client: client, policy: policy, broadcast: events, projection: projection, sendersChanged: senders.append)
    }

    func touch(_ positions: [(Double, Double)], on device: UInt64 = 1) {
        let contacts = positions.enumerated().map { index, point in MultitouchContact(pathID: Int32(index + 1), fingerID: Int32(index + 1), state: .touching, position: CGPoint(x: point.0, y: point.1))
        }
        let (receiver, number) = attached.withLock { attached in
            attached.frames += 1
            return (attached.receivers[device], attached.frames)
        }
        receiver?()(MultitouchDevice.Frame(deviceID: device, contacts: contacts, timestamp: .milliseconds(50 * Int(number)), number: number))
    }

    func gestures(during work: () throws -> Void) async rethrows -> [TrackpadGestureEvent] {
        let stream = events.stream()
        try work()
        events.finish()
        return await Array(stream).compactMap { event in event[case: \.trackpadGesture] }
    }
}

private func fingers(_ x: Double...) -> [(Double, Double)] { x.map { x in (x, 0.5) } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MultitouchRecognizerTests {
    private let double = TrackpadDouble()

    // --- [GESTURES]

    @Test(
        arguments: [
            (fingers(0.4, 0.5, 0.6), fingers(0.5, 0.6, 0.7), .swipe(direction: .right, fingerCount: 3)), (fingers(0.4, 0.5), [(0.4, 0.4), (0.5, 0.4)], .swipe(direction: .down, fingerCount: 2)),
            (fingers(0.4375, 0.5625), fingers(0.375, 0.625), .pinch(scale: 2, fingerCount: 2)), (fingers(0.375, 0.625), [(0.5, 0.375), (0.5, 0.625)], .rotation(radians: .pi / 2, fingerCount: 2)),
            (fingers(0.4, 0.5), fingers(0.41, 0.51), nil), (fingers(0.5, 0.6), fingers(0.4, 0.5), nil)
        ] as [([(Double, Double)], [(Double, Double)], TrackpadGestureEvent.Kind?)]) func aGestureIsWhatTheFingersDidTogetherWhereItIsBound(
            start: [(Double, Double)], end: [(Double, Double)], kind: TrackpadGestureEvent.Kind?
        ) async throws
    {
        let recognizer = double.recognizer()
        let gestures = try await double.gestures {
            try recognizer.start()
            [start, end].forEach { positions in double.touch(positions) }
        }
        expectNoDifference(gestures.map(\.kind), [kind].compactMap(\.self))
        withExtendedLifetime(recognizer) {}
    }

    @Test(arguments: [.alignment, nil] as [MultitouchDevice.Haptic?]) func aGestureIsFeltOnceAsItBegins(haptic: MultitouchDevice.Haptic?) throws {
        var policy = MultitouchPolicy()
        policy.haptic = haptic
        let recognizer = double.recognizer(policy)
        try recognizer.start()
        [fingers(0.3, 0.4), fingers(0.4, 0.5), fingers(0.5, 0.6), []].forEach { positions in double.touch(positions) }
        expectNoDifference(double.haptics.elements, [haptic].compactMap(\.self))
        withExtendedLifetime(recognizer) {}
    }

    @Test(arguments: [(24.0, 2, true, true), (24.0, 2, false, false), (120.0, 2, nil, false), (120.0, 3, nil, true)] as [(Double, Int, Bool?, Bool)])
    func twoFingersBelongToTheAppUnlessTheyLandOnATitlebar(fromTop: Double, count: Int, isHit: Bool?, begins: Bool) async throws {
        var policy = MultitouchPolicy()
        policy.activationRegion = .titlebar(height: 50)
        let recognizer = double.recognizer(policy, at: CGPoint(x: 200, y: 100 + fromTop))
        let (start, end) = (Array(fingers(0.3, 0.4, 0.5).prefix(count)), Array(fingers(0.4, 0.5, 0.6).prefix(count)))
        try recognizer.start()
        double.touch(start)
        switch isHit {
        case let isHit?: try #require(await double.lookups.first { _ in true }).answer(isHit)
        case nil: ()
        }
        let tries = AsyncStream<Bool>(unfolding: {
            await Task.yield()
            return true
        })
        _ = await tries.prefix(begins ? .max : 1).first { _ in
            double.touch(end)
            return !double.haptics.elements.isEmpty
        }
        expectNoDifference(double.haptics.elements.count, begins ? 1 : 0)
        withExtendedLifetime(recognizer) {}
    }

    // --- [DEVICES]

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
            recognizer.devicesChanged(.removed(HIDDiscovery.Attachment(reference: .reportCollection(.init(vendorID: 1)), key: HIDDiscovery.Key(deviceID: 1, object: 0))))
            [fingers(0.3, 0.4), fingers(0.4, 0.5)].forEach { positions in double.touch(positions) }
            try recognizer.start()
        }
        expectNoDifference(gestures.map(\.transition), [.began, .cancelled(.deviceRemoved)])
        expectNoDifference([double.opened.elements, double.closed.elements], [[1, 1], [1]])
        withExtendedLifetime(recognizer) {}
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
        withExtendedLifetime(recognizer) {}
    }

    // --- [POLICY]

    @Test func aPolicyKeepsItsThresholdsAndPinchRingsWithinTheirLimits() {
        var policy = MultitouchPolicy()
        policy.maximumPinchRing = .max
        (policy.recognition.swipeThreshold, policy.recognition.axisLockThreshold, policy.recognition.pinchThreshold, policy.recognition.rotationThresholdRadians) = (0, 0, 0, 0)
        (policy.recognition.maxContactMajorAxis, policy.recognition.edgeExclusionMargin, policy.recognition.requiredStabilityFrames) = (0, 1, 0)
        policy.clamp()
        let held = policy.recognition
        expectNoDifference(
            [held.swipeThreshold, held.axisLockThreshold, held.pinchThreshold, held.rotationThresholdRadians, held.maxContactMajorAxis, held.edgeExclusionMargin], [0.005, 0.005, 0.01, 0.02, 1, 0.25])
        expectNoDifference(held.requiredStabilityFrames, 1)
        let rings = [Double.greatestFiniteMagnitude, -.greatestFiniteMagnitude, .nan, 1.005].map { scale in TrackpadGestureEvent.Kind.pinch(scale: scale, fingerCount: 2).pinchRing(using: policy) }
        expectNoDifference(rings, [Int.max / 4, -(Int.max / 4), 0, 0])
    }
}
