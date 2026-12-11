internal import AsyncAlgorithms
internal import Darwin
internal import Dispatch
internal import Foundation
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct WatchdogPolicy: Hashable, Codable, Sendable {
    public let checkInterval: Duration
    public let stallThreshold: Duration
    public let sampleCapacity: Int
    public let maxFrames: Int

    public static let standard = Self()

    public init(
        checkInterval: Duration = .milliseconds(250),
        stallThreshold: Duration = .milliseconds(500),
        sampleCapacity: Int = 8,
        maxFrames: Int = 64,
    ) {
        self.checkInterval = max(.nanoseconds(1), checkInterval)
        self.stallThreshold = max(.zero, stallThreshold)
        self.sampleCapacity = max(1, sampleCapacity)
        self.maxFrames = min(max(1, maxFrames), 128)
    }
}

public struct StackFrame: Equatable, Hashable, Sendable {
    public let address: UInt64
    public let symbol: String?
    public let image: String?
    public let offset: UInt64

    public init(address: UInt64, symbol: String? = nil, image: String? = nil, offset: UInt64 = 0) {
        (self.address, self.symbol, self.image, self.offset) = (address, symbol, image, offset)
    }
}

public struct MainThreadStallSample: Equatable, Sendable {
    public let observedLatency: Duration
    public let threshold: Duration
    public let frames: [StackFrame]

