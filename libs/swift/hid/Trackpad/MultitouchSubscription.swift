internal import Concurrency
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
        var registration: CallbackRegistry<Subscriber>.Registration?
        var queue = DispatchQueue.global()
        private(set) var remaining = Step.allCases[...]

        fileprivate func closed() -> Self? {
            var stream = self
            stream.remaining = remaining.drop(while: perform)
            return stream.remaining.isEmpty ? nil : stream
        }

        fileprivate func retire() {
            delivery.close()
            registration?.cancel()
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
        private struct Reservation: Sendable {
            let position: Int
            let makeReceiver: @Sendable () -> @Sendable (Frame?) -> Void
        }

        fileprivate struct Receipt: Sendable {
            let receive: @Sendable (Frame?) -> Void
            let frame: Frame?
        }

        private struct Intake: Sendable {
            let makeReceiver: @Sendable () -> @Sendable (Frame?) -> Void
            var receipts = SerialQueue<Receipt>(suspended: true)

            mutating func reserve(in callbacks: DispatchGroup) -> Reservation {
                callbacks.enter()
                return Reservation(position: receipts.reserve(), makeReceiver: makeReceiver)
            }
        }

        private let id: UInt64
        fileprivate let callbacks = DispatchGroup()
        private let intake: Mutex<Intake?>

        fileprivate init(id: UInt64, makeReceiver: @escaping @Sendable () -> @Sendable (Frame?) -> Void) throws(TrackpadError) {
            self.id = id
            intake = Mutex(Intake(makeReceiver: makeReceiver))
            let retry = try MultitouchDevice.claims.withLock { claims throws(TrackpadError) -> Stream? in
                switch claims[id] {
                case .streaming?: throw .alreadyStreaming
                case .closing?: throw .closePending
                case .failed(let stream)?:
                    claims[id] = .closing(self)
                    return stream
                case nil:
                    claims[id] = .streaming(self)
                    return nil
                }
            }
            switch retry {
            case let stream?:
                let unfinished = stream.closed()
                transition(to: unfinished.map(Claim.failed) ?? .streaming(self))
                try TrackpadError.require(unfinished == nil, .closePending)
            case nil: break
            }
        }

        func receive(_ copy: (UInt64) -> Frame?) {
            guard let reservation = intake.withLock({ $0?.reserve(in: callbacks) }) else { return }
            defer { callbacks.leave() }
            drain((reservation.position, Receipt(receive: reservation.makeReceiver(), frame: copy(id))))
        }

        fileprivate func drain(_ arrival: consuming (Int, Receipt)? = nil) {
            var owns = arrival == nil
            while let receipt = intake.withLock({ $0?.receipts.next(&owns, completing: arrival.take()) }) { receipt.receive(receipt.frame) }
        }

        fileprivate func close() {
            transition(to: .closing(self))
            extendLifetime(intake.withLock { $0.take() })
        }

        fileprivate func transition(to next: Claim?) {
            MultitouchDevice.claims.withLock { claims in
                switch claims[id] {
                case .streaming(let owner)? where owner === self, .closing(let owner)? where owner === self: claims[id] = next
                default: break
                }
            }
        }
    }

    struct Subscriber: Sendable {
        let device: MTDevice
        let delivery: Delivery
        let supportsForce: Bool

        init(_ device: MTDevice, delivery: Delivery) {
            self.device = device
            self.delivery = delivery
            supportsForce = MTDevice.canReadForceSupport() && device.supportsForce
        }
    }

    fileprivate enum Claim: Sendable {
        case streaming(Delivery)
        case closing(Delivery)
        case failed(Stream)
    }

    private static let claims = Mutex<[UInt64: Claim]>([:])
    private static let subscribers = CallbackRegistry<Subscriber>()

    private static let callback: mt_contact_frame_callback = { device, touches, count, timestamp, number, context in
        _ = unsafe subscribers.withHandler(for: context) { entry in
            entry.delivery.receive { id in
                unsafe entry.device === device ? Frame(of: id, touches: touches, count: count, timestamp: timestamp, number: number, supportsForce: entry.supportsForce) : nil
            }
        }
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
            let handle = try Handle(opening: self)
            let device = handle.device
            try TrackpadError.require(!device.isRunning, .alreadyStreaming)
            let senderID = handle.eventSender
            let registration = Self.subscribers.register(Subscriber(device, delivery: delivery))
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
                }, registration: registration)
        }
    }

    func subscribe(makeReceiver: @escaping @Sendable () -> @Sendable (Frame?) -> Void, opening: (Delivery) throws(TrackpadError) -> Stream) throws(TrackpadError) -> Subscription {
        let delivery = try Delivery(id: id, makeReceiver: makeReceiver)
        let stream = try Result { () throws(TrackpadError) in try opening(delivery) }.mapError { error in
            delivery.close()
            switch delivery.callbacks.wait(timeout: .now()) {
            case .success: delivery.transition(to: nil)
            case .timedOut: delivery.callbacks.notify(queue: .global()) { delivery.transition(to: nil) }
            }
            return error
        }.get()
        switch stream.start() {
        case KERN_SUCCESS:
            delivery.drain()
            return Subscription(stream)
        case let status:
            stream.retire()
            throw .startFailed(status)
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
    init?(of deviceID: UInt64, touches: UnsafePointer<mt_touch>?, count: Int32, timestamp: Double, number: UInt64, supportsForce: Bool) {
        switch (timestamp, count, unsafe touches) {
        case (0..<Double(Int64.max), 0, _), (0..<Double(Int64.max), 1..., .some):
            let contacts = unsafe UnsafeBufferPointer(start: touches, count: Int(count)).map { MultitouchContact($0, supportsForce: supportsForce) }
            self.init(deviceID: deviceID, contacts: contacts, timestamp: .seconds(timestamp), number: number)
        default: return nil
        }
    }
}
