import CustomDump
import Foundation
import Metal
import MetalFX
@testable import MetalPipeline
import QuartzCore
internal import ShaderLayout
import TestSupport
import Testing
import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let hasMetal4Device: Bool = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false

// --- [SUITES] --------------------------------------------------------------------------

@Suite
struct MetalPipelineUnitTests {
    @Test
    func packsAndClampsPoint16QuantizedCoordinatesAndCurveFlag() {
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

    @Test
    func splitsNonMonotonicQuadraticAtExactExtremumAndHandlesDegenerateAndSharpCurves() {
        let arch = VectorGeometry.splitQuadraticMonotonic(
            SIMD2<Float>(0, 0),
            SIMD2<Float>(10, 20),
            SIMD2<Float>(20, 0),
        )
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

        let sharp = VectorGeometry.subdivideOutliner(
            SIMD2<Float>(0, 0),
            SIMD2<Float>(10, 0),
            SIMD2<Float>(10, 10),
        )
        expectNoDifference(sharp.count, 2)

        let hairpin = VectorGeometry.subdivideOutliner(
            SIMD2<Float>(0, 0),
            SIMD2<Float>(20, 0),
            SIMD2<Float>(0, 1),
        )
        let hairpinCount = hairpin.count
        #expect(hairpinCount >= 4)

        let smooth = VectorGeometry.subdivideOutliner(
            SIMD2<Float>(0, 0),
            SIMD2<Float>(10, 0),
            SIMD2<Float>(20, 1),
        )
        expectNoDifference(smooth.count, 1)

        let degenerateQuad = VectorGeometry.subdivideOutliner(
            SIMD2<Float>(5, 5),
            SIMD2<Float>(5, 5),
            SIMD2<Float>(5, 5),
        )
        expectNoDifference(degenerateQuad.count, 0)

        let nonFinite = VectorGeometry.splitQuadraticMonotonic(
            SIMD2<Float>(.nan, 0),
            SIMD2<Float>(10, 10),
            SIMD2<Float>(20, 0),
        )
        expectNoDifference(nonFinite.count, 0)

        let degenerateScene = VectorGeometry.buildScene(
            paths: [
                VectorPath(
                    segments: [
                        .line(SIMD2<Float>(4, 4), SIMD2<Float>(4, 4)),
                        .line(SIMD2<Float>(.infinity, 0), SIMD2<Float>(10, 10)),
                    ],
                    fillColor: SIMD4<Float>(1, 0, 0, 1),
                ),
                VectorPath(
                    segments: [
                        .cubic(
                            SIMD2<Float>(0, 0),
                            SIMD2<Float>(0, 80),
                            SIMD2<Float>(80, -80),
                            SIMD2<Float>(80, 0),
                        )
                    ],
                    fillColor: SIMD4<Float>(0, 1, 0, 1),
                ),
            ],
            viewportWidth: 128,
            viewportHeight: 128,
        )
        expectNoDifference(degenerateScene.primitives.count, 1)
        #expect(degenerateScene.primitives[0].quadCount >= 2)
    }

    @Test
    func deduplicatesIdenticalVectorGeometryAndNormalizesZeroSignedBoundsInXXH64() {
        let triangle = VectorPath(
            segments: [
                .line(SIMD2<Float>(8, 8), SIMD2<Float>(56, 8)),
                .line(SIMD2<Float>(56, 8), SIMD2<Float>(32, 56)),
                .line(SIMD2<Float>(32, 56), SIMD2<Float>(8, 8)),
            ],
            fillColor: SIMD4<Float>(1, 0, 0, 1),
        )
        let shiftedTint = VectorPath(
            segments: [
                .line(SIMD2<Float>(18, 18), SIMD2<Float>(66, 18)),
                .line(SIMD2<Float>(66, 18), SIMD2<Float>(42, 66)),
                .line(SIMD2<Float>(42, 66), SIMD2<Float>(18, 18)),
            ],
            fillColor: SIMD4<Float>(0, 1, 0, 1),
        )
        let scene = VectorGeometry.buildScene(
            paths: [triangle, shiftedTint],
            viewportWidth: 64,
            viewportHeight: 64,
        )
        expectNoDifference(scene.primitives.count, 2)
        expectNoDifference(scene.deduplicatedGeometryCount, 1)
        expectNoDifference(scene.primitives[0].moleculeOffset, scene.primitives[1].moleculeOffset)
        expectNoDifference(scene.primitives[0].quadCount, 3)

        let a = [Point16(x: 10, y: 20, isCurve: false), Point16(x: 30, y: 40, isCurve: false)]
        let b = [Point16(x: 10, y: 20, isCurve: true), Point16(x: 30, y: 40, isCurve: false)]
        #expect(VectorGeometry.xxh64(a, bounds: SIMD4<Float>(0, 0, 64, 64)) != VectorGeometry.xxh64(b, bounds: SIMD4<Float>(0, 0, 64, 64)))
        expectNoDifference(
            VectorGeometry.xxh64(a, bounds: SIMD4<Float>(-0.0, 0.0, 64, 64)),
            VectorGeometry.xxh64(a, bounds: SIMD4<Float>(0.0, -0.0, 64, 64)),
        )

        let parallelPaths: [VectorPath] = (0..<24).map { index in
            let dx = Float((index % 6) * 10)
            let dy = Float((index / 6) * 10)
            let shift = SIMD2<Float>(dx, dy)
            let scale: Float = index.isMultiple(of: 2) ? 1 : 1.5
            return VectorPath(
                segments: [
                    .line(shift + SIMD2<Float>(0, 0), shift + SIMD2<Float>(12 * scale, 0)),
                    .line(shift + SIMD2<Float>(12 * scale, 0), shift + SIMD2<Float>(6 * scale, 12 * scale)),
                    .line(shift + SIMD2<Float>(6 * scale, 12 * scale), shift + SIMD2<Float>(0, 0)),
                ],
                fillColor: SIMD4<Float>(1, Float(index) / 24, 0, 1),
            )
        }
        let parallelScene = VectorGeometry.buildScene(paths: parallelPaths, viewportWidth: 256, viewportHeight: 256)
        expectNoDifference(parallelScene.primitives.count, 24)
        expectNoDifference(parallelScene.deduplicatedGeometryCount, 2)
        expectNoDifference(parallelScene.primitives[0].moleculeOffset, parallelScene.primitives[2].moleculeOffset)
        expectNoDifference(parallelScene.primitives[1].moleculeOffset, parallelScene.primitives[3].moleculeOffset)
    }

    @Test
    func deduplicatesAdjacentAndZeroTimestampsAndComputesDuration() {
        let rawTicks: [UInt64] = [0, 100, 100, 250, 0, 250, 410, 410]
        var payload = Data(count: rawTicks.count * MemoryLayout<UInt64>.stride)
        var bytes = payload.mutableBytes
        for (index, tick) in rawTicks.enumerated() {
            bytes.storeBytes(of: tick, toByteOffset: index * MemoryLayout<UInt64>.stride, as: UInt64.self, .littleEndian)
        }
        expectNoDifference(TimestampPrimer.deduplicatedTicks(from: payload), [100, 250, 410])

        let sample = TimestampSample(startTicks: 1_000, endTicks: 25_001_000)
        expectNoDifference(sample.elapsedTicks, 25_000_000)
        expectNoDifference(sample.duration(timestampFrequency: 1_000_000_000), .milliseconds(25))
        expectNoDifference(TimestampSample(startTicks: 20, endTicks: 10).duration(timestampFrequency: 1_000), nil)
    }
}

@Suite(.enabled(if: hasMetal4Device), .serialized)
struct MetalPipelineHardwareTests {
    @Test
    func reflectsShaderLayoutsAcrossComputeKernels() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)

        func bufferBinding(in bindings: [any MTLBinding], index: Int) throws -> (size: Int, offsets: [String: Int]) {
            let binding = try #require(bindings.first { entry in entry.type == .buffer && entry.index == index } as? any MTLBufferBinding)
            let structType = binding.bufferStructType ?? binding.bufferPointerType?.elementStructType()
            let offsets = structType.map { reflected in Dictionary(uniqueKeysWithValues: reflected.members.map { member in (member.name, member.offset) }) } ?? [:]
            return (binding.bufferPointerType?.dataSize ?? binding.bufferDataSize, offsets)
        }

