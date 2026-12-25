internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import MetalFX
internal import QuartzCore
internal import ShadingLayout
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing
internal import VectorLayout
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class ManualTaskExecutor: TaskExecutor, SerialExecutor, Sendable {
    private let jobs = Mutex<[UnownedJob]>([])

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

private func rectangleSegments(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] {
    let corners = [SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]
    return zip(corners, Array(corners.dropFirst()) + [corners[0]]).map { start, end in .line(start, end) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct MetalPipelineHardwareTests {
    @Test func reflectsEveryVectorResolveBufferAtItsShaderIndex() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary.loadEffectsLibrary(device: device)
        let pipelineLibrary = try PipelineLibrary(device: device, library: library)

        let vectorResolve = try await pipelineLibrary.reflectComputeBindings(functionName: "vector_resolve_compute")
        try vectorResolve.expectBuffer(VectorTileUniforms.self, at: 0, fields: [\.backgroundColor, \.viewportWidth, \.viewportHeight, \.tileSize, \.primitiveCount])
        try vectorResolve.expectBuffer(
            VectorPrimitive.self, at: 1, fields: [\.bounds, \.fillColor, \.strokeColor, \.pointOffset, \.quadCount, \.strokeWidth, \.fillRule, \.blendMode, \.fillImage, \.strokeImage])
        try vectorResolve.expectBuffer(UInt32.self, at: 2)
        try vectorResolve.expectBuffer(VectorTileBin.self, at: 3, fields: [\.offset, \.count])
        try vectorResolve.expectBuffer(UInt32.self, at: 4)
        try vectorResolve.expectBuffer(VectorClipSpan.self, at: 5, fields: [\.offset, \.count])
        try vectorResolve.expectBuffer(VectorClipRecord.self, at: 6, fields: [\.bounds, \.pointOffset, \.quadCount, \.opacity, \.fillRule])
    }

    @Test func scratchArenaAlignsNonPowerOfTwoGrowsAndResetsWithoutShrinking() throws {
        let device = try GPU.current.device
        var arena = ScratchArena(device: device, initialCapacity: 4_096)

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
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)

        let sharedTexture = try device.output(.rgba8, 16, 16)
        var pool = ArgumentTablePool(device: device)
        var tableResidency = RecordingResidency()
        let firstTable = try pool.acquire(residency: &tableResidency, buffers: [.address(0), .address(0)], textures: [sharedTexture, nil])
        pool.reset()
        let recycledTable = try pool.acquire(residency: &tableResidency, buffers: [.address(0), .address(0)], textures: [nil, sharedTexture])
        #expect(firstTable === recycledTable)
        pool.reset()

        let memorylessDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 16, height: 16, mipmapped: false)
        memorylessDescriptor.storageMode = .memoryless
        memorylessDescriptor.usage = .renderTarget
        let memorylessTexture = try #require(device.makeTexture(descriptor: memorylessDescriptor))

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
            layer.device = device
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
            let scopedSet = try device.makeResidencySet(descriptor: descriptor)
            try ring.residency.attachSet(scopedSet, to: ring.commandQueue, owner: host, evictable: false)
            expectNoDifference(ring.residency.activeQueueSetCount, 3)
        }
        let replacementLayer = CAMetalLayer()
        replacementLayer.device = device
        try ring.residency.attachLayer(replacementLayer, to: ring.commandQueue)
        expectNoDifference(ring.residency.activeQueueSetCount, 3)
        ring.residency.detachLayer(replacementLayer, from: ring.commandQueue)

        let pinnedSets = try (0..<30).map { index in
            let descriptor = MTLResidencySetDescriptor()
            descriptor.label = "Pinned.\(index)"
            descriptor.initialCapacity = 1
            let set = try device.makeResidencySet(descriptor: descriptor)
            try ring.residency.attachSet(set, to: ring.commandQueue, evictable: false)
            return set
        }
        expectNoDifference(ring.residency.activeQueueSetCount, ResidencyLedger.maximumQueueResidencySets)

        let overflowLayer = CAMetalLayer()
        overflowLayer.device = device
        #expect(throws: RenderingError.unmet(.capacity(ResidencyLedger.maximumQueueResidencySets + 1, limit: ResidencyLedger.maximumQueueResidencySets))) {
            try ring.residency.attachLayer(overflowLayer, to: ring.commandQueue)
        }
        pinnedSets.forEach { set in ring.residency.detachSet(set, from: ring.commandQueue) }
        expectNoDifference(ring.residency.activeQueueSetCount, 2)
    }

    @Test func frameRingHandlesTripleBufferContentionCancellationAndFaultRecovery() async throws {
        let device = try GPU.current.device
        let nextError = Mutex<NSError?>(nil)
        let ring = try FrameRing(device: device, configuration: .standard) { error in error ?? nextError.withLock { exchange(&$0, with: nil) } }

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
        #expect(throws: RenderingError.cancelled) { _ = try cancelledOutcome.get() }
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

        let drained = try #require(device.makeSharedEvent())
        let syntheticError = NSError(domain: "MetalPipelineTest", code: 42)
        nextError.withLock { $0 = syntheticError }
        let secondTicket = try await ring.submit(label: "FaultQuarantineCheck", signaling: [QueueEventSignal(event: drained, value: 1)]) { _ in }

        await #expect(throws: RenderingError.submissionFailed(secondTicket.id, syntheticError)) { _ = try await ring.awaitCompletion(secondTicket) }
        expectNoDifference(ring.faultedSubmissionID, secondTicket.id)
        #expect(throws: RenderingError.ringFaulted(secondTicket.id)) { _ = try ring.tryAcquireSlot() }

        expectNoDifference(drained.signaledValue, 0)
        try await ring.recoverFromFault()
        expectNoDifference(ring.faultedSubmissionID, nil)

        let recoveredTicket = try await ring.submit(label: "PostRecovery") { _ in }
        let recoveredMetrics = try await ring.awaitCompletion(recoveredTicket)
        expectNoDifference(recoveredMetrics.error, nil)

        let otherRing = try FrameRing(device: device)
        await #expect(throws: RenderingError.unmet(.sameRing)) { _ = try await otherRing.awaitCompletion(recoveredTicket) }
    }

    @Test func queueHandoffWaitsBeforeReadingAndSignalsOnlyAfterGPUWrites() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let event = try #require(device.makeSharedEvent())
        let producerQueue = try #require(device.makeCommandQueue())
        let source = try device.buffer(copying: UInt32(0x1122_3344))
        let destination = try device.buffer(copying: UInt32(0))
        let readback = try device.buffer(copying: UInt32(0))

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
        let device = try GPU.current.device
        let library = try PipelineLibrary.loadEffectsLibrary(device: device)
        let pipelineLibrary = try PipelineLibrary(device: device, library: library)
        let ring = try FrameRing(device: device, depth: .double)

        let vectorPipeline = try await pipelineLibrary.computePipeline(functionName: "vector_resolve_compute")
        let primer = try await pipelineLibrary.makeTimestampPrimer()
        let heapPool = CounterHeapPool(device: device)
        let counterHeap = try heapPool.acquire()
        defer { heapPool.release(counterHeap) }

        let targetTexture = try device.output(.rgba8, 64, 64)
        let rectPath = VectorPath(
            segments: [
                .line(SIMD2<Float>(8, 16), SIMD2<Float>(24, 16)), .line(SIMD2<Float>(24, 16), SIMD2<Float>(24, 48)), .line(SIMD2<Float>(24, 48), SIMD2<Float>(8, 48)),
                .line(SIMD2<Float>(8, 48), SIMD2<Float>(8, 16)), .line(SIMD2<Float>(40, 8), SIMD2<Float>(56, 8)), .line(SIMD2<Float>(56, 8), SIMD2<Float>(56, 40)),
                .line(SIMD2<Float>(56, 40), SIMD2<Float>(40, 40)), .line(SIMD2<Float>(40, 40), SIMD2<Float>(40, 8))
            ], fillColor: SIMD4<Float>(1, 0, 0, 1))
        let scene = VectorGeometry.buildScene(paths: [rectPath], viewportWidth: 64, viewportHeight: 64)
        let sceneBuffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: pipelineLibrary)
        let green = scene.painted { _, path in (.init(SIMD4(0, 1, 0, 1)), .init(path.strokeColor), .normal) }
        let tinted = try await green.makeBuffers(frameRing: ring, pipelineLibrary: pipelineLibrary)
        #expect(sceneBuffers.geometry.points === tinted.geometry.points)
        #expect(sceneBuffers.geometry.clipSpans === tinted.geometry.clipSpans)
        #expect(sceneBuffers.geometry.clips === tinted.geometry.clips)
        let unrelated = try FrameRing(device: device)
        await #expect(throws: RenderingError.unmet(.sameQueue)) {
            _ = try await unrelated.submit { graph throws(RenderingError) in _ = try sceneBuffers.bindResolve(output: targetTexture, into: &graph) }
        }
        #expect(sceneBuffers.resolveBuffers[3] === tinted.resolveBuffers[3])
        #expect(sceneBuffers.resolveBuffers[4] === tinted.resolveBuffers[4])
        #expect(sceneBuffers.geometry.primitives !== tinted.geometry.primitives)

        let submission = try await ring.submit(label: "VectorComputeTest") { graph throws(RenderingError) in
            let table = try sceneBuffers.bindResolve(output: targetTexture, into: &graph)
            try graph.computePass(label: "WarmReadPass", usages: [PassResourceUsage(resource: targetTexture, access: .read(stages: .dispatch))]) { pass in
                primer.prime(pass.encoder)
                pass.writeTimestamp(counterHeap: counterHeap, index: 0)
            }
            try graph.computePass(label: "VectorPass", usages: sceneBuffers.reads + [PassResourceUsage(resource: targetTexture, access: .write(stages: .dispatch))]) { pass in
                pass.setComputePipelineState(vectorPipeline)
                pass.setArgumentTable(table)
                pass.encoder.dispatchThreads(threadsPerGrid: MTLSize(width: 64, height: 64, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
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

        let center = try targetTexture.raster(.rgba8)[16, 32]
        let second = try targetTexture.raster(.rgba8)[48, 32]
        #expect(center.x >= 250 && center.y <= 5 && center.w >= 250)
        expectNoDifference(try targetTexture.raster(.rgba8)[4, 4].w, 0)
        expectNoDifference(try targetTexture.raster(.rgba8)[32, 10].w, 0)
        #expect(second.x >= 250 && second.w >= 250)

        let renderTargetTexture = try device.output(.rgba8, 16, 16)
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = renderTargetTexture
        descriptor.colorAttachments[0].loadAction = .dontCare
        descriptor.colorAttachments[0].storeAction = .dontCare
        await #expect(throws: RenderingError.unmet(.encoderStages([.vertex, .object, .mesh]))) {
            _ = try await ring.submit { graph throws(RenderingError) in
                try graph.renderPass(descriptor: descriptor) { pass throws(RenderingError) in try pass.barrier(afterEncoderStages: .fragment, beforeEncoderStages: .fragment) }
            }
        }
        expectNoDifference(ring.inFlightCount, 0)
    }

    @Test func authoredStrokeRetainsDashPhaseAndImageCoverageOnBothRoutes() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let path = CGMutablePath()
        let origin = CGFloat(1 << 25)
        path.move(to: CGPoint(x: origin, y: origin))
        path.addLine(to: CGPoint(x: origin + 24, y: origin))
        let stroke = VectorPath(stroking: path, color: .one, width: 4, dash: [4, 4], phase: 2, transform: .init(translationX: -origin, y: 4 - origin))
        let scene = VectorGeometry.buildScene(paths: [stroke], viewportWidth: 24, viewportHeight: 8)
        let field = try device.texture(.rgba32, 24, 8) { x, _ in SIMD4<Float>(Float(x) / 8, 0, 0, 0.5) }
        let painted = scene.painted { _, _ in (.init(image: field), .init(.zero), .normal) }
        let compute = try device.output(.rgba16, 24, 8)
        let raster = try device.output(.rgba16, 24, 8)
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { _ = try await renderer.run([.vector(painted, into: field)]) }
        _ = try await renderer.run([.vector(painted, into: compute), .vector(painted, into: raster)])
        let bounds = try #require(scene.primitives.first).bounds
        let spacing = bounds.z / Float(0x7FFF)
        func stored(_ x: Int) -> Float { (Float(x) / spacing).rounded() * spacing }
        try [compute, raster].forEach { target in
            let pixels = try target.raster(.rgba16).values
            pixels.enumerated().forEach { index, pixel in
                let (y, x) = index.quotientAndRemainder(dividingBy: target.width)
                let left = 8 * ((x + 4) / 8) - 2
                let width = max(0, min(Float(x + 1), stored(left + 4)) - max(Float(x), stored(left)))
                let area: Float = (2..<6).contains(y) ? width : 0
                let ideal: Float = (2..<6).contains(y) && (x + 2) % 8 < 4 ? 1 : 0
                #expect(abs(area - ideal) <= spacing / 2)
                let expected = SIMD4<Float>(Float(x) / 8, 0, 0, 0.5) * area
                let error = simd_abs(SIMD4<Float>(pixel) - expected)
                let rounding = max(Float(Float16(expected.max()).ulp), 4 * Float.ulpOfOne * bounds.z)
                #expect(error.max() <= rounding, "Pixel \(x),\(y) produced \(pixel) for packed coverage \(area)")
            }
        }
    }

    @Test func vectorResolveMatchesEvenOddHoleAndNestedClipWithMultiplyAcrossPartialTiles() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary(device: device)
        let ring = try FrameRing(device: device)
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
        let texture = try device.output(.rgba8, width, height)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            let table = try buffers.bindResolve(output: texture, into: &graph)
            try graph.computePass(usages: buffers.reads + [PassResourceUsage(resource: texture, access: .write(stages: .dispatch))]) { pass in
                pass.setComputePipelineState(pipeline)
                pass.setArgumentTable(table)
                pass.encoder.dispatchThreads(threadsPerGrid: MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            }
        }
        let completion = try await ring.awaitCompletion(ticket)
        let completed = completion.error == nil
        try #require(completed)
        let expected: [SIMD4<UInt8>] = (0..<(width * height)).map { index in
            let x = index % width
            let y = index / width
            let backdrop = (2..<35).contains(x) && (2..<25).contains(y)
            let clipIntersection = (9..<27).contains(x) && (6..<20).contains(y)
            let hole = (12..<21).contains(x) && (8..<16).contains(y)
            return backdrop ? (clipIntersection && !hole ? SIMD4(166, 121, 56, 255) : SIMD4(204, 128, 64, 255)) : .zero
        }
        let renderTarget = try device.output(.rgba8, width, height)
        let renderer = try Renderer.shared(for: device)
        _ = try await renderer.run { Pass.vector(scene, into: renderTarget) }
        try [("compute", texture), ("render", renderTarget)].forEach { pass, target in
            let pixels = try target.raster(.rgba8).values
            let fullImage = pixels.count == expected.count
            let readback: Comment = "\(pass) readback"
            try #require(fullImage, readback)
            let mismatch = pixels.indices.first { pixels[$0].maximumDifference(from: expected[$0]) > 2 }
            mismatch.map { mismatch in #expect(pixels[mismatch] == expected[mismatch], "\(pass) first out-of-tolerance texel at (\(mismatch % width), \(mismatch / width))") }
        }
    }

    @Test(.temporaryFolder) func pipelineLibraryCoalescesConcurrentCompilationsSeparatesIndirectKeyAndSerializesArchive() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary.loadEffectsLibrary(device: device)
        let pipelineLibrary = try PipelineLibrary(device: device, library: library, capture: .captureBinaries)

        let concurrentCompute: [any MTLComputePipelineState] = try await withThrowingTaskGroup(of: (any MTLComputePipelineState).self) { group in
            (0..<8).forEach { _ in group.addTask { try await pipelineLibrary.computePipeline(functionName: "vector_resolve_compute") } }
            return try await group.reduce(into: []) { collected, state in collected.append(state) }
        }
        expectNoDifference(concurrentCompute.count, 8)
        let firstCompute = concurrentCompute[0]
        concurrentCompute.forEach { state in #expect(state === firstCompute) }

        let directParticles = try await pipelineLibrary.computePipeline(functionName: "vector_tile_bins", supportIndirectCommandBuffers: false)
        let indirectParticles = try await pipelineLibrary.computePipeline(functionName: "vector_tile_bins", supportIndirectCommandBuffers: true)
        #expect(directParticles !== indirectParticles)

        let concurrentRender: [any MTLRenderPipelineState] = try await withThrowingTaskGroup(of: (any MTLRenderPipelineState).self) { group in
            (0..<8).forEach { _ in
                group.addTask {
                    try await pipelineLibrary.renderPipeline(
                        vertexFunction: "present_vertex", fragmentFunction: "present_fragment", colorPixelFormats: [.bgra8Unorm], blendModes: [.premultipliedAlpha], unspecialized: true)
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
        let specialized = try await pipelineLibrary.specializeRenderPipeline(unspecialized, descriptor: specializedDescriptor)
        let repeatedDescriptor = MTL4RenderPipelineDescriptor()
        let repeatedAttachment = try #require(repeatedDescriptor.colorAttachments[0])
        repeatedAttachment.pixelFormat = .bgra8Unorm
        repeatedAttachment.blendingState = .enabled
        repeatedAttachment.sourceRGBBlendFactor = .one
        repeatedAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        repeatedAttachment.rgbBlendOperation = .add
        let specializedCached = try await pipelineLibrary.specializeRenderPipeline(unspecialized, descriptor: repeatedDescriptor)
        #expect(specialized.device === device)
        #expect(specialized === specializedCached)

        let additiveRender = try await pipelineLibrary.renderPipeline(
            vertexFunction: "present_vertex", fragmentFunction: "present_fragment", colorPixelFormats: [.bgra8Unorm], blendModes: [.additive], writeMasks: [.red])
        let maxBlendRender = try await pipelineLibrary.renderPipeline(vertexFunction: "present_vertex", fragmentFunction: "present_fragment", colorPixelFormats: [.bgra8Unorm], blendModes: [.max])
        #expect(additiveRender !== maxBlendRender)

        await #expect(throws: RenderingError.functionNotFound(["missing_kernel"])) { _ = try await pipelineLibrary.computePipeline(functionName: "missing_kernel") }
        await #expect(throws: RenderingError.functionNotFound(["missing_ml"])) { _ = try await pipelineLibrary.machineLearningPipeline(functionName: "missing_ml") }

        let archiveURL = try TemporaryFolder.current.url.appending(path: "captured.metallib")
        try await pipelineLibrary.serializeArchive(to: archiveURL)
        #expect(FileManager.default.fileExists(atPath: archiveURL.path(percentEncoded: false)))
        switch ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] {
        case "1":
            expectNoDifference(firstCompute.shaderValidation, .enabled)
            expectNoDifference(specialized.shaderValidation, .enabled)
        default:
            let archiveReader = try PipelineLibrary(device: device, library: library)
            try await archiveReader.loadArchive(at: archiveURL)
            let reloadedCompute = try await archiveReader.computePipeline(functionName: "vector_resolve_compute")
            #expect(reloadedCompute.device === device)
        }
    }

    @Test func counterHeapPoolRejectsDoubleReleaseAtHardwareCap() throws {
        let device = try GPU.current.device
        let configuration = CounterHeapPool.Configuration.standard
        let pool = CounterHeapPool(device: device, configuration: configuration)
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

    @Test(.gpu("MetalFX spatial scaling", isMet: { MTLFXSpatialScalerDescriptor.supportsMetal4FX($0) })) func metalFXReadsNewInputAndMakesScaledPixelsVisibleToNextPass() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.colorTextureFormat = .rgba8Unorm
        descriptor.outputTextureFormat = .rgba8Unorm
        descriptor.inputWidth = 32
        descriptor.inputHeight = 32
        descriptor.outputWidth = 64
        descriptor.outputHeight = 64
        descriptor.colorProcessingMode = .linear
        let compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        let scaler = try #require(descriptor.makeSpatialScaler(device: device, compiler: compiler))

        let uniform = SIMD4<UInt8>(51, 153, 204, 255)
        let source = try device.texture(.rgba8, descriptor.inputWidth, descriptor.inputHeight) { _, _ in uniform }
        let input = try device.output(.rgba8, source.width, source.height, usage: scaler.colorTextureUsage, storage: .private)
        let output = try device.output(.rgba8, descriptor.outputWidth, descriptor.outputHeight, usage: scaler.outputTextureUsage, storage: .private)
        let readback = try device.output(.rgba8, output.width, output.height)

        scaler.colorTexture = input
        scaler.outputTexture = output
        scaler.inputContentWidth = input.width
        scaler.inputContentHeight = input.height

        let ticket = try await ring.submit { graph throws(RenderingError) in
            graph.residency.retain(input)
            graph.residency.retain(output)
            try graph.computePass(usages: [PassResourceUsage(resource: input, access: .write(stages: .blit))]) { pass in pass.copy(from: source, to: input) }
            try graph.encode(scaler)
            try graph.computePass(usages: [PassResourceUsage(resource: output, access: .read(stages: .blit))]) { pass in pass.copy(from: output, to: readback) }
        }
        let completion = try await ring.awaitCompletion(ticket)
        let completed = completion.error == nil
        try #require(completed)
        let pixels = try readback.raster(.rgba8).values
        let mismatch = pixels.firstIndex { $0.maximumDifference(from: uniform) > 3 }.map { index in
            "First out-of-tolerance scaled texel at (\(index % readback.width), \(index / readback.width)) was \(pixels[index]), expected \(uniform)"
        }
        let matched = mismatch == nil
        #expect(matched)
    }
}
