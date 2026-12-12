import CustomDump
import Encoding
import Foundation
import Metal
import MetalFX
@testable import Rendering
import QuartzCore
internal import ShaderLayout
internal import ShadingLayout
import Synchronization
import Tagged
import TestSupport
import Testing
internal import VectorLayout
import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let hasMetal4Device: Bool = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false

// --- [DOUBLES] -------------------------------------------------------------------------

private final class ManualTaskExecutor: TaskExecutor, SerialExecutor, Sendable {
    // --- [STATE]

    private let jobs = Mutex<[UnownedJob]>([])

    // --- [EXECUTION]

    var pendingCount: Int { jobs.withLock { queue in queue.count } }

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        jobs.withLock { queue in queue.append(unowned) }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor { unsafe UnownedSerialExecutor(ordinary: self) }

    func asUnownedTaskExecutor() -> UnownedTaskExecutor { unsafe UnownedTaskExecutor(ordinary: self) }

    func runNext() -> Bool {
        let next: UnownedJob? = jobs.withLock { queue in queue.isEmpty ? nil : queue.removeFirst() }
        guard let next else { return false }
        unsafe next.runSynchronously(isolatedTo: asUnownedSerialExecutor(), taskExecutor: asUnownedTaskExecutor())
        return true
    }

    func drain() { while runNext() {} }
}

// --- [SUITES] --------------------------------------------------------------------------

@Suite struct MetalPipelineUnitTests {
    @Test func packsAndClampsPoint16QuantizedCoordinatesAndCurveFlag() {
        let exact = Point16(x: 12_345, y: 23_456, isCurve: true)
        expectNoDifference(exact.packed, 0x5BA0_B039)
        expectNoDifference(exact.x, 12_345)
        expectNoDifference(exact.y, 23_456)
        expectNoDifference(exact.isCurve, true)

        let clamped = Point16(x: 50_000, y: 40_000, isCurve: false)
        expectNoDifference(clamped.packed, 0x7FFF_7FFF)
        expectNoDifference(clamped.x, 0x7FFF)
        expectNoDifference(clamped.y, 0x7FFF)
        expectNoDifference(clamped.isCurve, false)
    }

    @Test func splitsNonMonotonicQuadraticAtExactExtremumAndHandlesDegenerateAndSharpCurves() {
        let arch = VectorGeometry.splitQuadraticMonotonic(SIMD2<Float>(0, 0), SIMD2<Float>(10, 20), SIMD2<Float>(20, 0))
        expectNoDifference(arch.count, 2)
        let tolerance: Float = 1e-4
        let delta0X: Float = abs(arch[0].p2.x - 10)
        let delta0Y: Float = abs(arch[0].p2.y - 10)
        let delta1X: Float = abs(arch[1].p0.x - 10)
        let delta1Y: Float = abs(arch[1].p0.y - 10)
        #expect(delta0X < tolerance)
        #expect(delta0Y < tolerance)
        #expect(delta1X < tolerance)
        #expect(delta1Y < tolerance)

        let sharp = VectorGeometry.subdivideOutliner(SIMD2<Float>(0, 0), SIMD2<Float>(10, 0), SIMD2<Float>(10, 10))
        expectNoDifference(sharp.count, 2)

        let hairpin = VectorGeometry.subdivideOutliner(SIMD2<Float>(0, 0), SIMD2<Float>(20, 0), SIMD2<Float>(0, 1))
        let hairpinCount = hairpin.count
        #expect(hairpinCount >= 4)

        let smooth = VectorGeometry.subdivideOutliner(SIMD2<Float>(0, 0), SIMD2<Float>(10, 0), SIMD2<Float>(20, 1))
        expectNoDifference(smooth.count, 1)

        let degenerateQuad = VectorGeometry.subdivideOutliner(SIMD2<Float>(5, 5), SIMD2<Float>(5, 5), SIMD2<Float>(5, 5))
        expectNoDifference(degenerateQuad.count, 0)

        let nonFinite = VectorGeometry.splitQuadraticMonotonic(SIMD2<Float>(.nan, 0), SIMD2<Float>(10, 10), SIMD2<Float>(20, 0))
        expectNoDifference(nonFinite.count, 0)

        let degenerateScene = VectorGeometry.buildScene(
            paths: [
                VectorPath(segments: [.line(SIMD2<Float>(4, 4), SIMD2<Float>(4, 4)), .line(SIMD2<Float>(.infinity, 0), SIMD2<Float>(10, 10))], fillColor: SIMD4<Float>(1, 0, 0, 1)),
                VectorPath(segments: [.cubic(SIMD2<Float>(0, 0), SIMD2<Float>(0, 80), SIMD2<Float>(80, -80), SIMD2<Float>(80, 0))], fillColor: SIMD4<Float>(0, 1, 0, 1))
            ], viewportWidth: 128, viewportHeight: 128)
        expectNoDifference(degenerateScene.primitives.count, 1)
        #expect(degenerateScene.primitives[0].quadCount >= 2)
    }

    @Test func deduplicatesIdenticalVectorGeometryAndNormalizesZeroSignedBoundsInXXH64() {
        let triangle = VectorPath(
            segments: [.line(SIMD2<Float>(8, 8), SIMD2<Float>(56, 8)), .line(SIMD2<Float>(56, 8), SIMD2<Float>(32, 56)), .line(SIMD2<Float>(32, 56), SIMD2<Float>(8, 8))],
            fillColor: SIMD4<Float>(1, 0, 0, 1))
        let shiftedTint = VectorPath(
            segments: [.line(SIMD2<Float>(18, 18), SIMD2<Float>(66, 18)), .line(SIMD2<Float>(66, 18), SIMD2<Float>(42, 66)), .line(SIMD2<Float>(42, 66), SIMD2<Float>(18, 18))],
            fillColor: SIMD4<Float>(0, 1, 0, 1))
        let scene = VectorGeometry.buildScene(paths: [triangle, shiftedTint], viewportWidth: 64, viewportHeight: 64)
        expectNoDifference(scene.primitives.count, 2)
        expectNoDifference(scene.deduplicatedGeometryCount, 1)
        expectNoDifference(scene.primitives[0].moleculeOffset, scene.primitives[1].moleculeOffset)
        expectNoDifference(scene.primitives[0].quadCount, 3)

        let a = [Point16(x: 10, y: 20, isCurve: false), Point16(x: 30, y: 40, isCurve: false)]
        let b = [Point16(x: 10, y: 20, isCurve: true), Point16(x: 30, y: 40, isCurve: false)]
        #expect(VectorGeometry.contentDigest(a, bounds: SIMD4<Float>(0, 0, 64, 64)) != VectorGeometry.contentDigest(b, bounds: SIMD4<Float>(0, 0, 64, 64)))
        expectNoDifference(VectorGeometry.contentDigest(a, bounds: SIMD4<Float>(-0.0, 0.0, 64, 64)), VectorGeometry.contentDigest(a, bounds: SIMD4<Float>(0.0, -0.0, 64, 64)))

        let parallelPaths: [VectorPath] = (0..<24).map { index in
            let dx = Float((index % 6) * 10)
            let dy = Float((index / 6) * 10)
            let shift = SIMD2<Float>(dx, dy)
            let scale: Float = index.isMultiple(of: 2) ? 1 : 1.5
            return VectorPath(
                segments: [
                    .line(shift + SIMD2<Float>(0, 0), shift + SIMD2<Float>(12 * scale, 0)), .line(shift + SIMD2<Float>(12 * scale, 0), shift + SIMD2<Float>(6 * scale, 12 * scale)),
                    .line(shift + SIMD2<Float>(6 * scale, 12 * scale), shift + SIMD2<Float>(0, 0))
                ], fillColor: SIMD4<Float>(1, Float(index) / 24, 0, 1))
        }
        let parallelScene = VectorGeometry.buildScene(paths: parallelPaths, viewportWidth: 256, viewportHeight: 256)
        expectNoDifference(parallelScene.primitives.count, 24)
        expectNoDifference(parallelScene.deduplicatedGeometryCount, 2)
        expectNoDifference(parallelScene.primitives[0].moleculeOffset, parallelScene.primitives[2].moleculeOffset)
        expectNoDifference(parallelScene.primitives[1].moleculeOffset, parallelScene.primitives[3].moleculeOffset)
    }

    @Test func deduplicatesAdjacentAndZeroTimestampsAndComputesDuration() {
        let rawTicks: [UInt64] = [0, 100, 100, 250, 0, 250, 410, 410]
        var payload = Data(count: rawTicks.count * MemoryLayout<UInt64>.stride)
        var bytes = payload.mutableBytes
        for (index, tick) in rawTicks.enumerated() { bytes.storeBytes(of: tick, toByteOffset: index * MemoryLayout<UInt64>.stride, as: UInt64.self, .littleEndian) }
        expectNoDifference(TimestampPrimer.deduplicatedTicks(from: payload), [100, 250, 410])

        let sample = TimestampSample(startTicks: 1_000, endTicks: 25_001_000)
        expectNoDifference(sample.elapsedTicks, 25_000_000)
        expectNoDifference(sample.duration(timestampFrequency: 1_000_000_000), .milliseconds(25))
        expectNoDifference(TimestampSample(startTicks: 20, endTicks: 10).duration(timestampFrequency: 1_000), nil)
    }
}