    public init(observedLatency: Duration, threshold: Duration, frames: [StackFrame] = []) {
        (self.observedLatency, self.threshold, self.frames) = (observedLatency, threshold, frames)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class MainThreadWatchdog: Sendable {
    // --- [TYPES]

    private final class Heartbeat: Sendable {
        let stopped = Atomic(false)
        let completed = Atomic<UInt64>(0)
        let mainThreadPort = Atomic<UInt32>(0)

        func ping() {
            DispatchQueue.main.async { [self] in
                guard !stopped.load(ordering: .acquiring) else { return }
                if mainThreadPort.load(ordering: .relaxed) == 0 {
                    let port = unsafe pthread_mach_thread_np(pthread_self())
                    mainThreadPort.store(port, ordering: .relaxed)
                }
                completed.store(DispatchTime.now().uptimeNanoseconds, ordering: .releasing)
            }
        }
    }

    private struct Monitor: Sendable {
        let id: UUID
        let cancel: @Sendable () -> Void
    }

    // --- [CONSTANTS]

    public static let pointerAuthenticationAddressMask: UInt64 = 0x0000_7FFF_FFFF_FFFF

    // --- [STATE]

    private let policy: WatchdogPolicy
    private let probe: (@Sendable () async -> Bool)?
    private let sampler: @Sendable (UInt32) -> [StackFrame]
    private let monitor = Mutex<Monitor?>(nil)

    public init(
        policy: WatchdogPolicy = .standard,
        probe: (@Sendable () async -> Bool)? = nil,
        sampler: (@Sendable (UInt32) -> [StackFrame])? = nil,
    ) {
        self.policy = policy
        self.probe = probe
        self.sampler = sampler ?? { port in Self.sampleThread(port, maxFrames: policy.maxFrames) }
    }

    deinit {
        stop()
    }

    // --- [OPERATIONS]

    public static func stripPointerAuthentication(_ address: UInt64) -> UInt64 {
        address & pointerAuthenticationAddressMask
    }

    public static func sampleThread(_ threadPort: UInt32, maxFrames: Int = WatchdogPolicy.standard.maxFrames) -> [StackFrame] {
        #if arch(arm64)
            let limit = min(max(0, maxFrames), 128)
            let currentPort = unsafe pthread_mach_thread_np(pthread_self())
            guard threadPort != 0, threadPort != currentPort, limit > 0 else { return [] }
            var suspendToken = mach_port_t(MACH_PORT_NULL)
            guard unsafe thread_suspend2(threadPort, &suspendToken) == KERN_SUCCESS else { return [] }
            defer { _ = thread_resume2(suspendToken) }

            var addresses = InlineArray<128, UInt64>(repeating: 0)
            var count = 0

            var threadState = arm_thread_state64_t()
            var stateCount = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<UInt32>.size)
            let stateResult = withUnsafeMutablePointer(to: &threadState) { pointer in
                unsafe pointer.withMemoryRebound(to: natural_t.self, capacity: Int(stateCount)) { rebound in
                    unsafe thread_get_state(threadPort, ARM_THREAD_STATE64, rebound, &stateCount)
                }
            }

            if stateResult == KERN_SUCCESS {
                let pc = stripPointerAuthentication(threadState.__pc)
                if pc != 0 {
                    addresses[count] = pc
                    count += 1
                }
                var fp = stripPointerAuthentication(threadState.__fp)
                let lr = stripPointerAuthentication(threadState.__lr)
                var pair: (UInt64, UInt64) = (0, 0)
                var readSize: mach_vm_size_t = 0
                var recordedFirstReturn = false
                while count < limit, fp != 0, fp & 0x7 == 0 {
                    let status = withUnsafeMutablePointer(to: &pair) { pairPtr in
                        unsafe mach_vm_read_overwrite(
                            mach_task_self_,
                            mach_vm_address_t(fp),
                            mach_vm_size_t(MemoryLayout<(UInt64, UInt64)>.size),
                            mach_vm_address_t(UInt(bitPattern: pairPtr)),
                            &readSize,
                        )
                    }
                    guard status == KERN_SUCCESS, readSize == mach_vm_size_t(MemoryLayout<(UInt64, UInt64)>.size) else { break }
                    let nextFP = stripPointerAuthentication(pair.0)
                    let savedLR = stripPointerAuthentication(pair.1)
                    if !recordedFirstReturn {
                        recordedFirstReturn = true
                        if lr != 0, lr != pc, lr != savedLR, count < limit {
                            addresses[count] = lr
                            count += 1
                        }
                    }
                    guard savedLR != 0, count < limit else { break }
                    addresses[count] = savedLR
                    count += 1
                    guard nextFP > fp else { break }
                    fp = nextFP
                }
                if !recordedFirstReturn, lr != 0, lr != pc, count < limit {
                    addresses[count] = lr
                    count += 1
                }
            }

            return (0..<count).map { index in
                symbolicate(addresses[index])
            }
        #else
            return []
        #endif
    }

    private static func symbolicate(_ address: UInt64) -> StackFrame {
        var info = unsafe Dl_info()
        let resolved =
            unsafe UnsafeRawPointer(bitPattern: UInt(truncatingIfNeeded: address)).map { ptr in
                unsafe dladdr(ptr, &info) != 0
            } ?? false
        guard resolved else { return StackFrame(address: address) }
        let symbol = unsafe info.dli_sname.map { unsafe String(cString: $0) }
        let image = unsafe info.dli_fname.map { unsafe String(cString: $0) }
        let base = UInt64(UInt(bitPattern: unsafe info.dli_saddr))
        let offset = base != 0 && address >= base ? address - base : 0
        return StackFrame(address: address, symbol: symbol, image: image, offset: offset)
    }

    public func samples<C: Clock<Duration> & Sendable>(clock: C = ContinuousClock()) -> AsyncStream<MainThreadStallSample> {
        let (stream, continuation) = AsyncStream<MainThreadStallSample>.makeStream(bufferingPolicy: .bufferingNewest(policy.sampleCapacity))
        let id = UUID()
        let active: Monitor
        switch probe {
            case let probe?:
                let task = Task { [policy, sampler] in
                    for await _ in AsyncTimerSequence(interval: policy.checkInterval, clock: clock) {
                        guard !Task.isCancelled else { break }
                        let start = clock.now
                        let responsive = await probe()
                        let elapsed = start.duration(to: clock.now)
                        guard responsive, !Task.isCancelled, elapsed >= policy.stallThreshold else { continue }
                        continuation.yield(MainThreadStallSample(observedLatency: elapsed, threshold: policy.stallThreshold, frames: sampler(0)))
                    }
                    continuation.finish()
                }
                active = Monitor(id: id, cancel: { task.cancel() })
            case nil:
                let heartbeat = Heartbeat()
                if Thread.isMainThread {
                    heartbeat.mainThreadPort.store(unsafe pthread_mach_thread_np(pthread_self()), ordering: .relaxed)
                }
                let worker = Thread { [policy, sampler] in
                    let interval = policy.checkInterval.components
                    let seconds = Double(interval.seconds) + Double(interval.attoseconds) * 1e-18
                    var sent = DispatchTime.now().uptimeNanoseconds
                    heartbeat.ping()
                    while !heartbeat.stopped.load(ordering: .acquiring) {
                        Thread.sleep(forTimeInterval: seconds)
                        guard !heartbeat.stopped.load(ordering: .acquiring) else { break }
                        let completed = heartbeat.completed.load(ordering: .acquiring)
                        let now = DispatchTime.now().uptimeNanoseconds
                        let elapsed = Duration.nanoseconds((completed >= sent ? completed : now) - sent)
                        if elapsed >= policy.stallThreshold {
                            let port = heartbeat.mainThreadPort.load(ordering: .relaxed)
                            let frames = port == 0 ? [] : sampler(port)
                            continuation.yield(MainThreadStallSample(observedLatency: elapsed, threshold: policy.stallThreshold, frames: frames))
                        }
                        if completed >= sent {
                            sent = now
                            heartbeat.ping()
                        }
                    }
                    continuation.finish()
                }
                worker.name = "rasm.windowserver.watchdog"
                worker.qualityOfService = .userInitiated
                active = Monitor(id: id, cancel: { heartbeat.stopped.store(true, ordering: .releasing) })
                worker.start()
        }
        let previous = monitor.withLock { exchange(&$0, with: active) }
        previous?.cancel()
        continuation.onTermination = { [weak self] _ in
            active.cancel()
            self?.monitor.withLock { current in
                guard current?.id == id else { return }
                current = nil
            }
        }
        return stream
    }

    public func stop() {
        let active = monitor.withLock { current in current.take() }
        active?.cancel()
    }
}