        let clearGlass = try await pipelineLibrary.reflectComputeBindings(functionName: "clear_glass_effect")
        let clearUniforms = try bufferBinding(in: clearGlass, index: 0)
        expectNoDifference(clearUniforms.size, 96)
        expectNoDifference(clearUniforms.offsets["feather"], 64)

        let liquidLens = try await pipelineLibrary.reflectComputeBindings(functionName: "liquid_lens_effect")
        let lensUniforms = try bufferBinding(in: liquidLens, index: 0)
        expectNoDifference(lensUniforms.size, 96)
        expectNoDifference(lensUniforms.offsets["corner_radius"], 64)

        let vectorResolve = try await pipelineLibrary.reflectComputeBindings(functionName: "vector_resolve_compute")
        let tileUniforms = try bufferBinding(in: vectorResolve, index: 0)
        let primitiveStruct = try bufferBinding(in: vectorResolve, index: 1)
        expectNoDifference(tileUniforms.size, 32)
        expectNoDifference(primitiveStruct.size, 64)
        let clipSpan = try bufferBinding(in: vectorResolve, index: 5)
        let clipGeometry = try bufferBinding(in: vectorResolve, index: 6)
        expectNoDifference(clipSpan.size, 8)
        expectNoDifference(clipSpan.offsets, ["offset": 0, "count": 4])
        expectNoDifference(clipGeometry.size, 32)
        expectNoDifference(clipGeometry.offsets["molecule_offset"], 16)
        expectNoDifference(clipGeometry.offsets["opacity"], 28)
    }

    @Test
    func scratchArenaAlignsNonPowerOfTwoGrowsAndResetsWithoutShrinking() throws {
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

    @Test
    func residencyLedgerEnforces32SetLimitWithLRUEvictionAndDeadOwnerSweep() throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device, depth: .double)

        var pool = ArgumentTablePool(device: oracle.device)
        let sizes = ArgumentTableSizes(buffers: 2, textures: 2, samplers: 1)
        let firstTable = try pool.acquire(sizes: sizes)
        pool.reset()
        let recycledTable = try pool.acquire(sizes: sizes)
        #expect(firstTable === recycledTable)
        pool.reset()

        let sharedTexture = try oracle.makeTexture(width: 16, height: 16)
        let memorylessDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 16,
            height: 16,
            mipmapped: false,
        )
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

        for layer in layers.dropLast() {
            ring.residency.detachLayer(layer, from: ring.commandQueue)
        }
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
        #expect(throws: MetalPipelineError(subject: "ResidencyLedger", reason: .invalidPassUsage("MTL4CommandQueue residency set limit (32) exceeded"))) {
            try ring.residency.attachLayer(overflowLayer, to: ring.commandQueue)
        }
        for set in pinnedSets {
            ring.residency.detachSet(set, from: ring.commandQueue)
        }
        expectNoDifference(ring.residency.activeQueueSetCount, 2)
    }

    @Test
    func frameRingHandlesTripleBufferContentionCancellationAndFaultRecovery() async throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device, depth: .triple)

        let slot0 = try await ring.acquireSlot()
        let slot1 = try await ring.acquireSlot()
        let slot2 = try await ring.acquireSlot()
        #expect(try ring.tryAcquireSlot() == nil)

        let executor = ManualTaskExecutor()
        let (grants, grantContinuation) = AsyncStream<Int>.makeStream()
        let waiters = (0..<3).map { marker in
            let waiter = Task<Result<Int, MetalPipelineError>, Never>(executorPreference: executor) {
                do throws(MetalPipelineError) {
                    let slot = try await ring.acquireSlot()
                    let index = slot.index
                    grantContinuation.yield(marker)
                    ring.releaseUnusedSlot(slot)
                    return .success(index)
                } catch {
                    return .failure(error)
                }
            }
            executor.drain()
            return waiter
        }

        ring.releaseUnusedSlot(slot0)
        #expect(try ring.tryAcquireSlot() == nil, "A slot reserved for the oldest waiter cannot be stolen")
        waiters[0].cancel()
        executor.drain()
        let cancelledOutcome = await waiters[0].value
        #expect(throws: MetalPipelineError(subject: "FrameRing", reason: .cancelled)) {
            _ = try cancelledOutcome.get()
        }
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

        let healthySlot = try await ring.acquireSlot()
        let faultTicket = try ring.submit(healthySlot, label: "SimulatedFaultCheck") { _ in }
        let healthyMetrics = try await ring.awaitCompletion(faultTicket)
        expectNoDifference(healthyMetrics.error, nil)

        let preFaultSlot = try await ring.acquireSlot()
        let secondTicket = try ring.submit(preFaultSlot, label: "FaultQuarantineCheck") { _ in }
        let syntheticError = NSError(domain: "MetalPipelineTest", code: 42)
        ring.recordFeedback(ticket: secondTicket.rawValue, gpuStartTime: 1, gpuEndTime: 2, error: syntheticError)
        ring.recordEventSignal(ticket: secondTicket.rawValue)

        await #expect(throws: MetalPipelineError(subject: "FrameRing", reason: .submissionFailed(secondTicket.rawValue, syntheticError))) {
            _ = try await ring.awaitCompletion(secondTicket)
        }
        expectNoDifference(ring.faultedSubmissionID, secondTicket)
        #expect(throws: MetalPipelineError(subject: "FrameRing", reason: .ringFaulted(secondTicket.rawValue))) {
            _ = try ring.tryAcquireSlot()
        }

        try await ring.recoverFromFault()
        expectNoDifference(ring.faultedSubmissionID, nil)

        let recoveredSlot = try await ring.acquireSlot()
        let recoveredTicket = try ring.submit(recoveredSlot, label: "PostRecovery") { _ in }
        let recoveredMetrics = try await ring.awaitCompletion(recoveredTicket)
        expectNoDifference(recoveredMetrics.error, nil)

        let unknownID = recoveredTicket.rawValue + 99
        await #expect(throws: MetalPipelineError(subject: "FrameRing", reason: .invalidPassUsage("Unknown submission \(unknownID)"))) {
            _ = try await ring.awaitCompletion(FrameSubmissionID(unknownID))
        }
    }

    @Test
    func queueHandoffWaitsBeforeReadingAndSignalsOnlyAfterGPUWrites() async throws {
        let oracle = try MetalOracleHarness()
        let ring = try FrameRing(device: oracle.device)
        let event = try #require(oracle.device.makeSharedEvent())
        let producerQueue = try #require(oracle.device.makeCommandQueue())
        let source = try oracle.makeBuffer(copying: UInt32(0x1122_3344))
        let destination = try oracle.makeBuffer(copying: UInt32(0))
        let readback = try oracle.makeBuffer(copying: UInt32(0))
        let handoff = CoreImageHandoff(event: event, signalValue: 2, waitValue: 1)

        let waitingSlot = try await ring.acquireSlot()
        let ticket = try ring.submit(
            waitingSlot,
            waitingFor: handoff.queueWait.map { [$0] } ?? [],
            signaling: handoff.queueSignal.map { [$0] } ?? [],
        ) { graph throws(MetalPipelineError) in
            try graph.computePass { pass in
                pass.copy(from: source, sourceOffset: 0, to: destination, destinationOffset: 0, size: 4)
            }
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

    @Test
    func frameRingExecutesVectorComputeAndCrossPassWARBarriersAndRejectsTBDRFragmentIntraPassBarrier() async throws {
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
                .line(SIMD2<Float>(8, 16), SIMD2<Float>(24, 16)),
                .line(SIMD2<Float>(24, 16), SIMD2<Float>(24, 48)),
                .line(SIMD2<Float>(24, 48), SIMD2<Float>(8, 48)),
                .line(SIMD2<Float>(8, 48), SIMD2<Float>(8, 16)),
                .line(SIMD2<Float>(40, 8), SIMD2<Float>(56, 8)),
                .line(SIMD2<Float>(56, 8), SIMD2<Float>(56, 40)),
                .line(SIMD2<Float>(56, 40), SIMD2<Float>(40, 40)),
                .line(SIMD2<Float>(40, 40), SIMD2<Float>(40, 8)),
            ],
            fillColor: SIMD4<Float>(1, 0, 0, 1),
        )
        let scene = VectorGeometry.buildScene(paths: [rectPath], viewportWidth: 64, viewportHeight: 64)
        let sceneBuffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: pipelineLibrary)

        let slot = try await ring.acquireSlot()
        let submissionID = try ring.submit(slot, label: "VectorComputeTest") { graph throws(MetalPipelineError) in
            let table = try sceneBuffers.bindResolve(output: targetTexture, into: &graph)
            try graph.computePass(label: "WarmReadPass", usages: [PassResourceUsage(resource: ResourceID(1), access: .read(stages: .dispatch))]) { pass in
                primer.prime(pass.encoder)
                pass.writeTimestamp(counterHeap: counterHeap, index: 0)
            }
            try graph.computePass(label: "VectorPass", usages: [PassResourceUsage(resource: ResourceID(1), access: .write(stages: .dispatch))]) { pass in
                pass.setComputePipelineState(vectorPipeline)
                pass.setArgumentTable(table)
                pass.dispatchThreads(MTLSize(width: 64, height: 64, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                pass.writeTimestamp(counterHeap: counterHeap, index: 1)
            }
        }
        let metrics = try await ring.awaitCompletion(submissionID)
        expectNoDifference(metrics.error, nil)
        #expect(metrics.gpuEndTime >= metrics.gpuStartTime)

        let resolvedData = try counterHeap.resolveCounterRange(0..<2)
        let resolved = try #require(resolvedData)
        let ticks = TimestampPrimer.deduplicatedTicks(from: resolved)
        #expect(!ticks.isEmpty)

        let texels = MetalOracleHarness.readRGBA8Texels(from: targetTexture)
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
        await #expect(throws: MetalPipelineError(subject: "RenderPassScope", reason: .invalidPassUsage("TBDR forbids .fragment or .tile in afterEncoderStages"))) {
            let tbdrSlot = try await ring.acquireSlot()
            _ = try ring.submit(tbdrSlot) { graph throws(MetalPipelineError) in
                try graph.renderPass(descriptor: descriptor) { pass throws(MetalPipelineError) in
                    try pass.barrier(afterEncoderStages: .fragment, beforeEncoderStages: .fragment)
                }
            }
        }
        expectNoDifference(ring.inFlightCount, 0)
    }

    @Test
    func vectorResolveMatchesEvenOddHoleAndNestedClipWithMultiplyAcrossPartialTiles() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary(device: oracle.device)
        let ring = try FrameRing(device: oracle.device)
        let pipeline = try await library.computePipeline(functionName: "vector_resolve_compute")
        let width = 43
        let height = 29
        let scene = VectorGeometry.buildScene(
            paths: [
                VectorPath(
                    segments: rectangleSegments(x: 2, y: 2, width: 33, height: 23),
                    fillColor: SIMD4(0.8, 0.5, 0.25, 1),
                ),
                VectorPath(
                    segments: rectangleSegments(x: 4, y: 3, width: 29, height: 21) + rectangleSegments(x: 12, y: 8, width: 9, height: 8),
                    fillColor: SIMD4(0.25, 0.8, 0.5, 1),
                    fillRule: .evenOdd,
                    blendMode: .multiply,
                    clips: [
                        VectorClip(segments: rectangleSegments(x: 6, y: 4, width: 23, height: 18), opacity: 0.5),
                        VectorClip(segments: rectangleSegments(x: 9, y: 6, width: 18, height: 14), opacity: 0.5),
                    ],
                ),
            ],
            viewportWidth: UInt32(width),
            viewportHeight: UInt32(height),
            tileSize: 8,
        )
        let buffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
        let texture = try oracle.makeTexture(width: width, height: height, usage: [.shaderRead, .shaderWrite])
        let slot = try await ring.acquireSlot()
        let ticket = try ring.submit(slot) { graph throws(MetalPipelineError) in
            let table = try buffers.bindResolve(output: texture, into: &graph)
            try graph.computePass { pass in
                pass.setComputePipelineState(pipeline)
                pass.setArgumentTable(table)
                pass.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            }
        }
        _ = try await ring.awaitCompletion(ticket)
        let actual = MetalOracleHarness.readRGBA8Texels(from: texture)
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
    }

    @Test
    func pipelineLibraryCoalescesConcurrentCompilationsSeparatesIndirectKeyAndSerializesArchive() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library, captureBinariesForArchive: true)

        let concurrentCompute = try await withThrowingTaskGroup(of: (any MTLComputePipelineState).self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await pipelineLibrary.computePipeline(functionName: "clear_glass_effect")
                }
            }
            var collected: [any MTLComputePipelineState] = []
            for try await state in group {
                collected.append(state)
            }
            return collected
        }
        expectNoDifference(concurrentCompute.count, 8)
        let firstCompute = concurrentCompute[0]
        for state in concurrentCompute {
            #expect(state === firstCompute)
        }

        let directParticles = try await pipelineLibrary.computePipeline(functionName: "particle_step", supportIndirectCommandBuffers: false)
        let indirectParticles = try await pipelineLibrary.computePipeline(functionName: "particle_step", supportIndirectCommandBuffers: true)
        #expect(directParticles !== indirectParticles)

        let concurrentRender = try await withThrowingTaskGroup(of: (any MTLRenderPipelineState).self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await pipelineLibrary.renderPipeline(
                        vertexFunction: "radial_menu_vertex",
                        fragmentFunction: "radial_menu_fragment",
                        colorPixelFormats: [.bgra8Unorm],
                        blendModes: [.premultipliedAlpha],
                        unspecialized: true,
                    )
                }
            }
            var collected: [any MTLRenderPipelineState] = []
            for try await state in group {
                collected.append(state)
            }
            return collected
        }
        expectNoDifference(concurrentRender.count, 8)
        let unspecialized = concurrentRender[0]
        for state in concurrentRender {
            #expect(state === unspecialized)
        }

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
            vertexFunction: "radial_menu_vertex",
            fragmentFunction: "radial_menu_fragment",
            colorPixelFormats: [.bgra8Unorm],
            blendModes: [.additive],
            writeMasks: [.red, .all],
        )
        let maxBlendRender = try await pipelineLibrary.renderPipeline(
            vertexFunction: "radial_menu_vertex",
            fragmentFunction: "radial_menu_fragment",
            colorPixelFormats: [.bgra8Unorm],
            blendModes: [.max],
        )
        #expect(additiveRender !== maxBlendRender)

        await #expect(throws: MetalPipelineError(subject: "missing_kernel", reason: .functionNotFound("missing_kernel"))) {
            _ = try await pipelineLibrary.computePipeline(functionName: "missing_kernel")
        }
        await #expect(throws: MetalPipelineError(subject: "missing_ml", reason: .functionNotFound("missing_ml"))) {
            _ = try await pipelineLibrary.machineLearningPipeline(functionName: "missing_ml")
        }

        try await withTemporaryDirectory { directory in
            let archiveURL = directory.appending(path: "captured.metallib")
            try await pipelineLibrary.serializeArchive(to: archiveURL)
            #expect(FileManager.default.fileExists(atPath: archiveURL.path(percentEncoded: false)))
            if ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] != "1" {
                let archiveReader = try PipelineLibrary(device: oracle.device, library: library)
                try await archiveReader.loadArchive(at: archiveURL)
                let reloadedCompute = try await archiveReader.computePipeline(functionName: "clear_glass_effect")
                #expect(reloadedCompute.device === oracle.device)
            }
        }
    }

    @Test
    func counterHeapPoolRejectsDoubleReleaseAtHardwareCap() throws {
        let oracle = try MetalOracleHarness()
        let pool = CounterHeapPool(device: oracle.device)
        var acquired: [any MTL4CounterHeap] = []
        for _ in 0..<CounterHeapPool.maxLiveHeaps {
            acquired.append(try pool.acquire())
        }
        expectNoDifference(pool.liveCount, CounterHeapPool.maxLiveHeaps)
        #expect(throws: MetalPipelineError.self) {
            _ = try pool.acquire()
        }
        let popped = acquired.popLast()
        let first = try #require(popped)
        pool.release(first)
        pool.release(first)
        let recycled = try pool.acquire()
        #expect(recycled === first)
        #expect(throws: MetalPipelineError.self) {
            _ = try pool.acquire()
        }
        pool.release(recycled)
        for heap in acquired {
            pool.release(heap)
        }
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice().map(MTLFXSpatialScalerDescriptor.supportsMetal4FX) ?? false))
    func metalFXReadsNewInputAndMakesScaledPixelsVisibleToNextPass() async throws {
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

        let source = try makeSolidTexture(device: oracle.device, width: 32, height: 32, rgba: (51, 153, 204, 255))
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
        let inputID = ResourceID(1)
        let outputID = ResourceID(2)

        let slot = try await ring.acquireSlot()
        let ticket = try ring.submit(slot) { graph throws(MetalPipelineError) in
            graph.residency.retain(input)
            graph.residency.retain(output)
            try graph.computePass(usages: [PassResourceUsage(resource: inputID, access: .write(stages: .blit))]) { pass in
                pass.copy(from: source, to: input)
            }
            try graph.metalFXPass(usages: [
                PassResourceUsage(resource: inputID, access: .read(stages: .dispatch)),
                PassResourceUsage(resource: outputID, access: .write(stages: .dispatch)),
            ]) { pass in
                pass.encode(scaler)
            }
            try graph.computePass(usages: [PassResourceUsage(resource: outputID, access: .read(stages: .blit))]) { pass in
                pass.copy(from: output, to: readback)
            }
        }
        _ = try await ring.awaitCompletion(ticket)
        let pixels = MetalOracleHarness.readRGBA8Texels(from: readback)
        let expected: [UInt8] = [51, 153, 204, 255]
        let channelError = pixels.enumerated().map { index, value in abs(Int(value) - Int(expected[index % 4])) }.max() ?? Int.max
        #expect(channelError <= 3, "A uniform input is invariant under linear spatial upscaling")
    }

    @Test
    func windowProxyDissolveAtProgressOneLeavesZeroGhostTail() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex",
            fragmentFunction: "window_proxy_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
        )

        let width = 64
        let height = 64
        let sourceTexture = try makeSolidTexture(device: oracle.device, width: width, height: height, rgba: (255, 128, 64, 255))
        let uniforms = rasm_window_proxy_uniforms(
            viewport: makeOverlayViewport(width: width, height: height),
            rim_color: SIMD4<Float>(1, 1, 1, 1),
            shadow_color: SIMD4<Float>(0, 0, 0, 1),
            burn_color: SIMD4<Float>(1, 0.5, 0, 1),
            shadow_feather: 6,
            rim_width: 2,
            hdr_boost: 0,
            burn_ember_width: 1.5,
            shadow_offset: SIMD2<Float>(0, 2),
            mode: .dissolve,
            flags: [],
        )

        let visibleTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let startInstance = rasm_window_proxy_instance(
            bounds: SIMD4<Float>(8, 8, 48, 48),
            target_bounds: SIMD4<Float>(8, 8, 48, 48),
            uv_bounds: SIMD4<Float>(0, 0, 1, 1),
            corner_radii: SIMD4<Float>(4, 4, 4, 4),
            progress: 0,
            opacity: 1,
            pixel_block_size: 4,
            edge_peek_extent: 12,
            feather: 0.2,
            shadow_pad: 8,
            edge: .bottom,
            flags: rasm_window_proxy_flags(rawValue: 3),
        )
        try await renderOverlay(
            ring: ring,
            pipeline: pipeline,
            target: visibleTarget,
            uniforms: uniforms,
            instances: [startInstance],
            texture: sourceTexture,
            vertexCount: 4,
            instanceCount: 1,
        )
        let visibleTexels = MetalOracleHarness.readRGBA8Texels(from: visibleTarget)
        let centerOffset = (32 * width + 32) * 4
        #expect(visibleTexels[centerOffset] >= 245)
        #expect(visibleTexels[centerOffset + 3] >= 250)

        for mode: rasm_window_proxy_mode in [.dissolve, .burn, .wipe, .circle, .edge_peek] {
            let dissolvedTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            var modeUniforms = uniforms
            modeUniforms.mode = mode
            var endInstance = startInstance
            endInstance.progress = 1
            try await renderOverlay(
                ring: ring,
                pipeline: pipeline,
                target: dissolvedTarget,
                uniforms: modeUniforms,
                instances: [endInstance],
                texture: sourceTexture,
                vertexCount: 4,
                instanceCount: 1,
            )
            let dissolvedTexels = MetalOracleHarness.readRGBA8Texels(from: dissolvedTarget)
            let hasGhost: Bool = dissolvedTexels.contains { channel in channel != 0 }
            #expect(!hasGhost, "Expected zero ghost tail at progress == 1.0 for mode \(mode)")
        }

        let midBurnTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let burnUniforms = rasm_window_proxy_uniforms(
            viewport: uniforms.viewport,
            rim_color: uniforms.rim_color,
            shadow_color: uniforms.shadow_color,
            burn_color: SIMD4<Float>(0, 1, 0, 1),
            shadow_feather: uniforms.shadow_feather,
            rim_width: uniforms.rim_width,
            hdr_boost: uniforms.hdr_boost,
            burn_ember_width: uniforms.burn_ember_width,
            shadow_offset: uniforms.shadow_offset,
            mode: .burn,
            flags: uniforms.flags,
        )
        var midBurnInstance = startInstance
        midBurnInstance.progress = 0.5
        try await renderOverlay(
            ring: ring,
            pipeline: pipeline,
            target: midBurnTarget,
            uniforms: burnUniforms,
            instances: [midBurnInstance],
            texture: try makeSolidTexture(device: oracle.device, width: width, height: height, rgba: (0, 0, 0, 255)),
            vertexCount: 4,
            instanceCount: 1,
        )
        let burnTexels = MetalOracleHarness.readRGBA8Texels(from: midBurnTarget)
        let hasGreenEmber: Bool = stride(from: 0, to: burnTexels.count, by: 4).contains { base in
            burnTexels[base + 1] > 20 && burnTexels[base + 3] > 20
        }
        #expect(hasGreenEmber, "Expected burn ember band to render burnColor with hdrBoost == 0")
    }

    @Test
    func radialMenuMatchesClockwiseFromNorthSectorHighlightParity() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "radial_menu_vertex",
            fragmentFunction: "radial_menu_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
        )

        let width = 64
        let height = 64
        let center = SIMD2<Float>(32, 32)
        let segmentCount: UInt32 = 32
        let vertexCount = Int(segmentCount + 1) * 2
        let sectorHalfCos = cos(Float.pi / 8)

        let directions: [(label: String, pointer: SIMD2<Float>, axis: SIMD2<Float>)] = [
            ("North", SIMD2<Float>(32, 14), SIMD2<Float>(0, -1)),
            ("East", SIMD2<Float>(50, 32), SIMD2<Float>(1, 0)),
            ("South", SIMD2<Float>(32, 50), SIMD2<Float>(0, 1)),
            ("West", SIMD2<Float>(14, 32), SIMD2<Float>(-1, 0)),
        ]

        for entry in directions {
            let uniforms = rasm_radial_menu_uniforms(
                viewport: makeOverlayViewport(width: width, height: height),
                primary_color: SIMD4<Float>(0, 1, 0, 1),
                secondary_color: SIMD4<Float>(0, 0, 1, 1),
                border_color: SIMD4<Float>(0, 0, 0, 0),
                glow_color: SIMD4<Float>(0, 0, 0, 0),
                center: center,
                pointer: entry.pointer,
                sector_axis: entry.axis,
                sector_arc: SIMD2<Float>(sectorHalfCos * 0.96, sectorHalfCos),
                time: 0,
                progress: 1,
                inner_radius: 10,
                outer_radius: 26,
                corner_radius: 26,
                border_width: 0,
                deadzone_radius: 6,
                ring_step_width: 0,
                rim_intensity: 0,
                ripple_amplitude: 0,
                hdr_boost: 0,
                entry_scale: 0.84,
                ring_index: 0,
                max_visited_ring: 0,
                segment_count: segmentCount,
                flags: rasm_radial_menu_flags(rawValue: 1 << 2),
            )

            let target = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            try await renderOverlay(
                ring: ring,
                pipeline: pipeline,
                target: target,
                uniforms: uniforms,
                instances: [UInt32](),
                texture: nil,
                vertexCount: vertexCount,
                instanceCount: 1,
            )
            let texels = MetalOracleHarness.readRGBA8Texels(from: target)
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

    @Test
    func focusBorderHollowFrameAndFunctionConstantSpecialization() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let noGlowA = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(0), 1: .bool(false)]),
        )
        let glowPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(5), 1: .bool(true)]),
        )

        let width = 64
        let height = 64
        let uniforms = rasm_focus_border_uniforms(
            viewport: makeOverlayViewport(width: width, height: height),
            time: 0,
            hdr_boost: 0,
            rail_width: 0,
            sheen_width: 0.2,
            style: .solid,
            flags: [],
        )
        let instance = rasm_focus_border_instance(
            bounds: SIMD4<Float>(12, 12, 40, 40),
            corner_radii: SIMD4<Float>(4, 4, 4, 4),
            primary_color: SIMD4<Float>(1, 0, 0, 1),
            secondary_color: SIMD4<Float>(0, 0, 1, 1),
            glow_color: SIMD4<Float>(0, 1, 0, 1),
            thickness: 2,
            glow_radius: 3,
            progress: 1,
            animation_speed: 1,
            rail_offset: 0,
            rail_span: 0,
            alignment: .center,
            flags: [],
        )

        let noGlowTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(
            ring: ring,
            pipeline: noGlowA,
            target: noGlowTarget,
            uniforms: uniforms,
            instances: [instance],
            texture: nil,
            vertexCount: 10,
            instanceCount: 1,
        )
        let noGlowTexels = MetalOracleHarness.readRGBA8Texels(from: noGlowTarget)
        let centerIdx = (32 * width + 32) * 4
        let outerGlowProbeIdx = (8 * width + 32) * 4
        let topBorderIdx = (12 * width + 32) * 4
        let leftBorderIdx = (32 * width + 12) * 4
        expectNoDifference(noGlowTexels[centerIdx + 3], 0)
        expectNoDifference(noGlowTexels[outerGlowProbeIdx + 3], 0)
        #expect(noGlowTexels[topBorderIdx] >= 245 && noGlowTexels[topBorderIdx + 3] >= 245)
        #expect(noGlowTexels[leftBorderIdx] >= 245 && noGlowTexels[leftBorderIdx + 3] >= 245)

        let glowTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(
            ring: ring,
            pipeline: glowPipeline,
            target: glowTarget,
            uniforms: uniforms,
            instances: [instance],
            texture: nil,
            vertexCount: 10,
            instanceCount: 1,
        )
        let glowTexels = MetalOracleHarness.readRGBA8Texels(from: glowTarget)
        expectNoDifference(glowTexels[centerIdx + 3], 0)
        #expect(glowTexels[outerGlowProbeIdx + 1] > 0 && glowTexels[outerGlowProbeIdx + 3] > 0)
    }

    @Test
    func zoneOverlaySpannedZoneFieldAndTilingGuideParity() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let zoneOverlayPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex",
            fragmentFunction: "zone_overlay_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
        )
        let zoneFieldPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_field_vertex",
            fragmentFunction: "zone_field_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
        )
        let guidePipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex",
            fragmentFunction: "tiling_guide_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
        )

        let width = 64
        let height = 64
        let baseUniforms = rasm_zone_pass_uniforms(
            viewport: makeOverlayViewport(width: width, height: height),
            glow_color: SIMD4<Float>(0, 0, 0, 0),
            shadow_color: SIMD4<Float>(0, 0, 0, 0),
            morph_k: 12,
            shadow_feather: 0,
            hdr_boost: 0,
            glass_rim_intensity: 0.25,
            zone_offset: 0,
            zone_count: 2,
            appearance: .system,
            flags: [],
        )

        let quadZones = [
            rasm_zone_instance(
                bounds: SIMD4<Float>(4, 4, 20, 20),
                corner_radii: SIMD4<Float>(2, 2, 2, 2),
                fill_color: SIMD4<Float>(1, 0, 0, 1),
                accent_color: SIMD4<Float>(1, 0, 0, 1),
                border_color: SIMD4<Float>(1, 0, 0, 1),
                border_width: 1,
                glow_radius: 0,
                sensitivity_halo: 0,
                halo_width: 1,
                progress: 1,
                state_flags: [],
                shadow_offset: .zero,
            ),
            rasm_zone_instance(
                bounds: SIMD4<Float>(40, 40, 20, 20),
                corner_radii: SIMD4<Float>(2, 2, 2, 2),
                fill_color: SIMD4<Float>(0, 1, 0, 1),
                accent_color: SIMD4<Float>(0, 1, 0, 1),
                border_color: SIMD4<Float>(0, 1, 0, 1),
                border_width: 1,
                glow_radius: 0,
                sensitivity_halo: 0,
                halo_width: 1,
                progress: 1,
                state_flags: [],
                shadow_offset: .zero,
            ),
        ]

        let quadTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(
            ring: ring,
            pipeline: zoneOverlayPipeline,
            target: quadTarget,
            uniforms: baseUniforms,
            instances: quadZones,
            texture: nil,
            vertexCount: 4,
            instanceCount: 2,
        )
        let quadTexels = MetalOracleHarness.readRGBA8Texels(from: quadTarget)
        #expect(quadTexels[(14 * width + 14) * 4] >= 245)
        #expect(quadTexels[(50 * width + 50) * 4 + 1] >= 245)
        expectNoDifference(quadTexels[(32 * width + 32) * 4 + 3], 0)

        var fieldUniforms = baseUniforms
        fieldUniforms.zone_offset = 1
        fieldUniforms.zone_count = 2
        let spannedFlags = rasm_zone_flags(rawValue: 6)
        let z0 = rasm_zone_instance(
            bounds: SIMD4<Float>(2, 2, 12, 12),
            corner_radii: SIMD4<Float>(2, 2, 2, 2),
            fill_color: SIMD4<Float>(1, 1, 1, 1),
            accent_color: SIMD4<Float>(1, 1, 1, 1),
            border_color: SIMD4<Float>(1, 1, 1, 1),
            border_width: 1,
            glow_radius: 0,
            sensitivity_halo: 0,
            halo_width: 1,
            progress: 1,
            state_flags: spannedFlags,
            shadow_offset: .zero,
        )
        let z1 = rasm_zone_instance(
            bounds: SIMD4<Float>(16, 24, 14, 16),
            corner_radii: SIMD4<Float>(2, 2, 2, 2),
            fill_color: SIMD4<Float>(0, 0.5, 1, 1),
            accent_color: SIMD4<Float>(0, 0.5, 1, 1),
            border_color: SIMD4<Float>(0, 0.5, 1, 1),
            border_width: 1,
            glow_radius: 0,
            sensitivity_halo: 0,
            halo_width: 1,
            progress: 1,
            state_flags: spannedFlags,
            shadow_offset: .zero,
        )
        let z2 = rasm_zone_instance(
            bounds: SIMD4<Float>(34, 24, 14, 16),
            corner_radii: SIMD4<Float>(2, 2, 2, 2),
            fill_color: SIMD4<Float>(0, 0.5, 1, 1),
            accent_color: SIMD4<Float>(0, 0.5, 1, 1),
            border_color: SIMD4<Float>(0, 0.5, 1, 1),
            border_width: 1,
            glow_radius: 0,
            sensitivity_halo: 0,
            halo_width: 1,
            progress: 1,
            state_flags: spannedFlags,
            shadow_offset: .zero,
        )
        let z3 = rasm_zone_instance(
            bounds: SIMD4<Float>(50, 50, 12, 12),
            corner_radii: SIMD4<Float>(2, 2, 2, 2),
            fill_color: SIMD4<Float>(1, 1, 1, 1),
            accent_color: SIMD4<Float>(1, 1, 1, 1),
            border_color: SIMD4<Float>(1, 1, 1, 1),
            border_width: 1,
            glow_radius: 0,
            sensitivity_halo: 0,
            halo_width: 1,
            progress: 1,
            state_flags: spannedFlags,
            shadow_offset: .zero,
        )
        let fieldZones: [rasm_zone_instance] = [z0, z1, z2, z3]

        let fieldTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(
            ring: ring,
            pipeline: zoneFieldPipeline,
            target: fieldTarget,
            uniforms: fieldUniforms,
            instances: fieldZones,
            texture: nil,
            vertexCount: 4,
            instanceCount: 1,
        )
        let fieldTexels = MetalOracleHarness.readRGBA8Texels(from: fieldTarget)
        expectNoDifference(fieldTexels[(8 * width + 8) * 4 + 3], 0)
        expectNoDifference(fieldTexels[(56 * width + 56) * 4 + 3], 0)
        #expect(fieldTexels[(32 * width + 23) * 4 + 3] >= 245)
        #expect(fieldTexels[(32 * width + 41) * 4 + 3] >= 245)
        #expect(fieldTexels[(32 * width + 32) * 4 + 3] > 0)

        let guide = rasm_tiling_guide_instance(
            bounds: SIMD4<Float>(8, 8, 48, 48),
            primary_color: SIMD4<Float>(1, 1, 1, 1),
            secondary_color: SIMD4<Float>(0, 1, 0, 1),
            pointer: SIMD2<Float>(48, 32),
            line_width: 2,
            center_ratio: 0.25,
            corner_radius: 4,
            progress: 1,
            kind: .drop_zone,
            active_sector: 2,
        )
        let guideTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        try await renderOverlay(
            ring: ring,
            pipeline: guidePipeline,
            target: guideTarget,
            uniforms: baseUniforms,
            instances: [guide],
            texture: nil,
            vertexCount: 4,
            instanceCount: 1,
        )
        let guideTexels = MetalOracleHarness.readRGBA8Texels(from: guideTarget)
        #expect(guideTexels[(32 * width + 48) * 4 + 1] >= 90)
        #expect(guideTexels[(32 * width + 48) * 4 + 3] >= 90)
        expectNoDifference(guideTexels[(32 * width + 16) * 4 + 3], 0)
    }

    @Test
    func windowProxyGenieFourEdgesAndOffBoundsTargetPreserveQuadrantsAndZeroTail() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex",
            fragmentFunction: "window_proxy_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1)]),
        )

        let width = 64
        let height = 64
        let quadrantTexture = try makeQuadrantTexture(device: oracle.device, width: 64, height: 64)
        let uniforms = rasm_window_proxy_uniforms(
            viewport: makeOverlayViewport(width: width, height: height),
            rim_color: SIMD4<Float>(0, 0, 0, 0),
            shadow_color: SIMD4<Float>(0, 0, 0, 0),
            burn_color: SIMD4<Float>(0, 0, 0, 0),
            shadow_feather: 0,
            rim_width: 0,
            hdr_boost: 0,
            burn_ember_width: 1.5,
            shadow_offset: .zero,
            mode: .genie,
            flags: [],
        )

        let edgeCases: [(edge: rasm_edge_direction, targetBounds: SIMD4<Float>, funnelProbe: (x: Int, y: Int), expectedRGB: (UInt8, UInt8, UInt8))] = [
            (.bottom, SIMD4<Float>(28, 54, 8, 8), (30, 58), (0, 0, 255)),
            (.top, SIMD4<Float>(28, 2, 8, 8), (30, 6), (255, 0, 0)),
            (.left, SIMD4<Float>(2, 28, 8, 8), (6, 30), (255, 0, 0)),
            (.right, SIMD4<Float>(54, 28, 8, 8), (58, 30), (0, 255, 0)),
        ]

        for edgeCase in edgeCases {
            let midInstance = rasm_window_proxy_instance(
                bounds: SIMD4<Float>(16, 16, 32, 32),
                target_bounds: edgeCase.targetBounds,
                uv_bounds: SIMD4<Float>(0, 0, 1, 1),
                corner_radii: SIMD4<Float>(2, 2, 2, 2),
                progress: 0.45,
                opacity: 1,
                pixel_block_size: 2,
                edge_peek_extent: 6,
                feather: 0.2,
                shadow_pad: 0,
                edge: edgeCase.edge,
                flags: [],
            )
            let midTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            try await renderOverlay(
                ring: ring,
                pipeline: pipeline,
                target: midTarget,
                uniforms: uniforms,
                instances: [midInstance],
                texture: quadrantTexture,
                vertexCount: 4,
                instanceCount: 1,
            )
            let midTexels = MetalOracleHarness.readRGBA8Texels(from: midTarget)
            let probeIdx = (edgeCase.funnelProbe.y * width + edgeCase.funnelProbe.x) * 4
            #expect(midTexels[probeIdx + 3] >= 240)
            let expected = [edgeCase.expectedRGB.0, edgeCase.expectedRGB.1, edgeCase.expectedRGB.2]
            let actual = Array(midTexels[probeIdx..<(probeIdx + 3)])
            for (channel, (got, want)) in zip(actual, expected).enumerated() {
                #expect(abs(Int(got) - Int(want)) <= 75, "Edge \(edgeCase.edge) channel \(channel)")
            }

            var endInstance = midInstance
            endInstance.progress = 1
            let endTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
            try await renderOverlay(
                ring: ring,
                pipeline: pipeline,
                target: endTarget,
                uniforms: uniforms,
                instances: [endInstance],
                texture: quadrantTexture,
                vertexCount: 4,
                instanceCount: 1,
            )
            let endTexels = MetalOracleHarness.readRGBA8Texels(from: endTarget)
            #expect(!endTexels.contains { channel in channel != 0 })
        }
    }

    @Test
    func sixKViewportAndSmallGlowProduceFiniteOutputsWithoutHalfOverflow() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let focusPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba16Float],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(5), 1: .bool(true)]),
        )
        let zonePipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex",
            fragmentFunction: "zone_overlay_fragment",
            colorPixelFormats: [.rgba16Float],
            blendModes: [.premultipliedAlpha],
        )

        let targetWidth = 64
        let targetHeight = 64
        let viewport = makeOverlayViewport(width: 6_016, height: 3_384, pixelScale: 2)

        let focusTarget = try oracle.makeTexture(width: targetWidth, height: targetHeight, pixelFormat: .rgba16Float, usage: [.renderTarget, .shaderRead])
        let focusUniforms = rasm_focus_border_uniforms(
            viewport: viewport,
            time: 0,
            hdr_boost: 0.5,
            rail_width: 0,
            sheen_width: 0.2,
            style: .glow,
            flags: [],
        )
        let focusInstance = rasm_focus_border_instance(
            bounds: SIMD4<Float>(4_000, 2_000, 1_900, 1_300),
            corner_radii: SIMD4<Float>(64, 64, 64, 64),
            primary_color: SIMD4<Float>(0.2, 0.7, 1.0, 1.0),
            secondary_color: SIMD4<Float>(0.8, 0.3, 1.0, 1.0),
            glow_color: SIMD4<Float>(0.3, 0.9, 1.0, 0.8),
            thickness: 120,
            glow_radius: 0.02,
            progress: 1,
            animation_speed: 1,
            rail_offset: 0,
            rail_span: 0,
            alignment: .outside,
            flags: [],
        )
        try await renderOverlay(
            ring: ring,
            pipeline: focusPipeline,
            target: focusTarget,
            uniforms: focusUniforms,
            instances: [focusInstance],
            texture: nil,
            vertexCount: 10,
            instanceCount: 1,
        )
        let focusSample = readRGBA16FloatTexel(from: focusTarget, x: 41, y: 50)
        let focusFar = readRGBA16FloatTexel(from: focusTarget, x: 4, y: 4)
        let focusFinite = focusSample.allSatisfy(\.isFinite) && focusFar.allSatisfy(\.isFinite)
        #expect(focusFinite)
        #expect(focusSample[3] > 0.5)
        expectNoDifference(focusFar[3], 0)

        let zoneTarget = try oracle.makeTexture(width: targetWidth, height: targetHeight, pixelFormat: .rgba16Float, usage: [.renderTarget, .shaderRead])
        let zoneUniforms = rasm_zone_pass_uniforms(
            viewport: viewport,
            glow_color: SIMD4<Float>(0.2, 0.8, 1.0, 0.9),
            shadow_color: SIMD4<Float>(0, 0, 0, 0.5),
            morph_k: 16,
            shadow_feather: 8,
            hdr_boost: 0.25,
            glass_rim_intensity: 0.25,
            zone_offset: 0,
            zone_count: 1,
            appearance: .glass,
            flags: rasm_zone_flags(rawValue: 1 << 6),
        )
        let zoneInstance = rasm_zone_instance(
            bounds: SIMD4<Float>(4_000, 2_000, 1_900, 1_300),
            corner_radii: SIMD4<Float>(64, 64, 64, 64),
            fill_color: SIMD4<Float>(0.1, 0.3, 0.8, 0.7),
            accent_color: SIMD4<Float>(0.4, 0.8, 1.0, 0.8),
            border_color: SIMD4<Float>(1, 1, 1, 0.9),
            border_width: 2,
            glow_radius: 0.02,
            sensitivity_halo: 6,
            halo_width: 1,
            progress: 1,
            state_flags: rasm_zone_flags(rawValue: (1 << 1) | (1 << 6)),
            shadow_offset: SIMD2<Float>(0, 4),
        )
        try await renderOverlay(
            ring: ring,
            pipeline: zonePipeline,
            target: zoneTarget,
            uniforms: zoneUniforms,
            instances: [zoneInstance],
            texture: nil,
            vertexCount: 4,
            instanceCount: 1,
        )
        let zoneCorner = readRGBA16FloatTexel(from: zoneTarget, x: 42, y: 38)
        let zoneInside = readRGBA16FloatTexel(from: zoneTarget, x: 52, y: 50)
        let cornerFinite = zoneCorner.allSatisfy(\.isFinite)
        let insideFinite = zoneInside.allSatisfy(\.isFinite)
        #expect(cornerFinite)
        #expect(insideFinite)
        #expect(zoneInside[3] > 0.5)
    }

    @Test
    func pipelineLibrarySpecializesOverlayModesAndDeduplicatesEquivalentConstants() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)

        let rotatingPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1), 1: .bool(false)]),
        )
        let cachedRotating = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1), 1: .bool(false)]),
        )
        let reversedOrderRotating = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([1: .bool(false), 0: .uint32(1)]),
        )
        let defaultNilConstants = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: nil,
        )
        let defaultEmptyConstants = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants(),
        )
        let auroraPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(2), 1: .bool(false)]),
        )
        let rotatingGlowPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1), 1: .bool(true)]),
        )
        #expect(rotatingPipeline === cachedRotating)
        #expect(rotatingPipeline === reversedOrderRotating)
        #expect(defaultNilConstants === defaultEmptyConstants)
        #expect(rotatingPipeline !== auroraPipeline)
        #expect(rotatingPipeline !== rotatingGlowPipeline)

        let dissolveProxy = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex",
            fragmentFunction: "window_proxy_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(2)]),
        )
        let burnProxy = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex",
            fragmentFunction: "window_proxy_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(3)]),
        )
        #expect(dissolveProxy !== burnProxy)

        let glassZone = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex",
            fragmentFunction: "zone_overlay_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(1)]),
        )
        let customZone = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex",
            fragmentFunction: "zone_overlay_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([0: .uint32(2)]),
        )
        #expect(glassZone !== customZone)

        let dropGuide = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex",
            fragmentFunction: "tiling_guide_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([1: .uint32(0)]),
        )
        let splitGuide = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex",
            fragmentFunction: "tiling_guide_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
            functionConstants: FunctionConstants([1: .uint32(1)]),
        )
        #expect(dropGuide !== splitGuide)
    }

    @Test
    func layerEffectsSignedDistanceMatchesBruteForceForConcaveMaskWithHole() async throws {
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
        let source = try makeMaskTexture(device: oracle.device, width: width, height: height, foreground: foreground)
        let seeds = try oracle.makeTexture(width: width, height: height, pixelFormat: .rg32Float, usage: [.shaderRead, .shaderWrite])
        let horizontal = try oracle.makeTexture(width: width, height: height, pixelFormat: .rg32Float, usage: [.shaderRead, .shaderWrite])
        let field = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let output = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.shaderRead, .shaderWrite])
        let overflow = try #require(oracle.device.makeBuffer(length: 16, options: .storageModePrivate))

        let initPipeline = try await pipelineLibrary.computePipeline(functionName: "edt_init_alpha")
        let rowPipeline = try await pipelineLibrary.computePipeline(functionName: "edt_row_pass")
        let colPipeline = try await pipelineLibrary.computePipeline(functionName: "edt_col_pass")
        let compositePipeline = try await pipelineLibrary.computePipeline(functionName: "layer_effects_composite")
        let edtUniforms = rasm_edt_uniforms(width: UInt32(width), height: UInt32(height), alpha_threshold: 0.5, invert_mask: 0)
        let layerUniforms = rasm_layer_effect_uniforms(
            drop_shadow_color: .zero,
            inner_shadow_color: .zero,
            outer_glow_color: .zero,
            inner_glow_color: .zero,
            stroke_color: SIMD4<Float>(1, 0, 0, 1),
            bevel_highlight_color: .zero,
            bevel_shadow_color: .zero,
            drop_shadow_offset: .zero,
            inner_shadow_offset: .zero,
            drop_shadow_radius: 0,
            inner_shadow_radius: 0,
            outer_glow_radius: 0,
            inner_glow_radius: 0,
            stroke_width: 4,
            bevel_depth: 0,
            stroke_position: .outside,
            flags: rasm_layer_effect_flags(rawValue: 1 << 4),
        )

        let slot = try await ring.acquireSlot()
        let ticket = try ring.submit(slot, label: "LayerEffectsEDT") { graph throws(MetalPipelineError) in
            let edtSlice = try graph.scratch.allocate(edtUniforms)
            let layerSlice = try graph.scratch.allocate(layerUniforms)

            let initTable = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 1, textures: 2))
            let initWriter = ArgumentTableWriter(table: initTable)
            initWriter.setTexture(seeds, at: 0, residency: &graph.residency)
            initWriter.setTexture(source, at: 1, residency: &graph.residency)
            initWriter.setAddress(edtSlice.gpuAddress, at: 0)

            let rowTable = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 2, textures: 2))
            let rowWriter = ArgumentTableWriter(table: rowTable)
            rowWriter.setTexture(horizontal, at: 0, residency: &graph.residency)
            rowWriter.setTexture(seeds, at: 1, residency: &graph.residency)
            rowWriter.setAddress(edtSlice.gpuAddress, at: 0)
            rowWriter.setBuffer(overflow, at: 1, residency: &graph.residency)

            let colTable = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 2, textures: 2))
            let colWriter = ArgumentTableWriter(table: colTable)
            colWriter.setTexture(field, at: 0, residency: &graph.residency)
            colWriter.setTexture(horizontal, at: 1, residency: &graph.residency)
            colWriter.setAddress(edtSlice.gpuAddress, at: 0)
            colWriter.setBuffer(overflow, at: 1, residency: &graph.residency)

            let compositeTable = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 1, textures: 3))
            let compositeWriter = ArgumentTableWriter(table: compositeTable)
            compositeWriter.setTexture(output, at: 0, residency: &graph.residency)
            compositeWriter.setTexture(source, at: 1, residency: &graph.residency)
            compositeWriter.setTexture(field, at: 2, residency: &graph.residency)
            compositeWriter.setAddress(layerSlice.gpuAddress, at: 0)

            let tgBytes = ((2 * max(width, height) * 4 + 15) / 16) * 16
            try graph.computePass(label: "LayerEffectsEDT") { pass in
                pass.setComputePipelineState(initPipeline)
                pass.setArgumentTable(initTable)
                pass.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)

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
        let edtTexels = MetalOracleHarness.readRGBA8Texels(from: output)
        let fieldValues = readRGBA32FloatTexels(from: field)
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
        let normalProbes: [(x: Int, y: Int, expected: SIMD2<Float>)] = [
            (9, 2, SIMD2(0, -1)), (4, 7, SIMD2(-1, 0)), (12, 10, SIMD2(1, 0)),
            (6, 16, SIMD2(-1, 0)), (25, 12, SIMD2(0, 1)),
        ]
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

    @Test
    func radialStepRingsHighlightOnlyTheActiveRing() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)
        let radialPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "radial_menu_vertex",
            fragmentFunction: "radial_menu_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendModes: [.premultipliedAlpha],
        )
        let radialTarget = try oracle.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let radialUniforms = rasm_radial_menu_uniforms(
            viewport: makeOverlayViewport(width: 64, height: 64),
            primary_color: SIMD4<Float>(0, 0, 1, 1),
            secondary_color: SIMD4<Float>(0, 0, 1, 1),
            border_color: SIMD4<Float>(0, 0, 0, 0),
            glow_color: SIMD4<Float>(0, 1, 0, 1),
            center: SIMD2<Float>(32, 32),
            pointer: SIMD2<Float>(32, 12),
            sector_axis: SIMD2<Float>(0, -1),
            sector_arc: SIMD2<Float>(0.9, 0.96),
            time: 0,
            progress: 1,
            inner_radius: 10,
            outer_radius: 28,
            corner_radius: 28,
            border_width: 0,
            deadzone_radius: 5,
            ring_step_width: 8,
            rim_intensity: 0,
            ripple_amplitude: 0,
            hdr_boost: 0,
            entry_scale: 0.84,
            ring_index: 1,
            max_visited_ring: 2,
            segment_count: 32,
            flags: rasm_radial_menu_flags(rawValue: 1 << 2),
        )
        try await renderOverlay(
            ring: ring,
            pipeline: radialPipeline,
            target: radialTarget,
            uniforms: radialUniforms,
            instances: [UInt32](),
            texture: nil,
            vertexCount: 66,
            instanceCount: 1,
        )
        let radialTexels = MetalOracleHarness.readRGBA8Texels(from: radialTarget)
        let activeRingIdx = (12 * 64 + 32) * 4
        let inactiveRingIdx = (19 * 64 + 32) * 4
        #expect(radialTexels[activeRingIdx + 1] > radialTexels[inactiveRingIdx + 1])
    }
}

