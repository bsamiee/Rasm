internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import MetalFX
internal import QuartzCore
internal import ShadingLayout
internal import Tagged
internal import TestSupport
internal import Testing
internal import VectorLayout
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private func rectangleSegments(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] {
    let corners = [SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]
    return zip(corners, Array(corners.dropFirst()) + [corners[0]]).map { start, end in .line(start, end) }
}

private struct GrownColor: BitwiseCopyable {
    let color: SignalColor
    let seed: UInt32
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct MetalPipelineHardwareTests {
    @Test func refusesARecordGrownByOneFieldBeforeItsShaderReadsIt() async throws {
        let device = try GPU.current.device
        let pipeline = try await PipelineLibrary(device: device).pipeline(for: ComputeRequest("signal_color"))
        let bindings = try #require(pipeline.reflection?.bindings)
        #expect(zip(bindings, pipeline.reflection?.bindings ?? []).allSatisfy { first, second in first === second }, "Metal makes new bindings per read, so no layout is ever found again")
        let grown = GrownColor(color: SignalColor(color: .zero), seed: 0)
        #expect(throws: RenderingError.unmet(.recordSize(binding: "parameters", host: 20, shader: 16))) {
            try ReflectedArguments(bindings.filter { $0.type == .buffer && $0.index == 0 }, arguments: [.buffer(0): .value(grown)], stages: .dispatch, device: device)
        }
    }

    @Test func readsTheDigestOfItsOwnLibrary() throws {
        let names = try PipelineLibrary.loadEffectsLibrary(device: GPU.current.device).functionNames
        #expect(ShaderBundle.refusal(of: names, for: shaderInterfaceDigest) == nil)
        #expect(ShaderBundle.refusal(of: names, for: shaderInterfaceDigest ^ 1) != nil)
    }

    @Test func aFunctionIsUnusedUntilAPipelineIsMadeOfIt() async throws {
        let library = try PipelineLibrary(device: GPU.current.device)
        #expect(library.unusedFunctionNames.contains("signal_color"))
        _ = try await library.pipeline(for: ComputeRequest("signal_color"))
        #expect(!library.unusedFunctionNames.contains("signal_color"))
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
        try ring.residency.acquireTransient(retentions.allocations)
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

        try ring.residency.attachLayer(layers[6], to: ring.commandQueue)
        let newest = CAMetalLayer()
        newest.device = device
        try ring.residency.attachLayer(newest, to: ring.commandQueue)
        ring.residency.detachLayer(layers[7], from: ring.commandQueue)
        #expect(ring.residency.activeQueueSetCount == ResidencyLedger.maximumQueueResidencySets, "The layer used longest ago was kept")
        ring.residency.detachLayer(layers[6], from: ring.commandQueue)
        #expect(ring.residency.activeQueueSetCount == ResidencyLedger.maximumQueueResidencySets - 1, "The layer used last was given up")
        ring.residency.detachLayer(newest, from: ring.commandQueue)
        expectNoDifference(ring.residency.activeQueueSetCount, ResidencyLedger.maximumQueueResidencySets - 2)
        try ring.residency.attachLayer(layers[6], to: ring.commandQueue)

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
        defer { event.signaledValue = max(event.signaledValue, 2) }
        consumer.commit()
        _ = try await ring.awaitCompletion(ticket)
        try #require(event.signaledValue == 2)
        var completionIterator = completion.makeAsyncIterator()
        _ = await completionIterator.next()
        expectNoDifference(consumer.status, .completed)
        expectNoDifference(unsafe readback.contents().load(as: UInt32.self), 0xA7A7_A7A7)
    }

