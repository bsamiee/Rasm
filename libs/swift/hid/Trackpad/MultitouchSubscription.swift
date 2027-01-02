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
        let queue: DispatchQueue
        private(set) var remaining = Step.allCases[...]

        fileprivate func closed() -> Self? {
            var stream = self
            stream.remaining = remaining.drop(while: perform)
            return stream.remaining.isEmpty ? nil : stream
        }

        fileprivate func finish(for delivery: Delivery) throws(TrackpadError) {
            let unfinished = closed()
            delivery.transition(to: unfinished.map(Claim.failed) ?? .streaming(delivery))
            try TrackpadError.require(unfinished == nil, .closePending)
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
            try retry?.finish(for: self)
        }

        func receive(_ copy: (UInt64) -> Frame?) {
            switch intake.withLock({ $0?.reserve(in: callbacks) }) {
            case nil: return
            case let reservation?:
                defer { callbacks.leave() }
                drain((reservation.position, Receipt(receive: reservation.makeReceiver(), frame: copy(id))))
            }
        }

        fileprivate func drain(_ arrival: consuming (Int, Receipt)? = nil) {
            var owns = arrival == nil
            sequence(state: arrival.take()) { pending in self.intake.withLock { $0?.receipts.next(&owns, completing: pending.take()) } }.forEach { receipt in receipt.receive(receipt.frame) }
        }

        fileprivate func close() {
            transition(to: .closing(self))
            extendLifetime(intake.withLock { $0.take() })
        }

        fileprivate func transition(to next: Claim?) { MultitouchDevice.claims.withLock { claims in claims[id] = claims[id]?.owner === self ? next : claims[id] } }

        fileprivate func abandon() {
            close()
            switch callbacks.wait(timeout: .now()) {
            case .success: transition(to: nil)
            case .timedOut: callbacks.notify(queue: .global()) { self.transition(to: nil) }
            }
        }
    }

    struct Subscriber: Sendable {
        let device: MTDevice
        let delivery: Delivery
        let supportsForce: Bool
    }

    fileprivate enum Claim: Sendable {
        case streaming(Delivery)
        case closing(Delivery)
        case failed(Stream)

        var owner: Delivery? {
            switch self {
            case .streaming(let owner), .closing(let owner): owner
            case .failed: nil
            }
        }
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

    public func withSubscription<Value: Sendable>(
        mode: Int32 = 0, onGap: @escaping @Sendable () -> Void = {}, receive: @escaping @Sendable (Frame) -> Void, perform: () async throws(TrackpadError) -> Value
    ) async throws(TrackpadError) -> Value {
        let subscription = try subscribe(mode: mode, onGap: onGap, receive)
        defer { subscription.cancel() }
        return try await perform()
    }

    public func subscribe(mode: Int32 = 0, onGap: @escaping @Sendable () -> Void = {}, _ deliver: @escaping @Sendable (Frame) -> Void) throws(TrackpadError) -> Subscription {
        let receive: @Sendable (Frame?) -> Void = { frame in
            switch frame {
            case let frame?: deliver(frame)
            case nil: onGap()
            }
        }
        return try subscribe(mode: mode, makeReceiver: { receive })
    }

    package func subscribe(mode: Int32 = 0, makeReceiver: @escaping @Sendable () -> @Sendable (Frame?) -> Void) throws(TrackpadError) -> Subscription {
        try subscribe(makeReceiver: makeReceiver) { delivery throws(TrackpadError) in
            let handle = try Handle(opening: self)
            let device = handle.device
            var (running, force) = (false, false)
            try TrackpadError.require(unsafe device.getRunning(&running) == KERN_SUCCESS, .unavailable)
            try TrackpadError.require(!running, .alreadyStreaming)
            try TrackpadError.require(unsafe device.getSupportsForce(&force) == KERN_SUCCESS, .unavailable)
            let senderID = handle.eventSender
            let registration = Self.subscribers.register(Subscriber(device: device, delivery: delivery, supportsForce: force))
            try TrackpadError.require(unsafe device.register(Self.callback, context: registration.context), .registrationFailed)
            return Stream(
                delivery: delivery, senderID: senderID, start: { device.start(mode: mode) },
                perform: { step in
                    switch step {
                    case .stop:
                        let status = device.stop()
                        var running = false
                        return unsafe status == KERN_SUCCESS || status == kIOReturnNotOpen && device.getRunning(&running) == KERN_SUCCESS && !running
                    case .unregister: return unsafe device.unregister(Self.callback)
                    }
                }, registration: registration, queue: .global())
        }
    }

    func subscribe(makeReceiver: @escaping @Sendable () -> @Sendable (Frame?) -> Void, opening: (Delivery) throws(TrackpadError) -> Stream) throws(TrackpadError) -> Subscription {
        let delivery = try Delivery(id: id, makeReceiver: makeReceiver)
        let stream = try Result { () throws(TrackpadError) in try opening(delivery) }.mapError { error in
            delivery.abandon()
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
