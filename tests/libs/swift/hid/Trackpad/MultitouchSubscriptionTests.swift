internal import Concurrency
internal import CustomDump
internal import Dispatch
internal import IOKit
internal import MacOSSPI
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Trackpad

// --- [FIXTURES] ------------------------------------------------------------------------

private let closings: [(id: UInt64, refusals: [MultitouchDevice.Stream.Step: Int], retried: [String])] = [
    (901, [:], ["stop", "unregister"]), (902, [.stop: 1], ["stop", "stop", "unregister"]), (903, [.unregister: 1], ["stop", "unregister", "unregister"])
]

private let malformed: [(count: Int32, timestamp: Double)] = [(-1, 0), (1, 0), (0, -0.1), (0, .nan), (0, .infinity), (0, 0x1p63)]

private final class Native: Sendable {
    let log = Recorded<String>()
    let received = Recorded<UInt64?>()
    let deliveries = Recorded<MultitouchDevice.Delivery>()
    private let refusals: Mutex<[MultitouchDevice.Stream.Step: Int]>
    private let queue = DispatchQueue(label: "trackpad.tests.close")

    init(refusing refusals: [MultitouchDevice.Stream.Step: Int] = [:]) { self.refusals = Mutex(refusals) }

    func subscribe(
        _ device: MultitouchDevice, starting status: Int32 = KERN_SUCCESS, receive: (@Sendable (MultitouchDevice.Frame?) -> Void)? = nil
    ) throws(TrackpadError) -> MultitouchDevice.Subscription {
        let record: @Sendable (MultitouchDevice.Frame?) -> Void = { [received] frame in received.append(frame?.number) }
        return try device.subscribe(
            makeReceiver: { receive ?? record },
            opening: { delivery in
                deliveries.append(delivery)
                return MultitouchDevice.Stream(
                    delivery: delivery, senderID: 42,
                    start: { [log] in
                        log.append("start")
                        delivery.receive { id in frame(1, of: id) }
                        return status
                    },
                    perform: { [self] step in
                        log.append("\(step)")
                        return refusals.withLock { refusals in
                            let left = refusals[step, default: 0]
                            refusals[step] = left - 1
                            return left <= 0
                        }
                    }, queue: queue)
            })
    }

    func settle() { (0..<2).forEach { _ in queue.sync {} } }
}