// --- [OPERATIONS] -------------------------------------------------------------------------

private func rectangleSegments(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] {
    let corners = [SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]
    return zip(corners, Array(corners.dropFirst()) + [corners[0]]).map { start, end in .line(start, end) }
}

private func makeOverlayViewport(width: Int, height: Int, pixelScale: Float = 1) -> rasm_overlay_viewport {
    rasm_overlay_viewport(inv_size: SIMD2<Float>(1 / Float(width), 1 / Float(height)), pixel_scale: pixelScale, inv_pixel_scale: 1 / pixelScale)
}

private func makeMaskTexture(device: any MTLDevice, width: Int, height: Int, foreground: [Bool]) throws(MetalOracleError) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm,
        width: width,
        height: height,
        mipmapped: false,
    )
    descriptor.storageMode = .shared
    descriptor.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: descriptor) else {
        throw .resourceCreationFailed("MTLTexture (\(width)x\(height))")
    }
    let bytes: [UInt8] = foreground.flatMap { inside in
        inside ? [0, 0, 255, 255] : [0, 0, 0, 0]
    }
    bytes.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
            unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: width * 4)
        }
    }
    return texture
}

private func makeQuadrantTexture(device: any MTLDevice, width: Int, height: Int) throws(MetalOracleError) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm,
        width: width,
        height: height,
        mipmapped: false,
    )
    descriptor.storageMode = .shared
    descriptor.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: descriptor) else {
        throw .resourceCreationFailed("MTLTexture (\(width)x\(height))")
    }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let halfX = width / 2
    let halfY = height / 2
    for y in 0..<height {
        for x in 0..<width {
            let base = (y * width + x) * 4
            switch (x < halfX, y < halfY) {
                case (true, true): (bytes[base], bytes[base + 1], bytes[base + 2], bytes[base + 3]) = (255, 0, 0, 255)
                case (false, true): (bytes[base], bytes[base + 1], bytes[base + 2], bytes[base + 3]) = (0, 255, 0, 255)
                case (true, false): (bytes[base], bytes[base + 1], bytes[base + 2], bytes[base + 3]) = (0, 0, 255, 255)
                case (false, false): (bytes[base], bytes[base + 1], bytes[base + 2], bytes[base + 3]) = (255, 255, 255, 255)
            }
        }
    }
    bytes.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
            unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: width * 4)
        }
    }
    return texture
}

