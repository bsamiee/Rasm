public import AppKit
internal import Concurrency
internal import CoreHID
internal import IOKit
internal import MacOSSPI
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MultitouchDevice: Identifiable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Frame: Equatable, Sendable {
        public let deviceID: MultitouchDevice.ID
        public let contacts: [MultitouchContact]
        public let timestamp: Duration
        public let number: UInt64
    }

    public struct Haptic: Hashable, Codable, Sendable {
        public static let generic = Self(fallback: .generic)
        public static let alignment = Self()
        public static let levelChange = Self(actuationID: 6, fallback: .levelChange)

        public var actuationID: Int32
        public var flags: UInt32
        public var intensity: Float
        public var duration: Float
        private var pattern: Int?

        public init(actuationID: Int32 = 1, flags: UInt32 = 0, intensity: Float = 1, duration: Float = 0.01, fallback: NSHapticFeedbackManager.FeedbackPattern? = .alignment) {
            (self.actuationID, self.flags, self.intensity, self.duration, pattern) = (actuationID, flags, intensity, duration, fallback?.rawValue)
        }

        public var fallback: NSHapticFeedbackManager.FeedbackPattern? {
            get { pattern.flatMap(NSHapticFeedbackManager.FeedbackPattern.init(rawValue:)) }
            set { pattern = newValue?.rawValue }
        }
    }

    public final class Subscription: Sendable {
        private let stream: Mutex<Stream?>

        fileprivate init(_ stream: Stream) { self.stream = Mutex(stream) }

        deinit { cancel() }

        public func cancel() { stream.withLock { stream in stream.take() }?.retire() }
    }

    private struct Frames: AsyncSequence, Sendable {
        struct AsyncIterator: AsyncIteratorProtocol {
            var frames: AsyncStream<Frame>.Iterator
            let finish: @Sendable () -> Void

            mutating func next(isolation actor: isolated (any Actor)?) async -> Frame? {
                switch await frames.next(isolation: actor) {
                case let frame? where !Task.isCancelled: return frame
                case let result:
                    finish()
                    return result
                }
            }
        }

        let stream: AsyncStream<Frame>
        let finish: @Sendable () -> Void

        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(frames: stream.makeAsyncIterator(), finish: finish) }
    }

    fileprivate final class Stream: Sendable {
        private static let subscribers = CallbackRegistry<(deviceID: UInt64, deliver: @Sendable (Frame) -> Void)>()
        private static let callback: @convention(c) (MTDevice, UnsafePointer<mt_touch>?, Int32, Double, UInt64, UnsafeMutableRawPointer?) -> Int32 = { _, touches, count, timestamp, number, context in
            switch unsafe subscribers[context] {
            case let subscriber?: unsafe Frame(of: subscriber.deviceID, touches: touches, count: count, timestamp: timestamp, number: number).map(subscriber.deliver)
            case nil: ()
            }
            return 0
        }

        private let id: UInt64
        private let native: MTDevice
        private let registration: CallbackRegistry<(deviceID: UInt64, deliver: @Sendable (Frame) -> Void)>.Registration
        private let hasStopped = Mutex(false)

        init(of device: MultitouchDevice, _ deliver: @escaping @Sendable (Frame) -> Void) throws(TrackpadError) {
            let native = try device.opened()
            let registration =
                switch native.isRunning {
                case true: throw TrackpadError.alreadyStreaming
                case false: Self.subscribers.register((device.id, deliver))
                }
            (id, self.native, self.registration) =
                switch unsafe native.register(Self.callback, context: registration.context) {
                case true: (device.id, native, registration)
                case false: throw TrackpadError.registrationFailed
                }
        }

        func start() -> Int32 { native.start(mode: 0) }

        func close() -> Bool {
            let stopped = hasStopped.withLock { stopped in
                let status = stopped ? KERN_SUCCESS : native.stop()
                stopped = status == KERN_SUCCESS || status == kIOReturnNotOpen && !native.isRunning
                return stopped
            }
            return unsafe stopped && native.unregister(Self.callback)
        }

        func retire() {
            registration.cancel()
            let isClosed = close()
            MultitouchDevice.claims.withLock { claims in claims[id] = isClosed ? nil : .closing(self) }
        }
    }

    private enum Claim: Sendable {
        case streaming
        case closing(Stream)
    }

    private static let claims = Mutex<[UInt64: Claim]>([:])

    public let id: UInt64
    @Init(default: nil) public let registryID: UInt64?
    @Init(default: nil) public let senderID: UInt64?
    @Init(default: false) public let isBuiltIn: Bool
    @Init(default: false) public let supportsForce: Bool

    // --- [DISCOVERY]

    public static func changes() async -> some AsyncSequence<Void, any Error> & Sendable {
        let manager = HIDDeviceManager()
        return await manager.monitorNotifications(matchingCriteria: [.init(primaryUsage: .genericDesktop(.mouse)), .init(deviceUsages: [.digitizers(.touchPad)])]).map { [manager] _ in
            withExtendedLifetime(manager) {}
        }
    }

    public static func attached() throws(TrackpadError) -> [Self] {
        switch MTDevice.isAvailable() ? MTDevice.copyList() as? [MTDevice] : nil {
        case let devices?: devices.compactMap(Self.init)
        case nil: throw TrackpadError.unavailable
        }
    }

    private init?(_ device: MTDevice) {
        var id: UInt64 = 0
        switch unsafe (device.getDeviceID(&id), id) {
        case (KERN_SUCCESS, 1...):
            self = withExtendedLifetime(device) {
                let identifiers = device.service.identifiers
                return Self(id: id, registryID: identifiers.device, senderID: identifiers.sender, isBuiltIn: device.isBuiltIn, supportsForce: device.supportsForce)
            }
        default: return nil
        }
    }

    fileprivate func opened() throws(TrackpadError) -> MTDevice {
        try handle(isAvailable: MTDevice.isAvailable()) { id in
            MTDevice(deviceID: id).flatMap { device in registryID == nil || withExtendedLifetime(device) { device.service.registryID } == registryID ? device : nil }
        }
    }

    private func handle<Handle>(isAvailable: Bool, _ create: (UInt64) -> Handle?) throws(TrackpadError) -> Handle {
        switch isAvailable ? create(id) : nil {
        case let handle?: handle
        case nil: throw isAvailable ? TrackpadError.deviceNotFound(id) : .unavailable
        }
    }

    // --- [FRAMES]

    public func subscribe(_ deliver: @escaping @Sendable (Frame) -> Void) throws(TrackpadError) -> Subscription {
        switch Self.claims.withLock({ claims in claims.updateValue(.streaming, forKey: id) }) {
        case .streaming: throw TrackpadError.alreadyStreaming
        case .closing(let stream) where !stream.close():
            Self.claims.withLock { claims in claims[id] = .closing(stream) }
            throw TrackpadError.closePending
        case .closing, nil: ()
        }
        let stream = Result { () throws(TrackpadError) in try Stream(of: self, deliver) }
        switch stream.map({ stream in (Subscription(stream), stream.start()) }) {
        case .success((let subscription, KERN_SUCCESS)): return subscription
        case .success((let subscription, let status)):
            subscription.cancel()
            throw TrackpadError.startFailed(status)
        case .failure(let failure):
            Self.claims.withLock { claims in claims[id] = nil }
            throw failure
        }
    }

    public func frames(bufferingPolicy: AsyncStream<Frame>.Continuation.BufferingPolicy = .bufferingNewest(1)) throws(TrackpadError) -> some AsyncSequence<Frame, Never> & Sendable {
        let (frames, continuation) = AsyncStream.makeStream(of: Frame.self, bufferingPolicy: bufferingPolicy)
        let subscription = try subscribe { frame in continuation.yield(frame) }
        return Frames(stream: frames) {
            continuation.finish()
            subscription.cancel()
        }
    }

    // --- [HAPTICS]

    public func actuate(_ haptic: Haptic = .alignment) throws(TrackpadError) {
        let playback = Result { () throws(TrackpadError) in
            let actuator = try handle(isAvailable: MTActuator.isAvailable()) { id in MTActuator(deviceID: id) }
            try Self.requireSuccess(actuator.open())
            let performed = actuator.actuate(haptic.actuationID, flags: haptic.flags, intensity: haptic.intensity, duration: haptic.duration)
            let closed = actuator.close()
            try Self.requireSuccess(performed)
            return closed
        }
        switch (playback, haptic.fallback) {
        case (.success(KERN_SUCCESS), _): return
        case (.success(let status), _): throw TrackpadError.actuatorCloseFailed(status)
        case (.failure, let pattern?): Task { @MainActor in NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now) }
        case (.failure(let failure), nil): throw failure
        }
    }

    private static func requireSuccess(_ status: Int32) throws(TrackpadError) {
        switch status {
        case KERN_SUCCESS: ()
        default: throw .actuationFailed(status)
        }
    }
}

