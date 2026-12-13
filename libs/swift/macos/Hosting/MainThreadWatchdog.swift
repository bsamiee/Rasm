internal import AsyncAlgorithms
internal import Darwin
internal import Dispatch
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

struct StackFrame: Hashable, Sendable {
    let address: UInt64
    let symbol: String?
    let image: String?
    let offset: UInt64
}

struct MainThreadStallSample: Equatable, Sendable {
    let observedLatency: Duration
    let threshold: Duration
    let frames: [StackFrame]
}

// --- [SERVICES] ------------------------------------------------------------------------

struct MainThreadWatchdog: Sendable {
    // --- [CONFIGURATION]

    struct Configuration: Equatable, Sendable {
        static let defaultInterval: Duration = .milliseconds(250)
        static let defaultThreshold: Duration = .milliseconds(500)
        static let defaultCapacity = 8
        static let defaultMaxFrames = 64

        var interval: Duration
        var threshold: Duration
        var capacity: Int
        var maxFrames: Int

        init(interval: Duration = Self.defaultInterval, threshold: Duration = Self.defaultThreshold, capacity: Int = Self.defaultCapacity, maxFrames: Int = Self.defaultMaxFrames) {
            self.interval = max(.nanoseconds(1), interval)
            self.threshold = max(.zero, threshold)
            self.capacity = max(1, capacity)
            self.maxFrames = max(0, maxFrames)
        }
    }

    // --- [STATE]

    let interval: Duration
    let threshold: Duration
    let capacity: Int
    private let mainThread: UInt32
    let ping: @Sendable (@escaping @Sendable () -> Void) -> Void
    let sampler: @Sendable (UInt32) -> [StackFrame]

    init(
        configuration: Configuration = .init(),
        ping: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { answer in DispatchQueue.main.async(execute: answer) },
        sampler: (@Sendable (UInt32) -> [StackFrame])? = nil
    ) {
        let maxFrames = configuration.maxFrames
        (interval, threshold, capacity, self.ping) = (configuration.interval, configuration.threshold, configuration.capacity, ping)
        self.sampler = sampler ?? { thread in Self.sampleThread(thread, maxFrames: maxFrames) }
        mainThread = pthread_main_np() == 1 ? unsafe pthread_mach_thread_np(pthread_self()) : 0
    }

    init(
        interval: Duration = Configuration.defaultInterval,
        threshold: Duration = Configuration.defaultThreshold,
        capacity: Int = Configuration.defaultCapacity,
        maxFrames: Int = Configuration.defaultMaxFrames,
        ping: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { answer in DispatchQueue.main.async(execute: answer) },
        sampler: (@Sendable (UInt32) -> [StackFrame])? = nil
    ) {
        self.init(configuration: Configuration(interval: interval, threshold: threshold, capacity: capacity, maxFrames: maxFrames), ping: ping, sampler: sampler)
    }

    // --- [MONITORING]

    private static let queue = DispatchSerialQueue(label: String(reflecting: Self.self), qos: .userInitiated)
    private static let pointerAuthenticationMask: UInt64 = 0x0000_7FFF_FFFF_FFFF
    private static let maximumFrameLimit = 128

    func samples<C: Clock<Duration> & Sendable>(clock: C = SuspendingClock()) -> AsyncStream<MainThreadStallSample> {
        let (stream, continuation) = AsyncStream.makeStream(of: MainThreadStallSample.self, bufferingPolicy: .bufferingNewest(capacity))
        let heartbeat = Mutex<(answered: C.Instant?, thread: UInt32)>((nil, mainThread))
        let monitor = Task(executorPreference: Self.queue) {
            func send(at instant: C.Instant) -> C.Instant {
                heartbeat.withLock { beat in beat.answered = nil }
                ping { heartbeat.withLock { beat in beat = (clock.now, unsafe pthread_mach_thread_np(pthread_self())) } }
                return instant
            }
            _ = await AsyncTimerSequence(interval: interval, clock: clock).reduce((sent: send(at: clock.now), reported: false)) { previous, now in
                let (answered, thread) = heartbeat.withLock { $0 }
                let latency = previous.sent.duration(to: answered ?? now)
                let unreported = !previous.reported && latency >= threshold
                let frames: [StackFrame]? =
                    switch (unreported, answered) {
                    case (true, nil): sampler(thread)
                    case (true, _?): []
                    case (false, _): nil
                    }
                let emit: (() -> Void)? = frames.map { frames in { continuation.yield(MainThreadStallSample(observedLatency: latency, threshold: threshold, frames: frames)) } }
                emit?()
                return answered.map { _ in (sent: send(at: now), reported: false) } ?? (previous.sent, previous.reported || unreported)
            }
        }
        continuation.onTermination = { _ in monitor.cancel() }
        return stream
    }