    @Test func frameRingExecutesVectorComputeAndCrossPassWARBarriersAndRejectsTBDRFragmentIntraPassBarrier() async throws {
        let device = try GPU.current.device
        let pipelineLibrary = try PipelineLibrary(device: device)
        let ring = try FrameRing(device: device, depth: .double)

        let vectorPipeline = try await pipelineLibrary.pipeline(for: ComputeRequest("vector_resolve_compute"))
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
        let compute = try device.output(.rgba16, 24, 8, usage: [.shaderRead, .shaderWrite])
        let raster = try device.output(.rgba16, 24, 8, usage: [.shaderRead, .renderTarget])
        try #require(!painted.prefersRaster(compute))
        try #require(painted.prefersRaster(raster))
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
        let pipeline = try await library.pipeline(for: ComputeRequest("vector_resolve_compute"))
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
        try #require(completion.error == nil)
        let expected = Raster<SIMD4<UInt8>>(width: width, height: height) { x, y in
            let backdrop = (2..<35).contains(x) && (2..<25).contains(y)
            let clipIntersection = (9..<27).contains(x) && (6..<20).contains(y)
            let hole = (12..<21).contains(x) && (8..<16).contains(y)
            return backdrop ? (clipIntersection && !hole ? SIMD4(166, 121, 56, 255) : SIMD4(204, 128, 64, 255)) : .zero
        }
        let renderTarget = try device.output(.rgba8, width, height, usage: [.shaderRead, .renderTarget])
        try #require(scene.prefersRaster(renderTarget))
        let renderer = try Renderer.shared(for: device)
        _ = try await renderer.run { Pass.vector(scene, into: renderTarget) }
        try texture.raster(.rgba8).expect(matches: expected, within: 2, "Compute route")
        try renderTarget.raster(.rgba8).expect(matches: expected, within: 2, "Raster route")
    }