extension MultitouchDevice.Frame {
    fileprivate init?(of deviceID: UInt64, touches: UnsafePointer<mt_touch>?, count: Int32, timestamp: Double, number: UInt64) {
        switch unsafe (count, timestamp, touches) {
        case (0, 0..<Double(Int64.max), _): self.init(deviceID: deviceID, contacts: [], timestamp: .seconds(timestamp), number: number)
        case (1..., 0..<Double(Int64.max), let touches?):
            unsafe self.init(deviceID: deviceID, contacts: UnsafeBufferPointer(start: touches, count: Int(count)).map(MultitouchContact.init), timestamp: .seconds(timestamp), number: number)
        default: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension io_registry_entry_t {
    fileprivate var registryID: UInt64? {
        var id: UInt64 = 0
        return unsafe IORegistryEntryGetRegistryEntryID(self, &id) == KERN_SUCCESS ? id : nil
    }

    fileprivate var identifiers: (device: UInt64?, sender: UInt64?) {
        let id = registryID
        return (id, isEventService ? id : ancestorSenderID)
    }

    private var ancestorSenderID: UInt64? {
        var iterator = io_iterator_t()
        switch unsafe IORegistryEntryCreateIterator(self, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents), &iterator) {
        case KERN_SUCCESS:
            defer { IOObjectRelease(iterator) }
            var senders = sequence(state: iterator) { iterator in IOIteratorNext(iterator) }.lazy.prefix { entry in entry != IO_OBJECT_NULL }.compactMap { entry -> UInt64? in
                defer { IOObjectRelease(entry) }
                return entry.isEventService ? entry.registryID : nil
            }.makeIterator()
            return senders.next()
        default: return nil
        }
    }

    private var isEventService: Bool { unsafe IOObjectConformsTo(self, "IOHIDEventService") != 0 }
}
