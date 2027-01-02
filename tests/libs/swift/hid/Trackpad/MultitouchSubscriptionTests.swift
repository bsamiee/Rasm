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

private enum Operation: Equatable, Sendable {
    case start
    case close(MultitouchDevice.Stream.Step)
}

private let shutdown: [Operation] = [.start, .close(.stop), .close(.unregister)]
private let closings: [(id: UInt64, refusals: Set<MultitouchDevice.Stream.Step>, retried: [MultitouchDevice.Stream.Step])] = [
    (901, [], [.stop, .unregister]), (902, [.stop], [.stop, .stop, .unregister]), (903, [.unregister], [.stop, .unregister, .unregister])
]

private let copies: [(id: UInt64, duringCopy: (@Sendable (MultitouchDevice.Subscription) -> Void)?, copied: [UInt64?], continued: [UInt64?])] = [
    (906, nil, [1, 2, 3, nil], [1, 2, 3, nil, 5]), (909, { $0.cancel() }, [1], [1])
]

private let malformed: [(count: Int32, timestamp: Double)] = [(-1, 0), (1, 0), (0, -0.1), (0, .nan), (0, .infinity), (0, 0x1p63)]

private final class Native: Sendable {
    let device: MultitouchDevice
    let log = Recorded<Operation>()
    let received = Recorded<UInt64?>()
    let deliveries = Recorded<MultitouchDevice.Delivery>()
    private let refusals: Mutex<Set<MultitouchDevice.Stream.Step>>
    private let queue = DispatchQueue(label: "trackpad.tests.close")

    init(_ id: MultitouchDevice.ID, refusing refusals: Set<MultitouchDevice.Stream.Step> = []) {
        device = MultitouchDevice(id: id)
        self.refusals = Mutex(refusals)
    }

    func subscribe(starting status: Int32 = KERN_SUCCESS, onFrame receive: [UInt64?: @Sendable () -> Void] = [:]) throws(TrackpadError) -> MultitouchDevice.Subscription {
        try device.subscribe(
            makeReceiver: { [received] in
                { frame in
                    receive[frame?.number]?()
                    received.append(frame?.number)
                }
            },
            opening: { delivery in
                deliveries.append(delivery)
                return MultitouchDevice.Stream(
                    delivery: delivery, senderID: 42,
                    start: { [log] in
                        log.append(.start)
                        delivery.receive { id in frame(1, of: id) }
                        return status
                    },
                    perform: { [self] step in
                        log.append(.close(step))
                        return refusals.withLock { $0.remove(step) == nil }
                    }, queue: queue)
            })
    }

    func settle() { (0..<2).forEach { _ in queue.sync {} } }
}