    @Test(.temporaryFolder) func pipelineLibraryCoalescesConcurrentCompilationsSeparatesIndirectKeyAndSerializesArchive() async throws {
        let device = try GPU.current.device
        let pipelineLibrary = try PipelineLibrary(device: device, capture: .captureBinaries)

        let concurrentCompute: [any MTLComputePipelineState] = try await withThrowingTaskGroup(of: (any MTLComputePipelineState).self) { group in
            (0..<8).forEach { _ in group.addTask { try await pipelineLibrary.pipeline(for: ComputeRequest("vector_resolve_compute")) } }
            return try await group.reduce(into: []) { collected, state in collected.append(state) }
        }
        let firstCompute = concurrentCompute[0]
        concurrentCompute.forEach { state in #expect(state === firstCompute) }

        let directParticles = try await pipelineLibrary.pipeline(for: ComputeRequest("vector_tile_bins", supportsIndirectCommands: false))
        let indirectParticles = try await pipelineLibrary.pipeline(for: ComputeRequest("vector_tile_bins", supportsIndirectCommands: true))
        #expect(directParticles !== indirectParticles)

        func present(_ attachment: RenderRequest.Attachment) -> RenderRequest { RenderRequest(.vertex("present_vertex"), fragment: "present_fragment", attachments: [attachment]) }
        let concurrentRender: [any MTLRenderPipelineState] = try await withThrowingTaskGroup(of: (any MTLRenderPipelineState).self) { group in
            (0..<8).forEach { _ in group.addTask { try await pipelineLibrary.pipeline(for: present(.unspecialized)) } }
            return try await group.reduce(into: []) { collected, state in collected.append(state) }
        }
        let unspecialized = concurrentRender[0]
        concurrentRender.forEach { state in #expect(state === unspecialized) }

        let premultiplied = present(.init(.bgra8Unorm, blend: .premultipliedAlpha))
        let specialized = try await pipelineLibrary.pipeline(for: premultiplied, specializing: unspecialized)
        #expect(try await pipelineLibrary.pipeline(for: premultiplied, specializing: unspecialized) === specialized)
        let additive = try await pipelineLibrary.pipeline(for: present(.init(.bgra8Unorm, blend: .additive, writeMask: .red)))
        #expect(try await pipelineLibrary.pipeline(for: present(.init(.bgra8Unorm, blend: .max))) !== additive)

        await #expect(throws: RenderingError.functionNotFound(["missing_kernel"])) { _ = try await pipelineLibrary.pipeline(for: ComputeRequest("missing_kernel")) }
        await #expect(throws: RenderingError.functionNotFound(["missing_ml"])) { _ = try await pipelineLibrary.machineLearningPipeline(functionName: "missing_ml") }

        _ = try await pipelineLibrary.pipeline(for: ComputeRequest("signal_color"))
        let archiveURL = try TemporaryFolder.current.url.appending(path: "captured.metallib")
        try await pipelineLibrary.serializeArchive(to: archiveURL)
        let archive = try device.makeArchive(url: archiveURL)
        func stored(_ name: String) throws -> any MTLComputePipelineState {
            let function = MTL4LibraryFunctionDescriptor()
            function.library = pipelineLibrary.library
            function.name = name
            let descriptor = MTL4ComputePipelineDescriptor()
            descriptor.computeFunctionDescriptor = function
            descriptor.options = MTL4PipelineOptions(reflection: PipelineLibrary.bindingReflection)
            return try archive.makeComputePipelineState(descriptor: descriptor)
        }
        #expect(throws: Never.self) { try stored("signal_color") }
        #expect(throws: (any Error).self, "A pipeline nobody asked for came out of the archive") { try stored(TimestampPrimer.functionName) }
    }

    @Test(.temporaryFolder) func drawsWhenItsPipelineArchiveCannotBeRead() async throws {
        let folder = try TemporaryFolder.current.url
        let stale = try PipelineArchives(of: .rendering, in: folder).next()
        try Data("no archive".utf8).write(to: stale)
        let library = try Renderer(device: GPU.current.device, pipelineArchive: folder).pipelineLibrary()
        _ = try await library.pipeline(for: ComputeRequest("signal_color"))
        #expect(!FileManager.default.fileExists(atPath: stale.path(percentEncoded: false)))
    }

    @Test(.temporaryFolder) func eachRunAddsItsPipelinesToTheArchivesOfTheRunsBefore() async throws {
        let device = try GPU.current.device
        let folder = try TemporaryFolder.current.url
        let first = try Renderer(device: device, pipelineArchive: folder)
        _ = try await first.pipelineLibrary().pipeline(for: ComputeRequest("signal_color"))
        try await first.flushPipelineArchive()
        let second = try Renderer(device: device, pipelineArchive: folder)
        _ = try await second.pipelineLibrary().pipeline(for: .vector(into: [.init(.bgra8Unorm)]))
        try await second.flushPipelineArchive()
        expectNoDifference(PipelineArchives(of: .rendering, in: folder).load { url in try? device.makeArchive(url: url) }.count, 2)
    }

    @Test(.gpu("ray tracing", isMet: { $0.supportsRaytracing })) func buildsAndRefitsAStructureInOneSubmissionAndCompactsIt() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer(device: device)
        let corners: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)]
        let points = try device.buffer(copying: corners.span)
        let triangle = MTL4AccelerationStructureTriangleGeometryDescriptor()
        triangle.vertexBuffer = MTL4BufferRange(bufferAddress: points.gpuAddress, length: UInt64(points.length))
        triangle.vertexStride = MemoryLayout<SIMD3<Float>>.stride
        triangle.vertexFormat = .float3
        triangle.triangleCount = 1
        let descriptor = MTL4PrimitiveAccelerationStructureDescriptor()
        descriptor.geometryDescriptors = [triangle]
        descriptor.usage = .refit
        var built: (any MTLAccelerationStructure)?
        let submission = try await renderer.offscreen.submit { graph throws(RenderingError) in
            let structure = try graph.build(descriptor, reading: [points])
            try graph.refit(structure, to: descriptor, reading: [points])
            built = structure
        }
        _ = try await submission.completion()
        let structure = try #require(built)
        let compact = try await renderer.compacted(structure)
        #expect((1...structure.size).contains(compact.size))
    }

    @Test func refusesTheSubmissionOfAnotherRing() async throws {
        let device = try GPU.current.device
        let (ring, other) = (try FrameRing(device: device), try FrameRing(device: device))
        let submission = try await ring.submit { _ in }
        await #expect(throws: RenderingError.unmet(.sameRing)) { try await other.awaitCompletion(submission) }
        _ = try await ring.awaitCompletion(submission)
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
        try #require(completion.error == nil)
        let pixels = try readback.raster(.rgba8).values
        let mismatch = pixels.firstIndex { $0.maximumDifference(from: uniform) > 3 }.map { index in
            "First out-of-tolerance scaled texel at (\(index % readback.width), \(index / readback.width)) was \(pixels[index]), expected \(uniform)"
        }
        #expect(mismatch == nil)
    }
}