private func readRGBA32FloatTexels(from texture: any MTLTexture) -> [SIMD4<Float>] {
    var result = [SIMD4<Float>](repeating: .zero, count: texture.width * texture.height)
    result.withUnsafeMutableBytes { raw in
        if let base = raw.baseAddress {
            unsafe texture.getBytes(
                base,
                bytesPerRow: texture.width * MemoryLayout<SIMD4<Float>>.stride,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0,
            )
        }
    }
    return result
}

private func readRGBA16FloatTexel(from texture: any MTLTexture, x: Int, y: Int) -> [Float] {
    var raw = [UInt16](repeating: 0, count: 4)
    raw.withUnsafeMutableBytes { destination in
        if let base = destination.baseAddress {
            unsafe texture.getBytes(
                base,
                bytesPerRow: 8,
                from: MTLRegionMake2D(x, y, 1, 1),
                mipmapLevel: 0,
            )
        }
    }
    return raw.map { bits in Float(Float16(bitPattern: bits)) }
}

private func makeSolidTexture(
    device: any MTLDevice,
    width: Int,
    height: Int,
    rgba: (UInt8, UInt8, UInt8, UInt8),
) throws(MetalOracleError) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm,
        width: width,
        height: height,
        mipmapped: false,
    )
    descriptor.storageMode = .shared
    descriptor.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: descriptor) else {
        throw .resourceCreationFailed("MTLTexture (\(width)x\(height))")
    }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for pixel in 0..<(width * height) {
        let base = pixel * 4
        bytes[base] = rgba.0
        bytes[base + 1] = rgba.1
        bytes[base + 2] = rgba.2
        bytes[base + 3] = rgba.3
    }
    bytes.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
            unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: width * 4)
        }
    }
    return texture
}