@Suite(.enabled(if: hasMetal4Device), .serialized) struct MetalPipelineHardwareTests {
    @Test func reflectsShaderLayoutsAcrossComputeKernels() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)

        let clearGlass = try await pipelineLibrary.reflectComputeBindings(functionName: "clear_glass_effect")
        let clearUniforms = try BufferBindingContract(in: clearGlass, index: 0)
        expectNoDifference(clearUniforms.dataSize, 96)
        expectNoDifference(clearUniforms.memberOffsets["feather"], 64)

        let liquidLens = try await pipelineLibrary.reflectComputeBindings(functionName: "liquid_lens_effect")
        let lensUniforms = try BufferBindingContract(in: liquidLens, index: 0)
        expectNoDifference(lensUniforms.dataSize, 96)
        expectNoDifference(lensUniforms.memberOffsets["corner_radius"], 64)

        let vectorResolve = try await pipelineLibrary.reflectComputeBindings(functionName: "vector_resolve_compute")
        let tileUniforms = try BufferBindingContract(in: vectorResolve, index: 0)
        let primitiveStruct = try BufferBindingContract(in: vectorResolve, index: 1)
        expectNoDifference(tileUniforms.dataSize, 32)
        expectNoDifference(primitiveStruct.dataSize, 64)
        let clipSpan = try BufferBindingContract(in: vectorResolve, index: 5)
        let clipGeometry = try BufferBindingContract(in: vectorResolve, index: 6)
        expectNoDifference(clipSpan.dataSize, 8)
        expectNoDifference(clipSpan.memberOffsets, ["offset": 0, "count": 4])
        expectNoDifference(clipGeometry.dataSize, 32)
        expectNoDifference(clipGeometry.memberOffsets["molecule_offset"], 16)
        expectNoDifference(clipGeometry.memberOffsets["opacity"], 28)
    }

    @Test func scratchArenaAlignsNonPowerOfTwoGrowsAndResetsWithoutShrinking() throws {
        let oracle = try MetalOracleHarness()
        var arena = ScratchArena(device: oracle.device, initialCapacity: 4_096)

        let first = try arena.allocate(SIMD4<Float>(1, 2, 3, 4))
        expectNoDifference(first.byteCount, 16)
        expectNoDifference(first.gpuAddress % 16, 0)

        let second = try arena.allocate(UInt32(42), alignment: 24)
        expectNoDifference(second.gpuAddress % 32, 0)
        #expect(second.gpuAddress >= first.gpuAddress + 16)

        let largePayload = [SIMD4<Float>](repeating: SIMD4<Float>(1, 0, 0, 1), count: 512)
        let largeSlice = try arena.allocate(largePayload.span)
        expectNoDifference(largeSlice.byteCount, 8_192)
        let slabCountAfterGrowth = arena.buffers.count
        #expect(slabCountAfterGrowth >= 2)

        arena.reset()
        let reused = try arena.allocate(SIMD4<Float>(5, 6, 7, 8))
        expectNoDifference(reused.gpuAddress, first.gpuAddress)
        expectNoDifference(arena.buffers.count, slabCountAfterGrowth)

        let unregistered = arena.consumeUnregisteredBuffers()
        expectNoDifference(unregistered.count, slabCountAfterGrowth)
        expectNoDifference(arena.consumeUnregisteredBuffers().isEmpty, true)
        arena.reset()
        let evicted = arena.trimUnusedSlabs(afterIdleFrames: 1)
        let remainingSlabs = arena.buffers.count
        #expect(!evicted.isEmpty)
        #expect(remainingSlabs < slabCountAfterGrowth)
    }

    @Test func residencyLedgerEnforces32SetLimitWithLRUEvictionAndDeadOwnerSweep() throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let sharedTexture = try oracle.makeTexture(width: 16, height: 16)
        var pool = ArgumentTablePool(device: oracle.device)
        var tableResidency = RecordingResidency()
        let firstTable = try pool.acquire(residency: &tableResidency, buffers: [.address(0), .address(0)], textures: [sharedTexture, nil])
        pool.reset()
        let recycledTable = try pool.acquire(residency: &tableResidency, buffers: [.address(0), .address(0)], textures: [nil, sharedTexture])
        #expect(firstTable === recycledTable)
        pool.reset()

        let memorylessDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 16, height: 16, mipmapped: false)
        memorylessDescriptor.storageMode = .memoryless
        memorylessDescriptor.usage = .renderTarget
        let memorylessTexture = try #require(oracle.device.makeTexture(descriptor: memorylessDescriptor))

        var recorder = RecordingResidency()
        recorder.retain(sharedTexture)
        recorder.retain(sharedTexture)
        recorder.retain(memorylessTexture)
        let retentions = recorder.finalize()
        expectNoDifference(retentions.allocations.count, 1)
        expectNoDifference(retentions.memorylessTextures.count, 1)
        ring.residency.acquireTransient(retentions.allocations)
        ring.residency.retireTransient(retentions.allocations)
        ring.residency.flushPendingTransientReleases()

        let layers: [CAMetalLayer] = (0..<36).map { _ in
            let layer = CAMetalLayer()
            layer.device = oracle.device
            return layer
        }
        for layer in layers {
            try ring.residency.attachLayer(layer, to: ring.commandQueue)
            #expect(ring.residency.activeQueueSetCount <= ResidencyLedger.maximumQueueResidencySets)
        }
        expectNoDifference(ring.residency.activeQueueSetCount, ResidencyLedger.maximumQueueResidencySets)

        ring.residency.detachLayer(layers[35], from: ring.commandQueue)
        expectNoDifference(ring.residency.activeQueueSetCount, ResidencyLedger.maximumQueueResidencySets - 1)

        for layer in layers.dropLast() { ring.residency.detachLayer(layer, from: ring.commandQueue) }
        expectNoDifference(ring.residency.activeQueueSetCount, 2)

        do {
            final class SurfaceOwner {}
            let host = SurfaceOwner()
            let descriptor = MTLResidencySetDescriptor()
            descriptor.label = "ScopedOwnerSet"
            descriptor.initialCapacity = 1
            let scopedSet = try oracle.device.makeResidencySet(descriptor: descriptor)
            try ring.residency.attachSet(scopedSet, to: ring.commandQueue, owner: host, evictable: false)
            expectNoDifference(ring.residency.activeQueueSetCount, 3)
        }
        let replacementLayer = CAMetalLayer()
        replacementLayer.device = oracle.device
        try ring.residency.attachLayer(replacementLayer, to: ring.commandQueue)
        expectNoDifference(ring.residency.activeQueueSetCount, 3)
        ring.residency.detachLayer(replacementLayer, from: ring.commandQueue)

        var pinnedSets: [any MTLResidencySet] = []
        for index in 0..<30 {
            let descriptor = MTLResidencySetDescriptor()
            descriptor.label = "Pinned.\(index)"
            descriptor.initialCapacity = 1
            let set = try oracle.device.makeResidencySet(descriptor: descriptor)
            try ring.residency.attachSet(set, to: ring.commandQueue, evictable: false)
            pinnedSets.append(set)
        }
        expectNoDifference(ring.residency.activeQueueSetCount, ResidencyLedger.maximumQueueResidencySets)

        let overflowLayer = CAMetalLayer()
        overflowLayer.device = oracle.device
        #expect(throws: DomainError<MetalPipelineReason>(subject: "ResidencyLedger", reason: .invalidPassUsage("MTL4CommandQueue residency set limit (32) exceeded"))) {
            try ring.residency.attachLayer(overflowLayer, to: ring.commandQueue)
        }
        for set in pinnedSets { ring.residency.detachSet(set, from: ring.commandQueue) }
        expectNoDifference(ring.residency.activeQueueSetCount, 2)
    }

    @Test func frameRingHandlesTripleBufferContentionCancellationAndFaultRecovery() async throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device, depth: .triple)

        let slot0 = try await ring.acquireSlot()
        let slot1 = try await ring.acquireSlot()
        let slot2 = try await ring.acquireSlot()
        #expect(try ring.tryAcquireSlot() == nil)

        let executor = ManualTaskExecutor()
        let (grants, grantContinuation) = AsyncStream<Int>.makeStream()
        let waiters = (0..<3).map { marker in
            let waiter = Task<Result<Int, DomainError<MetalPipelineReason>>, Never>(executorPreference: executor) {
                do throws(DomainError<MetalPipelineReason>) {
                    let slot = try await ring.acquireSlot()
                    let index = slot.index
                    grantContinuation.yield(marker)
                    ring.releaseUnusedSlot(slot)
                    return .success(index)
                } catch { return .failure(error) }
            }
            executor.drain()
            return waiter
        }

        ring.releaseUnusedSlot(slot0)
        #expect(try ring.tryAcquireSlot() == nil, "A slot reserved for the oldest waiter cannot be stolen")
        waiters[0].cancel()
        executor.drain()
        let cancelledOutcome = await waiters[0].value
        #expect(throws: DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .cancelled)) { _ = try cancelledOutcome.get() }
        let firstGrant = try await waiters[1].value.get()
        let secondGrant = try await waiters[2].value.get()
        expectNoDifference([firstGrant, secondGrant], [0, 0])
        grantContinuation.finish()
        var grantOrder = grants.makeAsyncIterator()
        let grantedFirst = await grantOrder.next()
        let grantedSecond = await grantOrder.next()
        let grantedThird = await grantOrder.next()
        expectNoDifference(grantedFirst, 1)
        expectNoDifference(grantedSecond, 2)
        expectNoDifference(grantedThird, nil)
        ring.releaseUnusedSlot(slot1)
        ring.releaseUnusedSlot(slot2)

        let faultTicket = try await ring.submit(label: "SimulatedFaultCheck") { _ in }
        let healthyMetrics = try await ring.awaitCompletion(faultTicket)
        expectNoDifference(healthyMetrics.error, nil)

        let gate = try #require(oracle.device.makeSharedEvent())
        let drained = try #require(oracle.device.makeSharedEvent())
        let secondTicket = try await ring.submit(label: "FaultQuarantineCheck", waitingFor: [QueueEventWait(event: gate, value: 1)], signaling: [QueueEventSignal(event: drained, value: 1)]) { _ in }
        let syntheticError = NSError(domain: "MetalPipelineTest", code: 42)
        ring.recordFeedback(ticket: secondTicket.id, gpuStartTime: 1, gpuEndTime: 2, error: syntheticError)
        gate.signaledValue = 1

        await #expect(throws: DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .submissionFailed(secondTicket.id, syntheticError))) { _ = try await ring.awaitCompletion(secondTicket) }
        expectNoDifference(ring.faultedSubmissionID, secondTicket.id)
        #expect(throws: DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .ringFaulted(secondTicket.id))) { _ = try ring.tryAcquireSlot() }

        await drained.valueSignaled(1)
        try await ring.recoverFromFault()
        expectNoDifference(ring.faultedSubmissionID, nil)

        let recoveredTicket = try await ring.submit(label: "PostRecovery") { _ in }
        let recoveredMetrics = try await ring.awaitCompletion(recoveredTicket)
        expectNoDifference(recoveredMetrics.error, nil)

        let otherRing = try FrameRing(device: oracle.device)
        await #expect(throws: DomainError<MetalPipelineReason>(subject: "FrameRing", reason: .invalidPassUsage("Submission belongs to another ring"))) {
            _ = try await otherRing.awaitCompletion(recoveredTicket)
        }
    }

    @Test func queueHandoffWaitsBeforeReadingAndSignalsOnlyAfterGPUWrites() async throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device)
        let event = try #require(oracle.device.makeSharedEvent())
        let producerQueue = try #require(oracle.device.makeCommandQueue())
        let source = try oracle.makeBuffer(copying: UInt32(0x1122_3344))
        let destination = try oracle.makeBuffer(copying: UInt32(0))
        let readback = try oracle.makeBuffer(copying: UInt32(0))

        let ticket = try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 1)], signaling: [QueueEventSignal(event: event, value: 2)]) {
            graph throws(DomainError<MetalPipelineReason>) in try graph.computePass { pass in pass.copy(from: source, sourceOffset: 0, to: destination, destinationOffset: 0, size: 4) }
        }

        let producer = try #require(producerQueue.makeCommandBuffer())
        let writer = try #require(producer.makeBlitCommandEncoder())
        writer.fill(buffer: source, range: 0..<4, value: 0xA7)
        writer.endEncoding()
        producer.encodeSignalEvent(event, value: 1)
        producer.commit()

        let consumer = try #require(producerQueue.makeCommandBuffer())
        consumer.encodeWaitForEvent(event, value: 2)
        let reader = try #require(consumer.makeBlitCommandEncoder())
        reader.copy(from: destination, sourceOffset: 0, to: readback, destinationOffset: 0, size: 4)
        reader.endEncoding()
        let (completion, completed) = AsyncStream<Void>.makeStream()
        consumer.addCompletedHandler { _ in
            completed.yield(())
            completed.finish()
        }
        consumer.commit()
        _ = try await ring.awaitCompletion(ticket)
        let signaled = event.signaledValue
        expectNoDifference(signaled, 2)
        if signaled < 2 { event.signaledValue = 2 }
        var completionIterator = completion.makeAsyncIterator()
        _ = await completionIterator.next()
        expectNoDifference(consumer.status, .completed)
        expectNoDifference(unsafe readback.contents().load(as: UInt32.self), 0xA7A7_A7A7)
    }

    @Test func frameRingExecutesVectorComputeAndCrossPassWARBarriersAndRejectsTBDRFragmentIntraPassBarrier() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let vectorPipeline = try await pipelineLibrary.computePipeline(functionName: "vector_resolve_compute")
        let primer = try await pipelineLibrary.makeTimestampPrimer()
        let heapPool = CounterHeapPool(device: oracle.device)
        let counterHeap = try heapPool.acquire()
        defer { heapPool.release(counterHeap) }

        let targetTexture = try oracle.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm, usage: [.shaderRead, .shaderWrite])
        let rectPath = VectorPath(
            segments: [
                .line(SIMD2<Float>(8, 16), SIMD2<Float>(24, 16)), .line(SIMD2<Float>(24, 16), SIMD2<Float>(24, 48)), .line(SIMD2<Float>(24, 48), SIMD2<Float>(8, 48)),
                .line(SIMD2<Float>(8, 48), SIMD2<Float>(8, 16)), .line(SIMD2<Float>(40, 8), SIMD2<Float>(56, 8)), .line(SIMD2<Float>(56, 8), SIMD2<Float>(56, 40)),
                .line(SIMD2<Float>(56, 40), SIMD2<Float>(40, 40)), .line(SIMD2<Float>(40, 40), SIMD2<Float>(40, 8))
            ], fillColor: SIMD4<Float>(1, 0, 0, 1))
        let scene = VectorGeometry.buildScene(paths: [rectPath], viewportWidth: 64, viewportHeight: 64)
        let sceneBuffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: pipelineLibrary)

        let submission = try await ring.submit(label: "VectorComputeTest") { graph throws(DomainError<MetalPipelineReason>) in
            let table = try sceneBuffers.bindResolve(output: targetTexture, into: &graph)
            try graph.computePass(label: "WarmReadPass", usages: [PassResourceUsage(resource: targetTexture, access: .read(stages: .dispatch))]) { pass in
                primer.prime(pass.encoder)
                pass.writeTimestamp(counterHeap: counterHeap, index: 0)
            }
            try graph.computePass(label: "VectorPass", usages: [PassResourceUsage(resource: targetTexture, access: .write(stages: .dispatch))]) { pass in
                pass.setComputePipelineState(vectorPipeline)
                pass.setArgumentTable(table)
                pass.dispatchThreads(MTLSize(width: 64, height: 64, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                pass.writeTimestamp(counterHeap: counterHeap, index: 1)
            }
        }
        let metrics = try await ring.awaitCompletion(submission)
        expectNoDifference(metrics.error, nil)
        #expect(metrics.gpuEndTime >= metrics.gpuStartTime)

        let resolvedData = try counterHeap.resolveCounterRange(0..<2)
        let resolved = try #require(resolvedData)
        let ticks = TimestampPrimer.deduplicatedTicks(from: resolved)
        #expect(!ticks.isEmpty)

        let texels = MetalOracleHarness.readTexels(from: targetTexture)
        let centerIndex = (32 * 64 + 16) * 4
        let gapIndex = (10 * 64 + 32) * 4
        let secondIndex = (32 * 64 + 48) * 4
        let cornerIndex = (4 * 64 + 4) * 4
        #expect(texels[centerIndex] >= 250)
        #expect(texels[centerIndex + 1] <= 5)
        #expect(texels[centerIndex + 3] >= 250)
        expectNoDifference(texels[cornerIndex + 3], 0)
        expectNoDifference(texels[gapIndex + 3], 0)
        #expect(texels[secondIndex] >= 250)
        #expect(texels[secondIndex + 3] >= 250)

        let renderTargetTexture = try oracle.makeTexture(width: 16, height: 16, pixelFormat: .rgba8Unorm, usage: [.renderTarget])
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = renderTargetTexture
        descriptor.colorAttachments[0].loadAction = .dontCare
        descriptor.colorAttachments[0].storeAction = .dontCare
        await #expect(throws: DomainError<MetalPipelineReason>(subject: "RenderPassScope", reason: .invalidPassUsage("TBDR forbids .fragment or .tile in afterEncoderStages"))) {
            _ = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in
                try graph.renderPass(descriptor: descriptor) { pass throws(DomainError<MetalPipelineReason>) in try pass.barrier(afterEncoderStages: .fragment, beforeEncoderStages: .fragment) }
            }
        }
        expectNoDifference(ring.inFlightCount, 0)
    }

    @Test func vectorResolveMatchesEvenOddHoleAndNestedClipWithMultiplyAcrossPartialTiles() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary(device: oracle.device)
        let ring = try FrameRing(device: oracle.device)
        let pipeline = try await library.computePipeline(functionName: "vector_resolve_compute")
        let width = 43
        let height = 29
        let scene = VectorGeometry.buildScene(
            paths: [
                VectorPath(segments: rectangleSegments(x: 2, y: 2, width: 33, height: 23), fillColor: SIMD4(0.8, 0.5, 0.25, 1)),
                VectorPath(
                    segments: rectangleSegments(x: 4, y: 3, width: 29, height: 21) + rectangleSegments(x: 12, y: 8, width: 9, height: 8), fillColor: SIMD4(0.25, 0.8, 0.5, 1), fillRule: .evenOdd,
                    blendMode: .multiply,
                    clips: [
                        VectorClip(segments: rectangleSegments(x: 6, y: 4, width: 23, height: 18), opacity: 0.5),
                        VectorClip(segments: rectangleSegments(x: 9, y: 6, width: 18, height: 14), opacity: 0.5)
                    ])
            ], viewportWidth: UInt32(width), viewportHeight: UInt32(height), tileSize: 8)
        let buffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
        let texture = try oracle.makeTexture(width: width, height: height, usage: [.shaderRead, .shaderWrite])
        let ticket = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in
            let table = try buffers.bindResolve(output: texture, into: &graph)
            try graph.computePass { pass in
                pass.setComputePipelineState(pipeline)
                pass.setArgumentTable(table)
                pass.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            }
        }
        _ = try await ring.awaitCompletion(ticket)
        let actual = MetalOracleHarness.readTexels(from: texture)
        let expected: [UInt8] = (0..<(width * height)).flatMap { index -> [UInt8] in
            let x = index % width
            let y = index / width
            let backdrop = (2..<35).contains(x) && (2..<25).contains(y)
            let clipIntersection = (9..<27).contains(x) && (6..<20).contains(y)
            let hole = (12..<21).contains(x) && (8..<16).contains(y)
            return if !backdrop { [0, 0, 0, 0] } else if clipIntersection, !hole { [166, 121, 56, 255] } else { [204, 128, 64, 255] }
        }
        let maxError = zip(actual, expected).map { actualChannel, expectedChannel in abs(Int(actualChannel) - Int(expectedChannel)) }.max() ?? Int.max
        #expect(maxError <= 2, "Nested 50% clips multiply to 25% coverage; source-over multiply changes only the clipped non-hole pixels")

        let renderTarget = try oracle.makeTexture(width: width, height: height, usage: .renderTarget)
        let renderer = try Renderer.shared(for: oracle.device)
        _ = try await renderer.run { Pass.vector(scene, into: renderTarget) }
        let raster = MetalOracleHarness.readTexels(from: renderTarget)
        let rasterError = zip(raster, expected).map { actualChannel, expectedChannel in abs(Int(actualChannel) - Int(expectedChannel)) }.max() ?? Int.max
        #expect(rasterError <= 2, "The framebuffer-fetch pass resolves the same clipped, blended vector scene")
    }

    @Test(.temporaryDirectory) func pipelineLibraryCoalescesConcurrentCompilationsSeparatesIndirectKeyAndSerializesArchive() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library, captureBinariesForArchive: true)

        let concurrentCompute = try await withThrowingTaskGroup(of: (any MTLComputePipelineState).self) { group in
            for _ in 0..<8 { group.addTask { try await pipelineLibrary.computePipeline(functionName: "clear_glass_effect") } }
            var collected: [any MTLComputePipelineState] = []
            for try await state in group { collected.append(state) }
            return collected
        }
        expectNoDifference(concurrentCompute.count, 8)
        let firstCompute = concurrentCompute[0]
        for state in concurrentCompute { #expect(state === firstCompute) }

        let directParticles = try await pipelineLibrary.computePipeline(functionName: "particle_step", supportIndirectCommandBuffers: false)
        let indirectParticles = try await pipelineLibrary.computePipeline(functionName: "particle_step", supportIndirectCommandBuffers: true)
        #expect(directParticles !== indirectParticles)

        let concurrentRender = try await withThrowingTaskGroup(of: (any MTLRenderPipelineState).self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await pipelineLibrary.renderPipeline(
                        vertexFunction: "radial_menu_vertex", fragmentFunction: "radial_menu_fragment", colorPixelFormats: [.bgra8Unorm], blendModes: [.premultipliedAlpha], unspecialized: true)
                }
            }
            var collected: [any MTLRenderPipelineState] = []
            for try await state in group { collected.append(state) }
            return collected
        }
        expectNoDifference(concurrentRender.count, 8)
        let unspecialized = concurrentRender[0]
        for state in concurrentRender { #expect(state === unspecialized) }

        let specializedDescriptor = MTL4RenderPipelineDescriptor()
        let attachment = try #require(specializedDescriptor.colorAttachments[0])
        attachment.pixelFormat = .bgra8Unorm
        attachment.blendingState = .enabled
        attachment.sourceRGBBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.rgbBlendOperation = .add
        let specialized = try await pipelineLibrary.specializeRenderPipeline(unspecialized, descriptor: specializedDescriptor)
        let repeatedDescriptor = MTL4RenderPipelineDescriptor()
        let repeatedAttachment = try #require(repeatedDescriptor.colorAttachments[0])
        repeatedAttachment.pixelFormat = .bgra8Unorm
        repeatedAttachment.blendingState = .enabled
        repeatedAttachment.sourceRGBBlendFactor = .one
        repeatedAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        repeatedAttachment.rgbBlendOperation = .add
        let specializedCached = try await pipelineLibrary.specializeRenderPipeline(unspecialized, descriptor: repeatedDescriptor)
        #expect(specialized.device === oracle.device)
        #expect(specialized === specializedCached)

        let additiveRender = try await pipelineLibrary.renderPipeline(
            vertexFunction: "radial_menu_vertex", fragmentFunction: "radial_menu_fragment", colorPixelFormats: [.bgra8Unorm], blendModes: [.additive], writeMasks: [.red, .all])
        let maxBlendRender = try await pipelineLibrary.renderPipeline(
            vertexFunction: "radial_menu_vertex", fragmentFunction: "radial_menu_fragment", colorPixelFormats: [.bgra8Unorm], blendModes: [.max])
        #expect(additiveRender !== maxBlendRender)

        await #expect(throws: DomainError<MetalPipelineReason>(subject: "missing_kernel", reason: .functionNotFound("missing_kernel"))) {
            _ = try await pipelineLibrary.computePipeline(functionName: "missing_kernel")
        }
        await #expect(throws: DomainError<MetalPipelineReason>(subject: "missing_ml", reason: .functionNotFound("missing_ml"))) {
            _ = try await pipelineLibrary.machineLearningPipeline(functionName: "missing_ml")
        }

        let archiveURL = try #require(TemporaryDirectory.current).appending(path: "captured.metallib")
        try await pipelineLibrary.serializeArchive(to: archiveURL)
        #expect(FileManager.default.fileExists(atPath: archiveURL.path(percentEncoded: false)))
        if ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] != "1" {
            let archiveReader = try PipelineLibrary(device: oracle.device, library: library)
            try await archiveReader.loadArchive(at: archiveURL)
            let reloadedCompute = try await archiveReader.computePipeline(functionName: "clear_glass_effect")
            #expect(reloadedCompute.device === oracle.device)
        }
    }

    @Test func counterHeapPoolRejectsDoubleReleaseAtHardwareCap() throws {
        let oracle = try MetalOracleHarness()
        let pool = CounterHeapPool(device: oracle.device)
        var acquired: [any MTL4CounterHeap] = []
        for _ in 0..<CounterHeapPool.maxLiveHeaps { acquired.append(try pool.acquire()) }
        expectNoDifference(pool.liveCount, CounterHeapPool.maxLiveHeaps)
        #expect(throws: DomainError<MetalPipelineReason>.self) { _ = try pool.acquire() }
        let popped = acquired.popLast()
        let first = try #require(popped)
        pool.release(first)
        pool.release(first)
        let recycled = try pool.acquire()
        #expect(recycled === first)
        #expect(throws: DomainError<MetalPipelineReason>.self) { _ = try pool.acquire() }
        pool.release(recycled)
        for heap in acquired { pool.release(heap) }
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice().map(MTLFXSpatialScalerDescriptor.supportsMetal4FX) ?? false)) func metalFXReadsNewInputAndMakesScaledPixelsVisibleToNextPass() async throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device)
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.colorTextureFormat = .rgba8Unorm
        descriptor.outputTextureFormat = .rgba8Unorm
        descriptor.inputWidth = 32
        descriptor.inputHeight = 32
        descriptor.outputWidth = 64
        descriptor.outputHeight = 64
        descriptor.colorProcessingMode = .linear
        let compiler = try oracle.device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        let scaler = try #require(descriptor.makeSpatialScaler(device: oracle.device, compiler: compiler))

        let source = try oracle.makeTexture(width: 32, height: 32, usage: .shaderRead) { _, _ in SIMD4<UInt8>(51, 153, 204, 255) }
        let inputDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 32, height: 32, mipmapped: false)
        inputDescriptor.storageMode = .private
        inputDescriptor.usage = scaler.colorTextureUsage
        let input = try #require(oracle.device.makeTexture(descriptor: inputDescriptor))
        let outputDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 64, height: 64, mipmapped: false)
        outputDescriptor.storageMode = .private
        outputDescriptor.usage = scaler.outputTextureUsage
        let output = try #require(oracle.device.makeTexture(descriptor: outputDescriptor))
        let readback = try oracle.makeTexture(width: 64, height: 64, usage: [.shaderRead, .shaderWrite])

        scaler.colorTexture = input
        scaler.outputTexture = output
        scaler.inputContentWidth = 32
        scaler.inputContentHeight = 32

        let ticket = try await ring.submit { graph throws(DomainError<MetalPipelineReason>) in
            graph.residency.retain(input)
            graph.residency.retain(output)
            try graph.computePass(usages: [PassResourceUsage(resource: input, access: .write(stages: .blit))]) { pass in pass.copy(from: source, to: input) }
            try graph.encode(scaler)
            try graph.computePass(usages: [PassResourceUsage(resource: output, access: .read(stages: .blit))]) { pass in pass.copy(from: output, to: readback) }
        }
        _ = try await ring.awaitCompletion(ticket)
        let pixels = MetalOracleHarness.readTexels(from: readback)
        let expected: [UInt8] = [51, 153, 204, 255]
        let channelError = pixels.enumerated().map { index, value in abs(Int(value) - Int(expected[index % 4])) }.max() ?? Int.max
        #expect(channelError <= 3, "A uniform input is invariant under linear spatial upscaling")
    }

    @Test func windowProxyDissolveAtProgressOneLeavesZeroGhostTail() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex", fragmentFunction: "window_proxy_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])

        let width = 64
        let height = 64
        let sourceTexture = try oracle.makeTexture(width: width, height: height, usage: .shaderRead) { _, _ in SIMD4<UInt8>(255, 128, 64, 255) }
        let uniforms = WindowProxyUniforms(
            viewport: makeOverlayViewport(width: width, height: height), rimColor: SIMD4<Float>(1, 1, 1, 1), shadowColor: SIMD4<Float>(0, 0, 0, 1), burnColor: SIMD4<Float>(1, 0.5, 0, 1),
            shadowFeather: 6, rimWidth: 2, hdrBoost: 0, burnEmberWidth: 1.5, shadowOffset: SIMD2<Float>(0, 2), mode: .dissolve, flags: [])

        let visibleTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let startInstance = WindowProxyInstance(
            bounds: SIMD4<Float>(8, 8, 48, 48), targetBounds: SIMD4<Float>(8, 8, 48, 48), uvBounds: SIMD4<Float>(0, 0, 1, 1), cornerRadii: SIMD4<Float>(4, 4, 4, 4), progress: 0, opacity: 1,
            pixelBlockSize: 4, edgePeekExtent: 12, feather: 0.2, shadowPad: 8, edge: .bottom, flags: WindowProxyFlags(rawValue: 3))
        try await renderOverlay(ring: ring, pipeline: pipeline, target: visibleTarget, uniforms: uniforms, instances: [startInstance], texture: sourceTexture, vertexCount: 4, instanceCount: 1)
        let visibleTexels = MetalOracleHarness.readTexels(from: visibleTarget)
        let centerOffset = (32 * width + 32) * 4
        #expect(visibleTexels[centerOffset] >= 245)
        #expect(visibleTexels[centerOffset + 3] >= 250)

        for mode: ShaderWindowProxyMode in [.dissolve, .burn, .wipe, .circle, .edgePeek] {
            let dissolvedTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            var modeUniforms = uniforms
            modeUniforms.mode = mode
            var endInstance = startInstance
            endInstance.progress = 1
            try await renderOverlay(ring: ring, pipeline: pipeline, target: dissolvedTarget, uniforms: modeUniforms, instances: [endInstance], texture: sourceTexture, vertexCount: 4, instanceCount: 1)
            let dissolvedTexels = MetalOracleHarness.readTexels(from: dissolvedTarget)
            let hasGhost: Bool = dissolvedTexels.contains { channel in channel != 0 }
            #expect(!hasGhost, "Expected zero ghost tail at progress == 1.0 for mode \(mode)")
        }

        let midBurnTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let burnUniforms = WindowProxyUniforms(
            viewport: uniforms.viewport, rimColor: uniforms.rimColor, shadowColor: uniforms.shadowColor, burnColor: SIMD4<Float>(0, 1, 0, 1), shadowFeather: uniforms.shadowFeather,
            rimWidth: uniforms.rimWidth, hdrBoost: uniforms.hdrBoost, burnEmberWidth: uniforms.burnEmberWidth, shadowOffset: uniforms.shadowOffset, mode: .burn, flags: uniforms.flags)
        var midBurnInstance = startInstance
        midBurnInstance.progress = 0.5
        try await renderOverlay(
            ring: ring, pipeline: pipeline, target: midBurnTarget, uniforms: burnUniforms, instances: [midBurnInstance],
            texture: try oracle.makeTexture(width: width, height: height, usage: .shaderRead) { _, _ in SIMD4<UInt8>(0, 0, 0, 255) }, vertexCount: 4, instanceCount: 1)
        let burnTexels = MetalOracleHarness.readTexels(from: midBurnTarget)
        let hasGreenEmber: Bool = stride(from: 0, to: burnTexels.count, by: 4).contains { base in burnTexels[base + 1] > 20 && burnTexels[base + 3] > 20 }
        #expect(hasGreenEmber, "Expected burn ember band to render burnColor with hdrBoost == 0")
    }

    @Test func radialMenuMatchesClockwiseFromNorthSectorHighlightParity() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "radial_menu_vertex", fragmentFunction: "radial_menu_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])

        let width = 64
        let height = 64
        let center = SIMD2<Float>(32, 32)
        let segmentCount: UInt32 = 32
        let vertexCount = Int(segmentCount + 1) * 2
        let sectorHalfCos = cos(Float.pi / 8)

        let directions: [(label: String, pointer: SIMD2<Float>, axis: SIMD2<Float>)] = [
            ("North", SIMD2<Float>(32, 14), SIMD2<Float>(0, -1)), ("East", SIMD2<Float>(50, 32), SIMD2<Float>(1, 0)), ("South", SIMD2<Float>(32, 50), SIMD2<Float>(0, 1)),
            ("West", SIMD2<Float>(14, 32), SIMD2<Float>(-1, 0))
        ]

        for entry in directions {
            let uniforms = RadialMenuUniforms(
                viewport: makeOverlayViewport(width: width, height: height), primaryColor: SIMD4<Float>(0, 1, 0, 1), secondaryColor: SIMD4<Float>(0, 0, 1, 1), borderColor: SIMD4<Float>(0, 0, 0, 0),
                glowColor: SIMD4<Float>(0, 0, 0, 0), center: center, pointer: entry.pointer, sectorAxis: entry.axis, sectorCosine: sectorHalfCos, commitRadius: 6, time: 0, progress: 1,
                innerRadius: 10, outerRadius: 26, cornerRadius: 26, borderWidth: 0, deadzoneRadius: 6, ringStepWidth: 0, rimIntensity: 0, rippleAmplitude: 0, hdrBoost: 0, entryScale: 0.84,
                ringIndex: 0, maxVisitedRing: 0, segmentCount: segmentCount, flags: RadialMenuFlags(rawValue: 1 << 2), ringOrigin: 10, reserved: (0, 0, 0))

            let target = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            try await renderOverlay(ring: ring, pipeline: pipeline, target: target, uniforms: uniforms, instances: [UInt32](), texture: nil, vertexCount: vertexCount, instanceCount: 1)
            let texels = MetalOracleHarness.readTexels(from: target)
            for sample in directions {
                let idx = (Int(sample.pointer.y) * width + Int(sample.pointer.x)) * 4
                let green = texels[idx + 1]
                let blue = texels[idx + 2]
                let alpha = texels[idx + 3]
                #expect(alpha >= 245)
                if sample.label == entry.label {
                    #expect(green >= 250)
                    #expect(blue <= 5)
                } else {
                    let texelCenter = SIMD2<Float>(Float(Int(sample.pointer.x)) + 0.5, Float(Int(sample.pointer.y)) + 0.5)
                    let offset = texelCenter - center
                    let diagT = min(max(0.5 + 0.5 * Float(0.5).squareRoot() * ((offset.x + offset.y) / 26.0), 0), 1)
                    let expectedGreen = Int((diagT * 255.0).rounded())
                    let expectedBlue = Int(((1.0 - diagT) * 255.0).rounded())
                    let greenDelta = abs(Int(green) - expectedGreen)
                    let blueDelta = abs(Int(blue) - expectedBlue)
                    #expect(greenDelta <= 3)
                    #expect(blueDelta <= 3)
                }
            }
        }
    }

    @Test func focusBorderHollowFrameAndFunctionConstantSpecialization() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let noGlowA = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(0), 1: .bool(false)]))
        let glowPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(5), 1: .bool(true)]))

        let width = 64
        let height = 64
        let uniforms = FocusBorderUniforms(viewport: makeOverlayViewport(width: width, height: height), time: 0, hdrBoost: 0, railWidth: 0, sheenWidth: 0.2, style: .solid, flags: [])
        let instance = FocusBorderInstance(
            bounds: SIMD4<Float>(12, 12, 40, 40), cornerRadii: SIMD4<Float>(4, 4, 4, 4), primaryColor: SIMD4<Float>(1, 0, 0, 1), secondaryColor: SIMD4<Float>(0, 0, 1, 1),
            glowColor: SIMD4<Float>(0, 1, 0, 1), thickness: 2, glowRadius: 3, progress: 1, animationSpeed: 1, railOffset: 0, railSpan: 0, alignment: .center, flags: [])

        let noGlowTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: noGlowA, target: noGlowTarget, uniforms: uniforms, instances: [instance], texture: nil, vertexCount: 10, instanceCount: 1)
        let noGlowTexels = MetalOracleHarness.readTexels(from: noGlowTarget)
        let centerIdx = (32 * width + 32) * 4
        let outerGlowProbeIdx = (8 * width + 32) * 4
        let topBorderIdx = (12 * width + 32) * 4
        let leftBorderIdx = (32 * width + 12) * 4
        expectNoDifference(noGlowTexels[centerIdx + 3], 0)
        expectNoDifference(noGlowTexels[outerGlowProbeIdx + 3], 0)
        #expect(noGlowTexels[topBorderIdx] >= 245 && noGlowTexels[topBorderIdx + 3] >= 245)
        #expect(noGlowTexels[leftBorderIdx] >= 245 && noGlowTexels[leftBorderIdx + 3] >= 245)

        let glowTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: glowPipeline, target: glowTarget, uniforms: uniforms, instances: [instance], texture: nil, vertexCount: 10, instanceCount: 1)
        let glowTexels = MetalOracleHarness.readTexels(from: glowTarget)
        expectNoDifference(glowTexels[centerIdx + 3], 0)
        #expect(glowTexels[outerGlowProbeIdx + 1] > 0 && glowTexels[outerGlowProbeIdx + 3] > 0)
    }

    @Test func zoneOverlaySpannedZoneFieldAndTilingGuideParity() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let zoneOverlayPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex", fragmentFunction: "zone_overlay_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])
        let zoneFieldPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_field_vertex", fragmentFunction: "zone_field_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])
        let guidePipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex", fragmentFunction: "tiling_guide_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])

        let width = 64
        let height = 64
        let baseUniforms = ZonePassUniforms(
            viewport: makeOverlayViewport(width: width, height: height), glowColor: SIMD4<Float>(0, 0, 0, 0), shadowColor: SIMD4<Float>(0, 0, 0, 0), morphK: 12, shadowFeather: 0, hdrBoost: 0,
            glassRimIntensity: 0.25, zoneOffset: 0, zoneCount: 2, appearance: .system, flags: [])

        let quadZones = [
            ZoneInstance(
                bounds: SIMD4<Float>(4, 4, 20, 20), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(1, 0, 0, 1), accentColor: SIMD4<Float>(1, 0, 0, 1),
                borderColor: SIMD4<Float>(1, 0, 0, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: [], shadowOffset: .zero),
            ZoneInstance(
                bounds: SIMD4<Float>(40, 40, 20, 20), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(0, 1, 0, 1), accentColor: SIMD4<Float>(0, 1, 0, 1),
                borderColor: SIMD4<Float>(0, 1, 0, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: [], shadowOffset: .zero)
        ]

        let quadTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: zoneOverlayPipeline, target: quadTarget, uniforms: baseUniforms, instances: quadZones, texture: nil, vertexCount: 4, instanceCount: 2)
        let quadTexels = MetalOracleHarness.readTexels(from: quadTarget)
        #expect(quadTexels[(14 * width + 14) * 4] >= 245)
        #expect(quadTexels[(50 * width + 50) * 4 + 1] >= 245)
        expectNoDifference(quadTexels[(32 * width + 32) * 4 + 3], 0)

        var fieldUniforms = baseUniforms
        fieldUniforms.zoneOffset = 1
        fieldUniforms.zoneCount = 2
        let spannedFlags = ZoneFlags(rawValue: 6)
        let z0 = ZoneInstance(
            bounds: SIMD4<Float>(2, 2, 12, 12), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(1, 1, 1, 1), accentColor: SIMD4<Float>(1, 1, 1, 1),
            borderColor: SIMD4<Float>(1, 1, 1, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: spannedFlags, shadowOffset: .zero)
        let z1 = ZoneInstance(
            bounds: SIMD4<Float>(16, 24, 14, 16), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(0, 0.5, 1, 1), accentColor: SIMD4<Float>(0, 0.5, 1, 1),
            borderColor: SIMD4<Float>(0, 0.5, 1, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: spannedFlags, shadowOffset: .zero)
        let z2 = ZoneInstance(
            bounds: SIMD4<Float>(34, 24, 14, 16), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(0, 0.5, 1, 1), accentColor: SIMD4<Float>(0, 0.5, 1, 1),
            borderColor: SIMD4<Float>(0, 0.5, 1, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: spannedFlags, shadowOffset: .zero)
        let z3 = ZoneInstance(
            bounds: SIMD4<Float>(50, 50, 12, 12), cornerRadii: SIMD4<Float>(2, 2, 2, 2), fillColor: SIMD4<Float>(1, 1, 1, 1), accentColor: SIMD4<Float>(1, 1, 1, 1),
            borderColor: SIMD4<Float>(1, 1, 1, 1), borderWidth: 1, glowRadius: 0, sensitivityHalo: 0, haloWidth: 1, progress: 1, stateFlags: spannedFlags, shadowOffset: .zero)
        let fieldZones: [ZoneInstance] = [z0, z1, z2, z3]

        let fieldTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: zoneFieldPipeline, target: fieldTarget, uniforms: fieldUniforms, instances: fieldZones, texture: nil, vertexCount: 4, instanceCount: 1)
        let fieldTexels = MetalOracleHarness.readTexels(from: fieldTarget)
        expectNoDifference(fieldTexels[(8 * width + 8) * 4 + 3], 0)
        expectNoDifference(fieldTexels[(56 * width + 56) * 4 + 3], 0)
        #expect(fieldTexels[(32 * width + 23) * 4 + 3] >= 245)
        #expect(fieldTexels[(32 * width + 41) * 4 + 3] >= 245)
        #expect(fieldTexels[(32 * width + 32) * 4 + 3] > 0)

        let guide = TilingGuideInstance(
            bounds: SIMD4<Float>(8, 8, 48, 48), primaryColor: SIMD4<Float>(1, 1, 1, 1), secondaryColor: SIMD4<Float>(0, 1, 0, 1), pointer: SIMD2<Float>(48, 32), lineWidth: 2, centerRatio: 0.25,
            cornerRadius: 4, progress: 1, kind: .dropZone, activeSector: 2)
        let guideTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(ring: ring, pipeline: guidePipeline, target: guideTarget, uniforms: baseUniforms, instances: [guide], texture: nil, vertexCount: 4, instanceCount: 1)
        let guideTexels = MetalOracleHarness.readTexels(from: guideTarget)
        #expect(guideTexels[(32 * width + 48) * 4 + 1] >= 90)
        #expect(guideTexels[(32 * width + 48) * 4 + 3] >= 90)
        expectNoDifference(guideTexels[(32 * width + 16) * 4 + 3], 0)
    }

    @Test func windowProxyGenieFourEdgesAndOffBoundsTargetPreserveQuadrantsAndZeroTail() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex", fragmentFunction: "window_proxy_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1)]))

        let width = 64
        let height = 64
        let quadrantTexture = try oracle.makeTexture(width: 64, height: 64, usage: .shaderRead) { x, y -> SIMD4<UInt8> in
            switch (x < 32, y < 32) {
            case (true, true): SIMD4(255, 0, 0, 255)
            case (false, true): SIMD4(0, 255, 0, 255)
            case (true, false): SIMD4(0, 0, 255, 255)
            case (false, false): SIMD4(255, 255, 255, 255)
            }
        }
        let uniforms = WindowProxyUniforms(
            viewport: makeOverlayViewport(width: width, height: height), rimColor: SIMD4<Float>(0, 0, 0, 0), shadowColor: SIMD4<Float>(0, 0, 0, 0), burnColor: SIMD4<Float>(0, 0, 0, 0),
            shadowFeather: 0, rimWidth: 0, hdrBoost: 0, burnEmberWidth: 1.5, shadowOffset: .zero, mode: .genie, flags: [])

        let edgeCases: [(edge: EdgeDirection, targetBounds: SIMD4<Float>, funnelProbe: (x: Int, y: Int), expectedRGB: (UInt8, UInt8, UInt8))] = [
            (.bottom, SIMD4<Float>(28, 54, 8, 8), (30, 58), (0, 0, 255)), (.top, SIMD4<Float>(28, 2, 8, 8), (30, 6), (255, 0, 0)), (.left, SIMD4<Float>(2, 28, 8, 8), (6, 30), (255, 0, 0)),
            (.right, SIMD4<Float>(54, 28, 8, 8), (58, 30), (0, 255, 0))
        ]

        for edgeCase in edgeCases {
            let midInstance = WindowProxyInstance(
                bounds: SIMD4<Float>(16, 16, 32, 32), targetBounds: edgeCase.targetBounds, uvBounds: SIMD4<Float>(0, 0, 1, 1), cornerRadii: SIMD4<Float>(2, 2, 2, 2), progress: 0.45, opacity: 1,
                pixelBlockSize: 2, edgePeekExtent: 6, feather: 0.2, shadowPad: 0, edge: edgeCase.edge, flags: [])
            let midTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            try await renderOverlay(ring: ring, pipeline: pipeline, target: midTarget, uniforms: uniforms, instances: [midInstance], texture: quadrantTexture, vertexCount: 4, instanceCount: 1)
            let midTexels = MetalOracleHarness.readTexels(from: midTarget)
            let probeIdx = (edgeCase.funnelProbe.y * width + edgeCase.funnelProbe.x) * 4
            #expect(midTexels[probeIdx + 3] >= 240)
            let expected = [edgeCase.expectedRGB.0, edgeCase.expectedRGB.1, edgeCase.expectedRGB.2]
            let actual = Array(midTexels[probeIdx..<(probeIdx + 3)])
            for (channel, (got, want)) in zip(actual, expected).enumerated() { #expect(abs(Int(got) - Int(want)) <= 75, "Edge \(edgeCase.edge) channel \(channel)") }

            var endInstance = midInstance
            endInstance.progress = 1
            let endTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            try await renderOverlay(ring: ring, pipeline: pipeline, target: endTarget, uniforms: uniforms, instances: [endInstance], texture: quadrantTexture, vertexCount: 4, instanceCount: 1)
            let endTexels = MetalOracleHarness.readTexels(from: endTarget)
            #expect(!endTexels.contains { channel in channel != 0 })
        }
    }

    @Test func sixKViewportAndSmallGlowProduceFiniteOutputsWithoutHalfOverflow() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let focusPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba16Float], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(5), 1: .bool(true)]))
        let zonePipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex", fragmentFunction: "zone_overlay_fragment", colorPixelFormats: [.rgba16Float], blendModes: [.premultipliedAlpha])

        let targetWidth = 64
        let targetHeight = 64
        let viewport = makeOverlayViewport(width: 6_016, height: 3_384, pixelScale: 2)

        let focusTarget = try oracle.makeTexture(width: targetWidth, height: targetHeight, pixelFormat: .rgba16Float, usage: [.renderTarget, .shaderRead])
        let focusUniforms = FocusBorderUniforms(viewport: viewport, time: 0, hdrBoost: 0.5, railWidth: 0, sheenWidth: 0.2, style: .glow, flags: [])
        let focusInstance = FocusBorderInstance(
            bounds: SIMD4<Float>(4_000, 2_000, 1_900, 1_300), cornerRadii: SIMD4<Float>(64, 64, 64, 64), primaryColor: SIMD4<Float>(0.2, 0.7, 1.0, 1.0),
            secondaryColor: SIMD4<Float>(0.8, 0.3, 1.0, 1.0), glowColor: SIMD4<Float>(0.3, 0.9, 1.0, 0.8), thickness: 120, glowRadius: 0.02, progress: 1, animationSpeed: 1, railOffset: 0, railSpan: 0,
            alignment: .outside, flags: [])
        try await renderOverlay(ring: ring, pipeline: focusPipeline, target: focusTarget, uniforms: focusUniforms, instances: [focusInstance], texture: nil, vertexCount: 10, instanceCount: 1)
        let focusSample = MetalOracleHarness.readTexels(from: focusTarget, region: MTLRegionMake2D(41, 50, 1, 1), as: Float16.self)
        let focusFar = MetalOracleHarness.readTexels(from: focusTarget, region: MTLRegionMake2D(4, 4, 1, 1), as: Float16.self)
        let focusFinite = focusSample.allSatisfy(\.isFinite) && focusFar.allSatisfy(\.isFinite)
        #expect(focusFinite)
        #expect(focusSample[3] > 0.5)
        expectNoDifference(focusFar[3], 0)

        let zoneTarget = try oracle.makeTexture(width: targetWidth, height: targetHeight, pixelFormat: .rgba16Float, usage: [.renderTarget, .shaderRead])
        let zoneUniforms = ZonePassUniforms(
            viewport: viewport, glowColor: SIMD4<Float>(0.2, 0.8, 1.0, 0.9), shadowColor: SIMD4<Float>(0, 0, 0, 0.5), morphK: 16, shadowFeather: 8, hdrBoost: 0.25, glassRimIntensity: 0.25,
            zoneOffset: 0, zoneCount: 1, appearance: .glass, flags: ZoneFlags(rawValue: 1 << 6))
        let zoneInstance = ZoneInstance(
            bounds: SIMD4<Float>(4_000, 2_000, 1_900, 1_300), cornerRadii: SIMD4<Float>(64, 64, 64, 64), fillColor: SIMD4<Float>(0.1, 0.3, 0.8, 0.7), accentColor: SIMD4<Float>(0.4, 0.8, 1.0, 0.8),
            borderColor: SIMD4<Float>(1, 1, 1, 0.9), borderWidth: 2, glowRadius: 0.02, sensitivityHalo: 6, haloWidth: 1, progress: 1, stateFlags: ZoneFlags(rawValue: (1 << 1) | (1 << 6)),
            shadowOffset: SIMD2<Float>(0, 4))
        try await renderOverlay(ring: ring, pipeline: zonePipeline, target: zoneTarget, uniforms: zoneUniforms, instances: [zoneInstance], texture: nil, vertexCount: 4, instanceCount: 1)
        let zoneCorner = MetalOracleHarness.readTexels(from: zoneTarget, region: MTLRegionMake2D(42, 38, 1, 1), as: Float16.self)
        let zoneInside = MetalOracleHarness.readTexels(from: zoneTarget, region: MTLRegionMake2D(52, 50, 1, 1), as: Float16.self)
        let cornerFinite = zoneCorner.allSatisfy(\.isFinite)
        let insideFinite = zoneInside.allSatisfy(\.isFinite)
        #expect(cornerFinite)
        #expect(insideFinite)
        #expect(zoneInside[3] > 0.5)
    }

    @Test func pipelineLibrarySpecializesOverlayModesAndDeduplicatesEquivalentConstants() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)

        let rotatingPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1), 1: .bool(false)]))
        let cachedRotating = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1), 1: .bool(false)]))
        let reversedOrderRotating = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([1: .bool(false), 0: .uint32(1)]))
        let defaultNilConstants = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha], functionConstants: nil)
        let defaultEmptyConstants = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants())
        let auroraPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(2), 1: .bool(false)]))
        let rotatingGlowPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex", fragmentFunction: "focus_border_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1), 1: .bool(true)]))
        #expect(rotatingPipeline === cachedRotating)
        #expect(rotatingPipeline === reversedOrderRotating)
        #expect(defaultNilConstants === defaultEmptyConstants)
        #expect(rotatingPipeline !== auroraPipeline)
        #expect(rotatingPipeline !== rotatingGlowPipeline)

        let dissolveProxy = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex", fragmentFunction: "window_proxy_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(2)]))
        let burnProxy = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex", fragmentFunction: "window_proxy_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(3)]))
        #expect(dissolveProxy !== burnProxy)

        let glassZone = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex", fragmentFunction: "zone_overlay_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1)]))
        let customZone = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex", fragmentFunction: "zone_overlay_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(2)]))
        #expect(glassZone !== customZone)

        let dropGuide = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex", fragmentFunction: "tiling_guide_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([1: .uint32(0)]))
        let splitGuide = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex", fragmentFunction: "tiling_guide_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([1: .uint32(1)]))
        #expect(dropGuide !== splitGuide)
    }

    @Test func layerEffectsSignedDistanceMatchesBruteForceForConcaveMaskWithHole() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let width = 41
        let height = 27
        let foreground = (0..<(width * height)).map { index in
            let x = index % width
            let y = index / width
            let body = (6..<29).contains(x) && (4..<22).contains(y)
            let notch = (21..<29).contains(x) && (14..<22).contains(y)
            let hole = (12..<16).contains(x) && (9..<13).contains(y)
            return body && !notch && !hole
        }
        let source = try oracle.makeTexture(width: width, height: height, usage: .shaderRead) { x, y in foreground[y * width + x] ? SIMD4<UInt8>(0, 0, 255, 255) : .zero }
        let horizontal = try oracle.makeTexture(width: width, height: height, pixelFormat: .rg32Float, usage: [.shaderRead, .shaderWrite])
        let field = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let output = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.shaderRead, .shaderWrite])
        let overflow = try #require(oracle.device.makeBuffer(length: 16, options: .storageModePrivate))

        let rowPipeline = try await pipelineLibrary.computePipeline(functionName: "edt_row_pass")
        let colPipeline = try await pipelineLibrary.computePipeline(functionName: "edt_col_pass")
        let compositePipeline = try await pipelineLibrary.computePipeline(functionName: "layer_effects_composite")
        let edtUniforms = EdtUniforms(width: UInt32(width), height: UInt32(height), alphaThreshold: 0.5, invertMask: 0)
        let layerUniforms = LayerEffectUniforms(
            dropShadowColor: .zero, innerShadowColor: .zero, outerGlowColor: .zero, innerGlowColor: .zero, strokeColor: SIMD4<Float>(1, 0, 0, 1), bevelHighlightColor: .zero, bevelShadowColor: .zero,
            dropShadowOffset: .zero, innerShadowOffset: .zero, dropShadowRadius: 0, innerShadowRadius: 0, outerGlowRadius: 0, innerGlowRadius: 0, strokeWidth: 4, bevelDepth: 0,
            strokePosition: .outside, flags: LayerEffectFlags(rawValue: 1 << 4))

        let ticket = try await ring.submit(label: "LayerEffectsEDT") { graph throws(DomainError<MetalPipelineReason>) in
            let edtSlice = try graph.scratch.allocate(edtUniforms)
            let layerSlice = try graph.scratch.allocate(layerUniforms)

            let rowTable = try graph.argumentTable(buffers: [.address(edtSlice.gpuAddress), .buffer(overflow)], textures: [horizontal, source])
            let colTable = try graph.argumentTable(buffers: [.address(edtSlice.gpuAddress), .buffer(overflow)], textures: [field, horizontal])
            let compositeTable = try graph.argumentTable(buffers: [.address(layerSlice.gpuAddress)], textures: [output, source, field])

            let tgBytes = ((2 * max(width, height) * 4 + 15) / 16) * 16
            try graph.computePass(label: "LayerEffectsEDT") { pass in
                pass.setComputePipelineState(rowPipeline)
                pass.setArgumentTable(rowTable)
                pass.setThreadgroupMemoryLength(tgBytes, atIndex: 0)
                pass.dispatchThreadgroups(MTLSize(width: height, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)

                pass.setComputePipelineState(colPipeline)
                pass.setArgumentTable(colTable)
                pass.setThreadgroupMemoryLength(tgBytes, atIndex: 0)
                pass.dispatchThreadgroups(MTLSize(width: width, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)

                pass.setComputePipelineState(compositePipeline)
                pass.setArgumentTable(compositeTable)
                pass.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            }
        }
        let edtMetrics = try await ring.awaitCompletion(ticket)
        expectNoDifference(edtMetrics.error, nil)
        let edtTexels = MetalOracleHarness.readTexels(from: output)
        let fieldComponents = MetalOracleHarness.readTexels(from: field, as: Float.self)
        let fieldValues = foreground.indices.map { index in SIMD4(fieldComponents[(index * 4)..<(index * 4 + 4)]) }
        let expectedDistances = foreground.indices.map { index in
            let x = index % width
            let y = index / width
            let squaredDistances = foreground.indices.lazy.filter { foreground[$0] != foreground[index] }.map { other in
                let dx = x - other % width
                let dy = y - other / width
                return dx * dx + dy * dy
            }
            return (foreground[index] ? -1 : Float(1)) * Float(squaredDistances.min() ?? 0).squareRoot()
        }
        let maximumError = zip(fieldValues, expectedDistances).map { actual, expected in abs(actual.x - expected) }.max() ?? .infinity
        let tolerance: Float = 1e-4
        let withinDistanceTolerance = maximumError < tolerance
        #expect(withinDistanceTolerance, "Every pixel must agree with the signed brute-force Euclidean distance")
        #expect(fieldValues.allSatisfy { sample in abs(hypot(sample.y, sample.z) - 1) < tolerance })
        let normalProbes: [(x: Int, y: Int, expected: SIMD2<Float>)] = [(9, 2, SIMD2(0, -1)), (4, 7, SIMD2(-1, 0)), (12, 10, SIMD2(1, 0)), (6, 16, SIMD2(-1, 0)), (25, 12, SIMD2(0, 1))]
        for probe in normalProbes {
            let actual = fieldValues[probe.y * width + probe.x]
            let normalWithinTolerance = simd_distance(SIMD2(actual.y, actual.z), probe.expected) < tolerance
            #expect(normalWithinTolerance, "Normal at (\(probe.x), \(probe.y))")
        }
        let outsideStrokeIdx = (2 * width + 9) * 4
        let holeStrokeIdx = (10 * width + 12) * 4
        let farOutsideIdx = (0 * width + 40) * 4
        let deepInteriorIdx = (7 * width + 9) * 4
        expectNoDifference(Array(edtTexels[outsideStrokeIdx..<(outsideStrokeIdx + 4)]), [255, 0, 0, 255])
        expectNoDifference(Array(edtTexels[holeStrokeIdx..<(holeStrokeIdx + 4)]), [255, 0, 0, 255])
        expectNoDifference(Array(edtTexels[farOutsideIdx..<(farOutsideIdx + 4)]), [0, 0, 0, 0])
        expectNoDifference(Array(edtTexels[deepInteriorIdx..<(deepInteriorIdx + 4)]), [0, 0, 255, 255])
    }

    @Test func radialStepRingsHighlightOnlyTheActiveRing() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let radialPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "radial_menu_vertex", fragmentFunction: "radial_menu_fragment", colorPixelFormats: [.rgba8Unorm], blendModes: [.premultipliedAlpha])
        let radialTarget = try oracle.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let radialUniforms = RadialMenuUniforms(
            viewport: makeOverlayViewport(width: 64, height: 64), primaryColor: SIMD4<Float>(0, 0, 1, 1), secondaryColor: SIMD4<Float>(0, 0, 1, 1), borderColor: SIMD4<Float>(0, 0, 0, 0),
            glowColor: SIMD4<Float>(0, 1, 0, 1), center: SIMD2<Float>(32, 32), pointer: SIMD2<Float>(32, 12), sectorAxis: SIMD2<Float>(0, -1), sectorCosine: 0.96, commitRadius: 5, time: 0, progress: 1,
            innerRadius: 10, outerRadius: 28, cornerRadius: 28, borderWidth: 0, deadzoneRadius: 5, ringStepWidth: 8, rimIntensity: 0, rippleAmplitude: 0, hdrBoost: 0, entryScale: 0.84, ringIndex: 1,
            maxVisitedRing: 2, segmentCount: 32, flags: RadialMenuFlags(rawValue: 1 << 2), ringOrigin: 6, reserved: (0, 0, 0))
        try await renderOverlay(ring: ring, pipeline: radialPipeline, target: radialTarget, uniforms: radialUniforms, instances: [UInt32](), texture: nil, vertexCount: 66, instanceCount: 1)
        let radialTexels = MetalOracleHarness.readTexels(from: radialTarget)
        let activeRingIdx = (16 * 64 + 32) * 4
        let inactiveRingIdx = (19 * 64 + 32) * 4
        #expect(radialTexels[activeRingIdx + 1] > radialTexels[inactiveRingIdx + 1])
    }
}

