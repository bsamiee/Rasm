internal import CustomDump
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import MetalFX
internal import QuartzCore
internal import ShadingLayout
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing
internal import TestingSupport
internal import VectorLayout
internal import simd

@testable internal import Rendering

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

    func drain() {
        sequence(state: ()) { _ in self.jobs.withLock { queue in queue.isEmpty ? nil : queue.removeFirst() } }.forEach { job in
            unsafe job.runSynchronously(isolatedTo: asUnownedSerialExecutor(), taskExecutor: asUnownedTaskExecutor())
        }
    }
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
        let payload = rawTicks.map(\.littleEndian).withUnsafeBytes { buffer in unsafe Data(buffer) }
        expectNoDifference(TimestampPrimer.deduplicatedTicks(from: payload), [100, 250, 410])

        let sample = TimestampSample(startTicks: 1_000, endTicks: 25_001_000)
        expectNoDifference(sample.elapsedTicks, 25_000_000)
        expectNoDifference(sample.duration(timestampFrequency: 1_000_000_000), .milliseconds(25))
        expectNoDifference(TimestampSample(startTicks: 20, endTicks: 10).duration(timestampFrequency: 1_000), nil)
    }
}

@Suite(.metal4, .serialized) struct MetalPipelineHardwareTests {
    @Test func reflectsShaderLayoutsAcrossComputeKernels() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)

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
        try layers.forEach { layer in
            try ring.residency.attachLayer(layer, to: ring.commandQueue)
            #expect(ring.residency.activeQueueSetCount <= ResidencyLedger.maximumQueueResidencySets)
        }
        expectNoDifference(ring.residency.activeQueueSetCount, ResidencyLedger.maximumQueueResidencySets)

        ring.residency.detachLayer(layers[35], from: ring.commandQueue)
        expectNoDifference(ring.residency.activeQueueSetCount, ResidencyLedger.maximumQueueResidencySets - 1)

        layers.dropLast().forEach { layer in ring.residency.detachLayer(layer, from: ring.commandQueue) }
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

        let pinnedSets = try (0..<30).map { index in
            let descriptor = MTLResidencySetDescriptor()
            descriptor.label = "Pinned.\(index)"
            descriptor.initialCapacity = 1
            let set = try oracle.device.makeResidencySet(descriptor: descriptor)
            try ring.residency.attachSet(set, to: ring.commandQueue, evictable: false)
            return set
        }
        expectNoDifference(ring.residency.activeQueueSetCount, ResidencyLedger.maximumQueueResidencySets)

        let overflowLayer = CAMetalLayer()
        overflowLayer.device = oracle.device
        #expect(throws: RenderingError(.unmet(.capacity(ResidencyLedger.maximumQueueResidencySets + 1, limit: ResidencyLedger.maximumQueueResidencySets)))) {
            try ring.residency.attachLayer(overflowLayer, to: ring.commandQueue)
        }
        pinnedSets.forEach { set in ring.residency.detachSet(set, from: ring.commandQueue) }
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
            let waiter = Task<Result<Int, RenderingError>, Never>(executorPreference: executor) {
                do throws(RenderingError) {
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
        #expect(throws: RenderingError(.cancelled)) { _ = try cancelledOutcome.get() }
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
        ring.commandQueue.waitForEvent(gate, value: 1)
        let secondTicket = try await ring.submit(label: "FaultQuarantineCheck", signaling: [QueueEventSignal(event: drained, value: 1)]) { _ in }
        let syntheticError = NSError(domain: "MetalPipelineTest", code: 42)
        ring.recordFeedback(ticket: secondTicket.id, gpuStartTime: 1, gpuEndTime: 2, error: syntheticError)
        gate.signaledValue = 1

        await #expect(throws: RenderingError(.submissionFailed(secondTicket.id, syntheticError))) { _ = try await ring.awaitCompletion(secondTicket) }
        expectNoDifference(ring.faultedSubmissionID, secondTicket.id)
        #expect(throws: RenderingError(.ringFaulted(secondTicket.id))) { _ = try ring.tryAcquireSlot() }

        expectNoDifference(drained.signaledValue, 0)
        try await ring.recoverFromFault()
        expectNoDifference(ring.faultedSubmissionID, nil)

        let recoveredTicket = try await ring.submit(label: "PostRecovery") { _ in }
        let recoveredMetrics = try await ring.awaitCompletion(recoveredTicket)
        expectNoDifference(recoveredMetrics.error, nil)

        let otherRing = try FrameRing(device: oracle.device)
        await #expect(throws: RenderingError(.unmet(.sameRing))) { _ = try await otherRing.awaitCompletion(recoveredTicket) }
    }

    @Test func queueHandoffWaitsBeforeReadingAndSignalsOnlyAfterGPUWrites() async throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device)
        let event = try #require(oracle.device.makeSharedEvent())
        let producerQueue = try #require(oracle.device.makeCommandQueue())
        let source = try oracle.makeBuffer(copying: UInt32(0x1122_3344))
        let destination = try oracle.makeBuffer(copying: UInt32(0))
        let readback = try oracle.makeBuffer(copying: UInt32(0))

        let producer = try #require(producerQueue.makeCommandBuffer())
        let writer = try #require(producer.makeBlitCommandEncoder())
        writer.fill(buffer: source, range: 0..<4, value: 0xA7)
        writer.endEncoding()
        producer.encodeSignalEvent(event, value: 1)
        producer.commit()

        let ticket = try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 1)], signaling: [QueueEventSignal(event: event, value: 2)]) { graph throws(RenderingError) in
            try graph.computePass { pass in pass.copy(from: source, sourceOffset: 0, to: destination, destinationOffset: 0, size: 4) }
        }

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
        switch signaled {
        case ..<2: event.signaledValue = 2
        default: break
        }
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

        let submission = try await ring.submit(label: "VectorComputeTest") { graph throws(RenderingError) in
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
        await #expect(throws: RenderingError(.unmet(.encoderStages([.vertex, .object, .mesh])))) {
            _ = try await ring.submit { graph throws(RenderingError) in
                try graph.renderPass(descriptor: descriptor) { pass throws(RenderingError) in try pass.barrier(afterEncoderStages: .fragment, beforeEncoderStages: .fragment) }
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
            ], viewportWidth: UInt32(width), viewportHeight: UInt32(height), configuration: .init(tileSize: 8))
        let buffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
        let texture = try oracle.makeTexture(width: width, height: height, usage: [.shaderRead, .shaderWrite])
        let ticket = try await ring.submit { graph throws(RenderingError) in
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
            return backdrop ? (clipIntersection && !hole ? [166, 121, 56, 255] : [204, 128, 64, 255]) : [0, 0, 0, 0]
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

        let concurrentCompute: [any MTLComputePipelineState] = try await withThrowingTaskGroup(of: (any MTLComputePipelineState).self) { group in
            (0..<8).forEach { _ in group.addTask { try await pipelineLibrary.computePipeline(functionName: "vector_resolve_compute") } }
            return try await group.reduce(into: []) { collected, state in collected.append(state) }
        }
        expectNoDifference(concurrentCompute.count, 8)
        let firstCompute = concurrentCompute[0]
        concurrentCompute.forEach { state in #expect(state === firstCompute) }

        let directParticles = try await pipelineLibrary.computePipeline(functionName: "vector_tile_count", supportIndirectCommandBuffers: false)
        let indirectParticles = try await pipelineLibrary.computePipeline(functionName: "vector_tile_count", supportIndirectCommandBuffers: true)
        #expect(directParticles !== indirectParticles)

        let concurrentRender: [any MTLRenderPipelineState] = try await withThrowingTaskGroup(of: (any MTLRenderPipelineState).self) { group in
            (0..<8).forEach { _ in
                group.addTask {
                    try await pipelineLibrary.renderPipeline(
                        vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_resolve_fragment", colorPixelFormats: [.bgra8Unorm, .rgba32Float], blendModes: [.premultipliedAlpha, .disabled],
                        unspecialized: true)
                }
            }
            return try await group.reduce(into: []) { collected, state in collected.append(state) }
        }
        expectNoDifference(concurrentRender.count, 8)
        let unspecialized = concurrentRender[0]
        concurrentRender.forEach { state in #expect(state === unspecialized) }

        let specializedDescriptor = MTL4RenderPipelineDescriptor()
        let attachment = try #require(specializedDescriptor.colorAttachments[0])
        attachment.pixelFormat = .bgra8Unorm
        attachment.blendingState = .enabled
        attachment.sourceRGBBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.rgbBlendOperation = .add
        specializedDescriptor.colorAttachments[1]?.pixelFormat = .rgba32Float
        let specialized = try await pipelineLibrary.specializeRenderPipeline(unspecialized, descriptor: specializedDescriptor)
        let repeatedDescriptor = MTL4RenderPipelineDescriptor()
        let repeatedAttachment = try #require(repeatedDescriptor.colorAttachments[0])
        repeatedAttachment.pixelFormat = .bgra8Unorm
        repeatedAttachment.blendingState = .enabled
        repeatedAttachment.sourceRGBBlendFactor = .one
        repeatedAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        repeatedAttachment.rgbBlendOperation = .add
        repeatedDescriptor.colorAttachments[1]?.pixelFormat = .rgba32Float
        let specializedCached = try await pipelineLibrary.specializeRenderPipeline(unspecialized, descriptor: repeatedDescriptor)
        #expect(specialized.device === oracle.device)
        #expect(specialized === specializedCached)

        let additiveRender = try await pipelineLibrary.renderPipeline(
            vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_resolve_fragment", colorPixelFormats: [.bgra8Unorm, .rgba32Float], blendModes: [.additive, .disabled],
            writeMasks: [.red, .all])
        let maxBlendRender = try await pipelineLibrary.renderPipeline(
            vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_resolve_fragment", colorPixelFormats: [.bgra8Unorm, .rgba32Float], blendModes: [.max, .disabled])
        #expect(additiveRender !== maxBlendRender)

        await #expect(throws: RenderingError(.functionNotFound(["missing_kernel"]))) { _ = try await pipelineLibrary.computePipeline(functionName: "missing_kernel") }
        await #expect(throws: RenderingError(.functionNotFound(["missing_ml"]))) { _ = try await pipelineLibrary.machineLearningPipeline(functionName: "missing_ml") }

        let archiveURL = try #require(TemporaryDirectory.current).appending(path: "captured.metallib")
        try await pipelineLibrary.serializeArchive(to: archiveURL)
        #expect(FileManager.default.fileExists(atPath: archiveURL.path(percentEncoded: false)))
        switch ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] {
        case "1": ()
        default:
            let archiveReader = try PipelineLibrary(device: oracle.device, library: library)
            try await archiveReader.loadArchive(at: archiveURL)
            let reloadedCompute = try await archiveReader.computePipeline(functionName: "vector_resolve_compute")
            #expect(reloadedCompute.device === oracle.device)
        }
    }

    @Test func counterHeapPoolRejectsDoubleReleaseAtHardwareCap() throws {
        let oracle = try MetalOracleHarness()
        let configuration = CounterHeapPool.Configuration.standard
        let pool = CounterHeapPool(device: oracle.device, configuration: configuration)
        var acquired = try (0..<configuration.maxLiveHeaps).map { _ in try pool.acquire() }
        expectNoDifference(pool.liveCount, configuration.maxLiveHeaps)
        #expect(throws: RenderingError.self) { _ = try pool.acquire() }
        let popped = acquired.popLast()
        let first = try #require(popped)
        pool.release(first)
        pool.release(first)
        let recycled = try pool.acquire()
        #expect(recycled === first)
        #expect(throws: RenderingError.self) { _ = try pool.acquire() }
        pool.release(recycled)
        acquired.forEach(pool.release)
    }

    @Test(.metal(.family(.metal4), .metalFX(.spatialScaler))) func metalFXReadsNewInputAndMakesScaledPixelsVisibleToNextPass() async throws {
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

        let ticket = try await ring.submit { graph throws(RenderingError) in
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func rectangleSegments(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] {
    let corners = [SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]
    return zip(corners, Array(corners.dropFirst()) + [corners[0]]).map { start, end in .line(start, end) }
}