extension MultitouchDevice.Delivery {
    fileprivate func dispatch(_ copy: @escaping @Sendable (UInt64) -> MultitouchDevice.Frame?) async {
        await withCheckedContinuation { done in
            DispatchQueue.global().async { [self] in
                receive(copy)
                done.resume()
            }
        }
    }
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
        let copied = touches.withUnsafeBufferPointer { buffer in
            unsafe MultitouchDevice.Frame(of: 9, touches: buffer.baseAddress, count: Int32(buffer.count), timestamp: 1.5, number: 42, supportsForce: true)
        }
        touches[0].path_index = 999
        let frame = try #require(copied)
        expectNoDifference(frame.contacts.map(\.identity), touches.indices.map { index in MultitouchContact.Identity(pathID: Int32(index + 1), fingerID: Int32(index + 40)) })
        expectNoDifference(frame.contacts.map(\.force), touches.indices.map(Double.init))
        expectNoDifference([frame.contacts[0].zTotal, frame.contacts[0].absolutePosition.map { point in Double(point.x) }], [9, 0])
        expectNoDifference(frame.contacts[0].state, .init(rawValue: .max))
        expectNoDifference([frame.contacts[0].state.isTouching, frame.contacts[1].state.isTouching], [false, true])
        expectNoDifference(frame.timestamp, .milliseconds(1_500))
        expectNoDifference(frame.number, 42)
    }

    @Test(arguments: malformed) func aCallbackOutsideItsLimitsIsNoFrame(count: Int32, timestamp: Double) {
        #expect(unsafe MultitouchDevice.Frame(of: 9, touches: nil, count: count, timestamp: timestamp, number: 1, supportsForce: false) == nil)
    }

    @Test(arguments: [0, Double(Int64.max).nextDown]) func anEmptyFrameNeedsNoStorage(timestamp: Double) {
        #expect(unsafe MultitouchDevice.Frame(of: 9, touches: nil, count: 0, timestamp: timestamp, number: 1, supportsForce: false)?.contacts == [])
    }

    // --- [OWNERSHIP]

    @Test(arguments: closings) func aFailedStartDeliversNothingAndResumesItsCloseWhereItStopped(id: UInt64, refusals: Set<MultitouchDevice.Stream.Step>, retried: [MultitouchDevice.Stream.Step]) throws
    {
        let native = Native(id, refusing: refusals)
        #expect(throws: TrackpadError.startFailed(-7)) { try native.subscribe(starting: -7) }
        native.settle()
        expectNoDifference(native.received.elements, [])
        let subscription = try native.subscribe()
        expectNoDifference(native.received.elements, [1])
        expectNoDifference(native.log.elements, [.start] + retried.map(Operation.close) + [.start])
        #expect(throws: TrackpadError.alreadyStreaming) { try native.subscribe() }
        extendLifetime(subscription)
    }

    @Test func aRefusedRegistrationLeavesItsDeviceFree() throws {
        let native = Native(904)
        #expect(throws: TrackpadError.registrationFailed) {
            try native.device.subscribe(makeReceiver: { { native.received.append($0?.number) } }, opening: { _ throws(TrackpadError) in throw .registrationFailed })
        }
        expectNoDifference(native.received.elements, [])
        try native.subscribe().cancel()
        native.settle()
        expectNoDifference(native.log.elements, shutdown)
    }

    @Test func aDeliveryUnderWayHoldsItsDeviceUntilItReturns() async throws {
        let native = Native(905)
        let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let old = try native.subscribe(onFrame: [
            2: {
                entered.resolve()
                _ = release.wait()
            }
        ])
        let delivery = try #require(native.deliveries.elements.first)
        async let returned: Void = delivery.dispatch { id in frame(2, of: id) }
        defer { release.resolve() }
        try await entered.value()
        old.cancel()
        delivery.receive { id in frame(3, of: id) }
        native.settle()
        #expect(throws: TrackpadError.closePending) { try native.subscribe() }
        release.resolve()
        await returned
        native.settle()
        let current = try native.subscribe()
        old.cancel()
        native.settle()
        expectNoDifference(native.received.elements, [1, 2, 1])
        expectNoDifference(native.log.elements, shutdown + [.start])
        extendLifetime(current)
    }

    // --- [DELIVERY]

    @Test(arguments: copies) func framesAndGapsKeepTheirOrderUnlessCancelledDuringACopy(
        id: UInt64, duringCopy: (@Sendable (MultitouchDevice.Subscription) -> Void)?, copied: [UInt64?], continued: [UInt64?]
    ) async throws {
        let native = Native(id)
        let (copying, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let subscription = try native.subscribe()
        let delivery = try #require(native.deliveries.elements.first)
        async let returned: Void = delivery.dispatch { id in
            copying.resolve()
            _ = release.wait()
            return frame(2, of: id)
        }
        defer { release.resolve() }
        try await copying.value()
        delivery.receive { id in frame(3, of: id) }
        delivery.receive { _ in nil }
        duringCopy?(subscription)
        expectNoDifference(native.received.elements, [1])
        release.resolve()
        await returned
        expectNoDifference(native.received.elements, copied)
        delivery.receive { id in frame(5, of: id) }
        expectNoDifference(native.received.elements, continued)
        extendLifetime(subscription)
    }

    @Test func aNestedCallbackWaitsUntilTheReceivingCallbackReturns() throws {
        let native = Native(910)
        let subscription = try native.subscribe(onFrame: [2: { [weak native] in native?.deliveries.elements.first?.receive { id in frame(3, of: id) } }])
        try #require(native.deliveries.elements.first).receive { id in frame(2, of: id) }
        expectNoDifference(native.received.elements, [1, 2, 3])
        subscription.cancel()
        native.settle()
    }

    @Test func aReceiverMayCancelItsOwnStream() throws {
        let (native, held) = (Native(907), Recorded<MultitouchDevice.Subscription>())
        held.append(try native.subscribe(onFrame: [2: { [weak held] in held?.elements.first?.cancel() }]))
        try #require(native.deliveries.elements.first).receive { id in frame(2, of: id) }
        extendLifetime(held)
        native.settle()
        expectNoDifference(native.received.elements, [1, 2])
        expectNoDifference(native.log.elements, shutdown)
    }

    // --- [PREVIEWS]

    @Test func aPreviewKeepsTheNewestFrameForItsOneReader() async throws {
        let native = Native(908)
        let frames = try MultitouchDevice.frames(bufferingPolicy: .bufferingNewest(1)) { deliver throws(TrackpadError) in
            let subscription = try native.subscribe()
            [2, 3].forEach { number in deliver(frame(number, of: native.device.id)) }
            return subscription
        }
        let newest = await frames.first { _ in true }
        expectNoDifference(newest?.number, 3)
        native.settle()
        expectNoDifference(native.log.elements, shutdown)
        let second = await frames.first { _ in true }
        expectNoDifference(second, nil)
    }
}
