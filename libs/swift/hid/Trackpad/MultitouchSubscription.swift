internal import Concurrency
private import DequeModule
internal import Dispatch
internal import Encoding
internal import IOKit
internal import MacOSSPI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension MultitouchDevice {
    public final class Subscription: Sendable {
        package let senderID: UInt64?
        private let stream: Mutex<Stream?>

        fileprivate init(_ stream: Stream) {
            senderID = stream.senderID
            self.stream = Mutex(stream)
        }

        deinit { cancel() }

        fileprivate var isActive: Bool { stream.withLock { $0 != nil } }

        public func cancel() { stream.withLock { $0.take() }?.retire() }
    }

    struct Stream: Sendable {
        enum Step: CaseIterable {
            case stop
            case unregister
        }

        let delivery: Delivery
        let senderID: UInt64?
        let start: @Sendable () -> Int32
        let perform: @Sendable (Step) -> Bool
        var revoke: @Sendable () -> Void = {}
        var queue = DispatchQueue.global()
        fileprivate var remaining = Step.allCases[...]

        fileprivate func closed() -> Self? {
            var stream = self
            stream.remaining = remaining.drop(while: perform)
            return stream.remaining.isEmpty ? nil : stream
        }

        fileprivate func retire() {
            delivery.close()
            revoke()
            queue.async {
                let unfinished = closed()
                delivery.callbacks.notify(queue: queue) {
                    defer { extendLifetime(self) }
                    delivery.transition(to: unfinished.map(Claim.failed))
                }
            }
        }
    }

    final class Delivery: Sendable {
        private struct Intake: Sendable {
            let makeReceiver: @Sendable () -> @Sendable (Frame?) -> Void
            var receipts: Deque<(@Sendable () -> Void)?> = []
            var head = 0
            var draining = true

            mutating func reserve() -> (Int, @Sendable () -> @Sendable (Frame?) -> Void) {
                defer { receipts.append(nil) }
                return (head &+ receipts.count, makeReceiver)
            }

            mutating func complete(_ position: Int, with receipt: @escaping @Sendable () -> Void) { receipts[position &- head] = receipt }

            mutating func next(_ owning: inout Bool) -> (@Sendable () -> Void)? {
                switch receipts.first {
                case let receipt?? where owning || !draining:
                    receipts.removeFirst()
                    head &+= 1
                    (owning, draining) = (true, true)
                    return receipt
                default:
                    draining = draining && !owning
                    return nil
                }
            }
        }

        fileprivate let id: UInt64
        fileprivate let callbacks = DispatchGroup()
        private let intake: Mutex<Intake?>

        fileprivate init(id: UInt64, makeReceiver: @escaping @Sendable () -> @Sendable (Frame?) -> Void) {
            self.id = id
            intake = Mutex(Intake(makeReceiver: makeReceiver))
        }

        func receive(_ copy: (UInt64) -> Frame?) {
            callbacks.enter()
            defer { callbacks.leave() }
            switch intake.withLock({ $0?.reserve() }) {
            case (let position, let makeReceiver)?:
                let receiver = makeReceiver()
                let frame = copy(id)
                intake.withLock { $0?.complete(position) { receiver(frame) } }
                drain(owning: false)
            case nil: break
            }
        }

        fileprivate func drain(owning: Bool) { sequence(state: owning) { [self] owns in intake.withLock { $0?.next(&owns) } }.forEach { receipt in receipt() } }

        fileprivate func close() {
            transition(to: .closing(self))
            let withdrawn = intake.withLock { $0.take() }
            extendLifetime(withdrawn)
        }

        fileprivate func transition(to next: Claim?) {
            MultitouchDevice.claims.withLock { claims in
                claims[id] = claims[id]?.delivery === self ? next : claims[id]
            }
        }
    }

    fileprivate enum Claim: Sendable {
        case streaming(Delivery)
        case closing(Delivery)
        case failed(Stream)

        var delivery: Delivery {
            switch self {
            case .streaming(let delivery), .closing(let delivery): delivery
            case .failed(let stream): stream.delivery
            }
        }
    }

    private static let claims = Mutex<[UInt64: Claim]>([:])
    private static let subscribers = CallbackRegistry<(device: MTDevice, delivery: Delivery)>()

    private static let callback: @convention(c) (MTDevice, UnsafePointer<mt_touch>?, Int32, Double, UInt64, UnsafeMutableRawPointer?) -> Int32 = { device, touches, count, timestamp, number, context in
        let entry = unsafe subscribers[context]
        entry?.delivery.receive { id in unsafe entry?.device === device ? Frame(of: id, touches: touches, count: count, timestamp: timestamp, number: number) : nil }
        return 0
    }

    // --- [SUBSCRIPTIONS]

    public func subscribe(onGap: @escaping @Sendable () -> Void = {}, _ deliver: @escaping @Sendable (Frame) -> Void) throws(TrackpadError) -> Subscription {
        let receive: @Sendable (Frame?) -> Void = { frame in
            switch frame {
            case let frame?: deliver(frame)
            case nil: onGap()
            }
        }
        return try subscribe(makeReceiver: { receive })
    }

    package func subscribe(makeReceiver: @escaping @Sendable () -> @Sendable (Frame?) -> Void) throws(TrackpadError) -> Subscription {
        try subscribe(makeReceiver: makeReceiver) { delivery throws(TrackpadError) in
            try TrackpadError.require(MTDevice.canStream(), .unavailable)
            let (device, senderID) = try opened()
            try TrackpadError.require(!device.isRunning, .alreadyStreaming)
            let registration = Self.subscribers.register((device, delivery))
            try TrackpadError.require(unsafe device.register(Self.callback, context: registration.context), .registrationFailed)
            return Stream(
                delivery: delivery, senderID: senderID, start: { device.start(mode: 0) },
                perform: { step in
                    switch step {
                    case .stop:
                        let status = device.stop()
                        return status == KERN_SUCCESS || status == kIOReturnNotOpen && !device.isRunning
                    case .unregister: return unsafe device.unregister(Self.callback)
                    }
                }, revoke: { registration.cancel() })
        }
    }

    func subscribe(makeReceiver: @escaping @Sendable () -> @Sendable (Frame?) -> Void, opening: (Delivery) throws(TrackpadError) -> Stream) throws(TrackpadError) -> Subscription {
        let delivery = Delivery(id: id, makeReceiver: makeReceiver)
        try claim(delivery)
        let stream: Stream
        do throws(TrackpadError) { stream = try opening(delivery) } catch {
            delivery.close()
            switch delivery.callbacks.wait(timeout: .now()) {
            case .success: delivery.transition(to: nil)
            case .timedOut: delivery.callbacks.notify(queue: .global()) { delivery.transition(to: nil) }
            }
            throw error
        }
        switch stream.start() {
        case KERN_SUCCESS:
            delivery.drain(owning: true)
            return Subscription(stream)
        case let status:
            stream.retire()
            throw .startFailed(status)
        }
    }

    private func claim(_ delivery: Delivery) throws(TrackpadError) {
        let retry = try Self.claims.withLock { claims throws(TrackpadError) -> Stream? in
            switch claims[id] {
            case .streaming?: throw .alreadyStreaming
            case .closing?: throw .closePending
            case .failed(let stream)?:
                claims[id] = .closing(delivery)
                return stream
            case nil:
                claims[id] = .streaming(delivery)
                return nil
            }
        }
        switch retry {
        case let stream?:
            let unfinished = stream.closed()
            delivery.transition(to: unfinished.map(Claim.failed) ?? .streaming(delivery))
            try TrackpadError.require(unfinished == nil, .closePending)
        case nil: break
        }
    }

    // --- [PREVIEWS]

    public func frames(bufferingPolicy: AsyncStream<Frame>.Continuation.BufferingPolicy = .bufferingNewest(1)) throws(TrackpadError) -> some AsyncSequence<Frame, Never> & Sendable {
        try Self.frames(bufferingPolicy: bufferingPolicy, from: { deliver throws(TrackpadError) in try subscribe(deliver) })
    }

    static func frames(
        bufferingPolicy: AsyncStream<Frame>.Continuation.BufferingPolicy, from subscribe: (@escaping @Sendable (Frame) -> Void) throws(TrackpadError) -> Subscription
    ) throws(TrackpadError) -> some AsyncSequence<Frame, Never> & Sendable {
        let (stream, continuation) = AsyncStream.makeStream(of: Frame.self, bufferingPolicy: bufferingPolicy)
        let subscription = try subscribe { frame in continuation.yield(frame) }
        continuation.onTermination = { [weak subscription] _ in subscription?.cancel() }
        return stream.prefix { _ in subscription.isActive && !Task.isCancelled }.singleReader()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MultitouchDevice.Frame {
    init?(of deviceID: UInt64, touches: UnsafePointer<mt_touch>?, count: Int32, timestamp: Double, number: UInt64) {
        switch (timestamp, count, unsafe touches) {
        case (0..<Double(Int64.max), 0, _), (0..<Double(Int64.max), 1..., .some):
            let contacts = unsafe UnsafeBufferPointer(start: touches, count: Int(count)).map(MultitouchContact.init)
            self.init(deviceID: deviceID, contacts: contacts, timestamp: .seconds(timestamp), number: number)
        default: return nil
        }
    }
}