private struct OverlayBindingLayout: ShaderBindingLayout {
    struct Parameters: BitwiseCopyable {
        let uniformAddress: MTLGPUAddress
        let instanceAddress: MTLGPUAddress
        let textureID: MTLResourceID?
    }

    static let tableSizes = ArgumentTableSizes(buffers: 2, textures: 1)

    static func bind(
        _ parameters: borrowing Parameters,
        into table: borrowing ArgumentTableWriter,
        scratch _: inout ScratchArena,
        residency _: inout RecordingResidency,
    ) throws(MetalPipelineError) {
        table.setAddress(parameters.uniformAddress, at: 0)
        if parameters.instanceAddress != 0 {
            table.setAddress(parameters.instanceAddress, at: 1)
        }
        if let textureID = parameters.textureID {
            table.setTexture(textureID, at: 0)
        }
    }
}

private func renderOverlay<Uniforms: BitwiseCopyable, Instance: BitwiseCopyable>(
    ring: FrameRing,
    pipeline: any MTLRenderPipelineState,
    target: any MTLTexture,
    uniforms: Uniforms,
    instances: [Instance],
    texture: (any MTLTexture)?,
    vertexCount: Int,
    instanceCount: Int,
) async throws(MetalPipelineError) {
    let descriptor = MTL4RenderPassDescriptor()
    descriptor.colorAttachments[0].texture = target
    descriptor.colorAttachments[0].loadAction = .clear
    descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    descriptor.colorAttachments[0].storeAction = .store

    let slot = try await ring.acquireSlot()
    let submissionID = try ring.submit(slot, label: "OverlayOracleRender") { graph throws(MetalPipelineError) in
        let uniformSlice = try graph.scratch.allocate(uniforms)
        let instanceAddress: MTLGPUAddress =
            if instances.isEmpty {
                0
            } else {
                try graph.scratch.allocate(instances.span).gpuAddress
            }
        graph.residency.retain(target)
        if let texture {
            graph.residency.retain(texture)
        }
        let table = try graph.bindLayout(
            OverlayBindingLayout.self,
            parameters: OverlayBindingLayout.Parameters(
                uniformAddress: uniformSlice.gpuAddress,
                instanceAddress: instanceAddress,
                textureID: texture?.gpuResourceID,
            ),
        )
        try graph.renderPass(descriptor: descriptor, label: "OverlayPass") { pass in
            pass.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(target.width), height: Double(target.height), znear: 0, zfar: 1))
            pass.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
            pass.setRenderPipelineState(pipeline)
            pass.setArgumentTable(table, atStages: [.vertex, .fragment])
            pass.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: vertexCount, instanceCount: instanceCount)
        }
    }
    let metrics = try await ring.awaitCompletion(submissionID)
    if let gpuError = metrics.error {
        throw MetalPipelineError(subject: "OverlayOracleRender", reason: .submissionFailed(submissionID.rawValue, gpuError))
    }
}
