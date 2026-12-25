internal import CustomDump
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import MetalFX
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class ManualTaskExecutor: TaskExecutor, SerialExecutor, Sendable {
    private let jobs = Mutex<[UnownedJob]>([])

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        jobs.withLock { queue in queue.append(unowned) }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor { unsafe UnownedSerialExecutor(ordinary: self) }

    func asUnownedTaskExecutor() -> UnownedTaskExecutor { unsafe UnownedTaskExecutor(ordinary: self) }

    func drain() {
        sequence(state: ()) { _ in self.jobs.withLock { queue in queue.isEmpty ? nil : queue.removeFirst() } }.forEach { job in
            unsafe job.runSynchronously(isolatedTo: asUnownedSerialExecutor(), taskExecutor: asUnownedTaskExecutor())
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4, .serialized) struct FrameRingTests {

    // --- [FRAMES]

    @Test func aFrameHeldForACancelledWaiterPassesToTheNextInLine() async throws {
        let ring = try FrameRing(device: MetalDevice.current, depth: .double)
        let held = try await ring.acquireSlot()
        let kept = try await ring.acquireSlot()
        #expect(try ring.tryAcquireSlot() == nil)

        let executor = ManualTaskExecutor()
        let served = Mutex<[Int]>([])
        let waiters = (0..<3).map { marker in
            let waiter = Task<Result<Int, RenderingError>, Never>(executorPreference: executor) {
                do throws(RenderingError) {
                    let slot = try await ring.acquireSlot()
                    let index = slot.index
                    served.withLock { $0.append(marker) }
                    ring.releaseUnusedSlot(slot)
                    return .success(index)
                } catch { return .failure(error) }
            }
            executor.drain()
            return waiter
        }
        ring.releaseUnusedSlot(held)
        #expect(try ring.tryAcquireSlot() == nil, "The oldest waiter revoked the frame reserved for it")
        waiters[0].cancel()
        executor.drain()

        let outcomes = await [waiters[0].value, waiters[1].value, waiters[2].value]
        expectNoDifference(outcomes, [.failure(RenderingError(.cancelled)), .success(0), .success(0)])
        expectNoDifference(served.withLock(\.self), [1, 2])
        ring.releaseUnusedSlot(kept)
    }

    @Test func aRefusedEncodingReturnsItsFrame() async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = try device.makeTexture(width: 16, height: 16, usage: .renderTarget)
        await #expect(throws: RenderingError(.unmet(.encoderStages([.vertex, .object, .mesh])))) {
            _ = try await ring.submit { graph throws(RenderingError) in
                try graph.renderPass(descriptor: descriptor) { pass throws(RenderingError) in try pass.barrier(afterEncoderStages: .fragment, beforeEncoderStages: .fragment) }
            }
        }
        #expect(try ring.tryAcquireSlot() != nil)
        #expect(try ring.tryAcquireSlot() != nil, "The refused encoding kept its frame")
    }

    // --- [FAULTS]

    @Test func aFailedSubmissionStopsTheRingUntilItRecovers() async throws {
        let device = try MetalDevice.current
        let failure = NSError(domain: "FrameRingTests", code: 42)
        let pending = Mutex<NSError?>(failure)
        let ring = try FrameRing(device: device, configuration: .init(depth: .double)) { error in error ?? pending.withLock { $0.take() } }
        let event = try #require(device.makeSharedEvent())
        let signal = QueueEventSignal(event: event, value: 1)

        let failed = try await ring.submit(signaling: [signal]) { _ in }
        await #expect(throws: RenderingError(.submissionFailed(failed.id, failure))) { _ = try await ring.awaitCompletion(failed) }
        #expect(throws: RenderingError(.ringFaulted(failed.id))) { _ = try ring.tryAcquireSlot() }
        expectNoDifference(event.signaledValue, 0)

        try await ring.recoverFromFault()
        let recovered = try await ring.submit(signaling: [signal]) { _ in }
        _ = try await ring.awaitCompletion(recovered)
        expectNoDifference(event.signaledValue, 1)
    }

    @Test func aRingTheSystemRevokesRefusesEveryLaterSubmission() async throws {
        let revoked = MTL4CommandQueueError(.accessRevoked) as NSError
        let ring = try FrameRing(device: MetalDevice.current, configuration: .init(depth: .double)) { _ in revoked }
        let submission = try await ring.submit { _ in }
        let ended = RenderingError(.submissionFailed(submission.id, revoked))
        await #expect(throws: ended) { _ = try await ring.awaitCompletion(submission) }
        await #expect(throws: ended) { _ = try await ring.submit { _ in } }
    }

    @Test func aSubmissionIsAwaitedOnItsOwnRingAlone() async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let other = try FrameRing(device: device, depth: .double)
        let submission = try await ring.submit { _ in }
        await #expect(throws: RenderingError(.unmet(.sameRing))) { _ = try await other.awaitCompletion(submission) }
        _ = try await ring.awaitCompletion(submission)
    }

    // --- [EVENTS]

    @Test func encodingWaitsForItsEventAndTheSignalFollowsItsWrites() async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let event = try #require(device.makeSharedEvent())
        let listener = MTLSharedEventListener()
        let source = try device.buffer(copying: UInt32(0x1122_3344))
        let target = try device.buffer(copying: UInt32(0))
        let (landed, landing) = AsyncStream<UInt32>.makeStream()
        event.notify(listener, atValue: 2) { _, _ in
            landing.yield(unsafe target.contents().load(as: UInt32.self))
            landing.finish()
        }
        let encoded = Mutex(false)
        let submission = Task.immediate {
            try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 1)], signaling: [QueueEventSignal(event: event, value: 2)]) { graph throws(RenderingError) in
                encoded.withLock { $0 = true }
                try graph.encode(.copy(from: source, to: target, size: 4))
            }
        }
        #expect(encoded.withLock(\.self) == false)
        unsafe source.contents().storeBytes(of: 0xA7A7_A7A7, as: UInt32.self)
        event.signaledValue = 1
        let ticket = try await submission.value
        _ = try await ring.awaitCompletion(ticket)
        let read = await landed.first { _ in true }
        expectNoDifference(read, 0xA7A7_A7A7)
    }

    @Test func anEventThatNeverArrivesIsRefusedAtItsDeadline() async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let event = try #require(device.makeSharedEvent())
        await #expect(throws: RenderingError(.dependencyTimedOut(1))) { _ = try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 1, timeout: .zero)]) { _ in } }
    }

    // --- [PASSES]

    @Test func measuredPassesKeepTheirLabelsAndOrder() async throws {
        let device = try MetalDevice.current
        let filled = try device.buffer(of: UInt8.self, count: 1 << 16)
        let copied = try device.buffer(of: UInt8.self, count: 1 << 16)
        let metrics = try await Renderer(device: device).run([.fill(filled, range: 0..<filled.length, value: 7), .copy(from: filled, to: copied, size: filled.length)], measurePasses: true)
        expectNoDifference(metrics.passTimings.map(\.label), ["Buffer fill", "Buffer copy"])
    }

    @Test(.metal4("MetalFX spatial scaling", supporting: { MTLFXSpatialScalerDescriptor.supportsMetal4FX($0) })) func aScalerReadsWhatThePassBeforeItWroteAndIsReadAfterIt() async throws {
        let device = try MetalDevice.current
        let uniform = SIMD4<UInt8>(51, 153, 204, 255)
        let source = try device.makeTexture(width: 32, height: 32) { _, _ in uniform }
        let input = try device.makeTexture(width: 32, height: 32, storageMode: .private)
        let scaled = try device.makeTexture(width: 64, height: 64, storageMode: .private)
        let readback = try device.makeTexture(width: 64, height: 64)
        _ = try await Renderer(device: device).run([.copy(from: source, to: input), .upscale(input, to: scaled), .copy(from: scaled, to: readback)])
        let pixels = try readback.texels().map { $0.snapped(to: uniform, within: 3) }
        expectNoDifference(pixels.first { $0 != uniform }, nil)
    }
}