    // --- [SAMPLING]

    static func stripPointerAuthentication(_ address: UInt64) -> UInt64 { address & pointerAuthenticationMask }

    static func sampleThread(_ thread: UInt32, maxFrames: Int = Configuration.defaultMaxFrames) -> [StackFrame] {
        #if arch(arm64)
            var token = mach_port_t(MACH_PORT_NULL)
            var state = arm_thread_state64_t()
            var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
            let (current, limit, size) = (unsafe pthread_mach_thread_np(pthread_self()), min(max(0, maxFrames), maximumFrameLimit), mach_vm_size_t(MemoryLayout<(UInt64, UInt64)>.size))
            let suspended: mach_port_t? =
                switch (thread, limit) {
                case (0, _), (current, _), (_, 0): nil
                default: unsafe thread_suspend2(thread, &token) == KERN_SUCCESS ? token : nil
                }
            let captured: kern_return_t? = suspended.map { _ in
                withUnsafeMutablePointer(to: &state) { pointer in
                    unsafe pointer.withMemoryRebound(to: natural_t.self, capacity: Int(count)) { registers in unsafe thread_get_state(thread, ARM_THREAD_STATE64, registers, &count) }
                }
            }
            let (pc, lr, fp): (UInt64, UInt64, UInt64) =
                captured == KERN_SUCCESS ? (stripPointerAuthentication(state.__pc), stripPointerAuthentication(state.__lr), stripPointerAuthentication(state.__fp)) : (0, 0, 0)
            let chain = InlineArray<128, (frame: UInt64, ret: UInt64)>(first: (fp, 0)) { record -> (frame: UInt64, ret: UInt64) in
                var pair: (UInt64, UInt64) = (0, 0)
                var read: mach_vm_size_t = 0
                let status: kern_return_t =
                    switch record.frame {
                    case let frame where frame != 0 && frame & 0x7 == 0:
                        withUnsafeMutablePointer(to: &pair) { pointer in unsafe mach_vm_read_overwrite(mach_task_self_, frame, size, mach_vm_address_t(UInt(bitPattern: pointer)), &read) }
                    default: KERN_INVALID_ADDRESS
                    }
                let (next, ret) = (stripPointerAuthentication(pair.0), stripPointerAuthentication(pair.1))
                return switch (status, read, ret) {
                case (KERN_SUCCESS, size, 1...): (next > record.frame ? next : 0, ret)
                default: (0, 0)
                }
            }
            let resume: (() -> Void)? = suspended.map { token in { _ = thread_resume2(token) } }
            resume?()
            let returns: ArraySlice<UInt64> = chain.indices.dropFirst().map { index in chain[index].ret }.prefix { ret in ret != 0 }
            let addresses: [UInt64] = ([pc, lr == pc || lr == returns.first ? 0 : lr] + returns).filter { address in address != 0 }
            return addresses.prefix(limit).map { address in
                let info: Dl_info =
                    unsafe UnsafeRawPointer(bitPattern: UInt(address)).map { pointer in
                        var symbol = unsafe Dl_info()
                        _ = unsafe dladdr(pointer, &symbol)
                        return unsafe symbol
                    } ?? unsafe Dl_info()
                return StackFrame(
                    address: address, symbol: unsafe info.dli_sname.map { name in unsafe String(cString: name) }, image: unsafe info.dli_fname.map { path in unsafe String(cString: path) },
                    offset: unsafe info.dli_saddr.map { start in address - min(address, UInt64(UInt(bitPattern: start))) } ?? 0)
            }
        #else
            []
        #endif
    }
}