// --- [OPERATIONS] -------------------------------------------------------------------------

private func rectangleSegments(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] {
    let corners = [SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]
    return zip(corners, Array(corners.dropFirst()) + [corners[0]]).map { start, end in .line(start, end) }
}

private func makeOverlayViewport(width: Int, height: Int, pixelScale: Float = 1) -> OverlayViewport {
    OverlayViewport(invSize: SIMD2<Float>(1 / Float(width), 1 / Float(height)), pixelScale: pixelScale, invPixelScale: 1 / pixelScale)
}

private func renderOverlay<Uniforms: BitwiseCopyable, Instance: BitwiseCopyable>(
    ring: FrameRing, pipeline: any MTLRenderPipelineState, target: any MTLTexture, uniforms: Uniforms, instances: [Instance], texture: (any MTLTexture)?, vertexCount: Int, instanceCount: Int
) async throws(DomainError<MetalPipelineReason>) {
    let descriptor = MTL4RenderPassDescriptor()
    descriptor.colorAttachments[0].texture = target
    descriptor.colorAttachments[0].loadAction = .clear
    descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    descriptor.colorAttachments[0].storeAction = .store

    let submission = try await ring.submit(label: "OverlayOracleRender") { graph throws(DomainError<MetalPipelineReason>) in
        let uniformSlice = try graph.scratch.allocate(uniforms)
        let instanceSlice = try graph.scratch.allocate(instances.span)
        graph.residency.retain(target)
        let table = try graph.argumentTable(buffers: [.address(uniformSlice.gpuAddress), .address(instanceSlice.gpuAddress)], textures: [texture])
        try graph.renderPass(descriptor: descriptor, label: "OverlayPass") { pass in
            pass.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(target.width), height: Double(target.height), znear: 0, zfar: 1))
            pass.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
            pass.setRenderPipelineState(pipeline)
            pass.setArgumentTable(table, atStages: [.vertex, .fragment])
            pass.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: vertexCount, instanceCount: instanceCount)
        }
    }
    let metrics = try await ring.awaitCompletion(submission)
    if let gpuError = metrics.error { throw .init(subject: "OverlayOracleRender", reason: .submissionFailed(submission.id, gpuError)) }
}