private func frame(_ number: UInt64, of device: MultitouchDevice.ID) -> MultitouchDevice.Frame {
    MultitouchDevice.Frame(deviceID: device, contacts: [], timestamp: .milliseconds(Int(number)), number: number)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MultitouchSubscriptionTests {

    // --- [FRAMES]

    @Test func aFrameOwnsEveryContactOfItsBorrowedBuffer() throws {
        var touches = (0..<17).map { index -> mt_touch in
            var touch = mt_touch()
            (touch.path_index, touch.finger_id, touch.state, touch.z_total, touch.force) = (Int32(index + 1), Int32(index + 40), index == 0 ? -1 : 4, 9, Float(index))
            return touch
        }
        let copied = touches.withUnsafeBufferPointer { buffer in unsafe MultitouchDevice.Frame(of: 9, touches: buffer.baseAddress, count: 17, timestamp: 1.5, number: 42) }
        touches[0].path_index = 999
        let frame = try #require(copied)
        expectNoDifference(frame.contacts.map(\.identity), (Int32(0)..<17).map { index in MultitouchContact.Identity(pathID: index + 1, fingerID: index + 40) })
        expectNoDifference(frame.contacts.map(\.forceGrams), (0..<17).map { index in Double(index) })
        expectNoDifference([frame.contacts[0].zTotal, frame.contacts[0].absolutePosition.map { point in Double(point.x) }], [9, 0])
        expectNoDifference(frame.contacts[0].state, .init(rawValue: .max))
        expectNoDifference([frame.contacts[0].state.isTouching, frame.contacts[1].state.isTouching], [false, true])
        expectNoDifference(frame.timestamp, .milliseconds(1_500))
        expectNoDifference(frame.number, 42)
    }

    @Test(arguments: malformed) func aCallbackOutsideItsLimitsIsNoFrame(count: Int32, timestamp: Double) {
        #expect(unsafe MultitouchDevice.Frame(of: 9, touches: nil, count: count, timestamp: timestamp, number: 1) == nil)
    }

    @Test(arguments: [0, Double(Int64.max).nextDown]) func anEmptyFrameNeedsNoStorage(timestamp: Double) {
        #expect(unsafe MultitouchDevice.Frame(of: 9, touches: nil, count: 0, timestamp: timestamp, number: 1)?.contacts == [])
    }

    // --- [OWNERSHIP]

    @Test(arguments: closings) func aFailedStartDeliversNothingAndResumesItsCloseWhereItStopped(id: UInt64, refusals: [MultitouchDevice.Stream.Step: Int], retried: [String]) throws {
        let (device, native) = (MultitouchDevice(id: id), Native(refusing: refusals))
        #expect(throws: TrackpadError.startFailed(-7)) { try native.subscribe(device, starting: -7) }
        native.settle()
        expectNoDifference(native.received.elements, [])
        let subscription = try native.subscribe(device)
        expectNoDifference(native.received.elements, [1])
        expectNoDifference(native.log.elements, ["start"] + retried + ["start"])
        #expect(throws: TrackpadError.alreadyStreaming) { try native.subscribe(device) }
        extendLifetime(subscription)
    }

    @Test func aRefusedRegistrationLeavesItsDeviceFree() throws {
        let (device, native) = (MultitouchDevice(id: 904), Native())
        #expect(throws: TrackpadError.registrationFailed) {
            try device.subscribe(makeReceiver: { { _ in Issue.record("A refused registration delivered input") } }, opening: { _ throws(TrackpadError) in throw .registrationFailed })
        }
        try native.subscribe(device).cancel()
        native.settle()
        expectNoDifference(native.log.elements, ["start", "stop", "unregister"])
    }

    @Test func aDeliveryUnderWayHoldsItsDeviceUntilItReturns() async throws {
        let (device, native) = (MultitouchDevice(id: 905), Native())
        let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let old = try native.subscribe(device) { [received = native.received] sample in
            received.append(sample?.number)
            switch sample?.number {
            case 2:
                entered.resolve()
                _ = release.wait()
            default: ()
            }
        }
        let delivery = try #require(native.deliveries.elements.first)
        let returned = Deferred<Void, Never>()
        DispatchQueue.global().async {
            delivery.receive { id in frame(2, of: id) }
            returned.resolve()
        }
        defer {
            release.resolve()
            _ = await returned.wait()
        }
        try await entered.value()
        old.cancel()
        delivery.receive { id in frame(3, of: id) }
        native.settle()
        #expect(throws: TrackpadError.closePending) { try native.subscribe(device) }
        release.resolve()
        try await returned.value()
        native.settle()
        let current = try native.subscribe(device)
        old.cancel()
        native.settle()
        expectNoDifference(native.received.elements, [1, 2, 1])
        expectNoDifference(native.log.elements, ["start", "stop", "unregister", "start"])
        extendLifetime(current)
    }

    // --- [DELIVERY]

    @Test(arguments: [false, true]) func framesAndGapsKeepTheirOrderUnlessCancelledDuringACopy(cancel: Bool) async throws {
        let (device, native) = (MultitouchDevice(id: cancel ? 909 : 906), Native())
        let (copying, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let subscription = try native.subscribe(device)
        let delivery = try #require(native.deliveries.elements.first)
        let returned = Deferred<Void, Never>()
        DispatchQueue.global().async {
            delivery.receive { id in
                copying.resolve()
                _ = release.wait()
                return frame(2, of: id)
            }
            returned.resolve()
        }
        defer {
            release.resolve()
            _ = await returned.wait()
        }
        try await copying.value()
        delivery.receive { id in frame(3, of: id) }
        delivery.receive { _ in nil }
        (cancel ? subscription : nil)?.cancel()
        expectNoDifference(native.received.elements, [1])
        release.resolve()
        try await returned.value()
        expectNoDifference(native.received.elements, cancel ? [1] : [1, 2, 3, nil])
        delivery.receive { id in frame(5, of: id) }
        expectNoDifference(native.received.elements, cancel ? [1] : [1, 2, 3, nil, 5])
        extendLifetime(subscription)
    }

    @Test func aNestedCallbackWaitsUntilTheReceivingCallbackReturns() throws {
        let (device, native) = (MultitouchDevice(id: 910), Native())
        let subscription = try native.subscribe(device) { [received = native.received, deliveries = native.deliveries] sample in
            (sample?.number == 2 ? deliveries.elements.first : nil)?.receive { id in frame(3, of: id) }
            received.append(sample?.number)
        }
        try #require(native.deliveries.elements.first).receive { id in frame(2, of: id) }
        expectNoDifference(native.received.elements, [1, 2, 3])
        subscription.cancel()
        native.settle()
    }

    @Test func aReceiverMayCancelItsOwnStream() throws {
        let (device, native, held) = (MultitouchDevice(id: 907), Native(), Recorded<MultitouchDevice.Subscription>())
        held.append(try native.subscribe(device) { _ in held.elements.forEach { subscription in subscription.cancel() } })
        try #require(native.deliveries.elements.first).receive { id in frame(2, of: id) }
        native.settle()
        expectNoDifference(native.log.elements, ["start", "stop", "unregister"])
    }

    // --- [PREVIEWS]

    @Test func aPreviewKeepsTheNewestFrameForItsOneReader() async throws {
        let (device, native) = (MultitouchDevice(id: 908), Native())
        let frames = try MultitouchDevice.frames(bufferingPolicy: .bufferingNewest(1)) { deliver throws(TrackpadError) in
            let subscription = try native.subscribe(device)
            [2, 3].forEach { number in deliver(frame(number, of: device.id)) }
            return subscription
        }
        let newest = await frames.first { _ in true }
        expectNoDifference(newest?.number, 3)
        native.settle()
        expectNoDifference(native.log.elements, ["start", "stop", "unregister"])
        let second = await frames.first { _ in true }
        expectNoDifference(second, nil)
    }
}
