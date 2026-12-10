import CustomDump
import Foundation
import Metal
import MetalFX
@testable import MetalPipeline
import QuartzCore
import TestSupport
import Testing
import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let hasMetal4Device: Bool = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false

// --- [SUITES] --------------------------------------------------------------------------

@Suite
struct MetalPipelineUnitTests {
    @Test
    func clampsArgumentTableSizesToMetal4HardwareBounds() {
        let clampedHigh = ArgumentTableSizes(buffers: 99, textures: 500, samplers: 64)
        expectNoDifference(clampedHigh, ArgumentTableSizes(buffers: 31, textures: 128, samplers: 16))

        let clampedLow = ArgumentTableSizes(buffers: -4, textures: -1, samplers: -2)
        expectNoDifference(clampedLow, ArgumentTableSizes(buffers: 0, textures: 0, samplers: 0))
    }

    @Test
    func packsAndClampsPoint16QuantizedCoordinatesAndCurveFlag() {
        let exact = Point16(x: 12_345, y: 23_456, isCurve: true)
        expectNoDifference(exact.x, 12_345)
        expectNoDifference(exact.y, 23_456)
        expectNoDifference(exact.isCurve, true)

        let clamped = Point16(x: 50_000, y: 40_000, isCurve: false)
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
        #expect(degenerateScene.primitives[0].pointCount >= 5)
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
            segments: triangle.segments,
            fillColor: SIMD4<Float>(0, 1, 0, 1),
        )
        let scene = VectorGeometry.buildScene(
            paths: [triangle, shiftedTint],
            viewportWidth: 64,
            viewportHeight: 64,
        )
        expectNoDifference(scene.primitives.count, 2)
        expectNoDifference(scene.deduplicatedGeometryCount, 1)
        expectNoDifference(scene.primitives[0].pointOffset, scene.primitives[1].pointOffset)
        expectNoDifference(scene.primitives[0].pointCount, 7)

        let a = [Point16(x: 10, y: 20, isCurve: false), Point16(x: 30, y: 40, isCurve: false)]
        let b = [Point16(x: 10, y: 20, isCurve: true), Point16(x: 30, y: 40, isCurve: false)]
        #expect(VectorGeometry.xxh64(a, bounds: SIMD4<Float>(0, 0, 64, 64)) != VectorGeometry.xxh64(b, bounds: SIMD4<Float>(0, 0, 64, 64)))
        expectNoDifference(
            VectorGeometry.xxh64(a, bounds: SIMD4<Float>(-0.0, 0.0, 64, 64)),
            VectorGeometry.xxh64(a, bounds: SIMD4<Float>(0.0, -0.0, 64, 64)),
        )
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
    func loadsBundledMetal4EffectsLibraryAndVerifiesAllKernelAndHUDEntryPoints() throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let expectedNames: [String] = [
            "blur_karis_downsample",
            "blur_kawase_downsample",
            "blur_kawase_upsample",
            "blur_separable",
            "clear_glass_effect",
            "field_procedural_plasma",
            "field_reaction_diffusion",
            "focus_border_fragment",
            "focus_border_vertex",
            "layer_effects_sdf",
            "liquid_lens_effect",
            "particle_render",
            "particle_step",
            "radial_menu_fragment",
            "radial_menu_vertex",
            "tiling_guide_fragment",
            "tiling_guide_vertex",
            "timestamp_primer",
            "vector_quad_vertex",
            "vector_resolve_compute",
            "vector_resolve_fragment",
            "vector_resolve_vertex",
            "vector_tile_bin",
            "vector_winding_fragment",
            "window_proxy_fragment",
            "window_proxy_vertex",
            "zone_field_fragment",
            "zone_field_vertex",
            "zone_overlay_fragment",
            "zone_quad_vertex",
        ]
        for name in expectedNames {
            #expect(library.functionNames.contains(name), "Missing kernel \(name) in Metal4Effects.metallib")
        }
    }

    @Test
    func reflectsShaderABILayoutsAcrossComputeKernels() throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)

        let clearGlass = try oracle.reflectComputeBindings(in: library, functionName: "clear_glass_effect")
        let clearUniforms = try #require(clearGlass.first { binding in binding.index == 0 })
        expectNoDifference(clearUniforms.dataSize, 96)
        expectNoDifference(clearUniforms.memberOffsets["feather"], 64)

        let liquidLens = try oracle.reflectComputeBindings(in: library, functionName: "liquid_lens_effect")
        let lensUniforms = try #require(liquidLens.first { binding in binding.index == 0 })
        expectNoDifference(lensUniforms.dataSize, 96)
        expectNoDifference(lensUniforms.memberOffsets["corner_radius"], 64)

        let vectorResolve = try oracle.reflectComputeBindings(in: library, functionName: "vector_resolve_compute")
        let tileUniforms = try #require(vectorResolve.first { binding in binding.index == 0 })
        let primitiveStruct = try #require(vectorResolve.first { binding in binding.index == 1 })
        expectNoDifference(tileUniforms.dataSize, 32)
        expectNoDifference(primitiveStruct.dataSize, 64)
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
        let cancelledWaiter = Task<Result<Int, MetalPipelineError>, Never>(executorPreference: executor) {
            await Result(catching: { () async throws(MetalPipelineError) -> Int in
                let slot = try await ring.acquireSlot()
                let index = slot.index
                ring.releaseUnusedSlot(slot)
                return index
            })
        }
        let grantedWaiter = Task<Result<Int, MetalPipelineError>, Never>(executorPreference: executor) {
            await Result(catching: { () async throws(MetalPipelineError) -> Int in
                let slot = try await ring.acquireSlot()
                let index = slot.index
                ring.releaseUnusedSlot(slot)
                return index
            })
        }

        executor.drain()
        cancelledWaiter.cancel()
        executor.drain()
        let cancelledOutcome = await cancelledWaiter.value
        guard case .failure(let cancelError) = cancelledOutcome else {
            Issue.record("Expected cancelled waiter to fail")
            return
        }
        expectNoDifference(cancelError.reason, .cancelled)

        ring.releaseUnusedSlot(slot0)
        executor.drain()
        let acquiredOutcome = await grantedWaiter.value
        let acquiredIndex = try acquiredOutcome.get()
        expectNoDifference(acquiredIndex, 0)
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
                .line(SIMD2<Float>(16, 16), SIMD2<Float>(48, 16)),
                .line(SIMD2<Float>(48, 16), SIMD2<Float>(48, 48)),
                .line(SIMD2<Float>(48, 48), SIMD2<Float>(16, 48)),
                .line(SIMD2<Float>(16, 48), SIMD2<Float>(16, 16)),
            ],
            fillColor: SIMD4<Float>(1, 0, 0, 1),
        )
        let scene = VectorGeometry.buildScene(paths: [rectPath], viewportWidth: 64, viewportHeight: 64)
        let sceneBuffers = try scene.makeBuffers(device: oracle.device)

        struct VectorBindingLayout: ShaderBindingLayout {
            struct Parameters: BitwiseCopyable {
                let outputID: MTLResourceID
                let uniformAddress: MTLGPUAddress
                let primitiveAddress: MTLGPUAddress
                let pointAddress: MTLGPUAddress
            }

            static let tableSizes = ArgumentTableSizes(buffers: 3, textures: 1)

            static func bind(_ parameters: borrowing Parameters, into table: borrowing ArgumentTableWriter, scratch _: inout ScratchArena) throws(MetalPipelineError) {
                table.setTexture(parameters.outputID, at: 0)
                table.setAddress(parameters.uniformAddress, at: 0)
                table.setAddress(parameters.primitiveAddress, at: 1)
                table.setAddress(parameters.pointAddress, at: 2)
            }
        }

        let slot = try await ring.acquireSlot()
        let submissionID = try ring.submit(slot, label: "VectorComputeTest") { graph throws(MetalPipelineError) in
            graph.residency.retain([targetTexture, sceneBuffers.uniformBuffer, sceneBuffers.primitiveBuffer, sceneBuffers.pointBuffer])
            graph.residency.retain(computePipeline: vectorPipeline)
            let table = try graph.bindLayout(
                VectorBindingLayout.self,
                parameters: VectorBindingLayout.Parameters(
                    outputID: targetTexture.gpuResourceID,
                    uniformAddress: sceneBuffers.uniformBuffer.gpuAddress,
                    primitiveAddress: sceneBuffers.primitiveBuffer.gpuAddress,
                    pointAddress: sceneBuffers.pointBuffer.gpuAddress,
                ),
            )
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

        if let resolved = try counterHeap.resolveCounterRange(0..<2) {
            let ticks = TimestampPrimer.deduplicatedTicks(from: resolved)
            #expect(!ticks.isEmpty)
        }

        let texels = MetalOracleHarness.readRGBA8Texels(from: targetTexture)
        let centerIndex = (32 * 64 + 32) * 4
        let cornerIndex = (4 * 64 + 4) * 4
        #expect(texels[centerIndex] >= 250)
        #expect(texels[centerIndex + 1] <= 5)
        #expect(texels[centerIndex + 3] >= 250)
        expectNoDifference(texels[cornerIndex + 3], 0)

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
                        blendingEnabled: [true],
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
        #expect(specialized.device === oracle.device)

        await #expect(throws: MetalPipelineError(subject: "missing_kernel", reason: .functionNotFound("missing_kernel"))) {
            _ = try await pipelineLibrary.computePipeline(functionName: "missing_kernel")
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
    func counterHeapPoolEnforcesHardwareCapAndMetalFX4ProbeSucceeds() throws {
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
        if let first = acquired.popLast() {
            pool.release(first)
        }
        let recycled = try pool.acquire()
        pool.release(recycled)
        for heap in acquired {
            pool.release(heap)
        }

        #expect(MTLFXSpatialScalerDescriptor.supportsMetal4FX(oracle.device))
        _ = GPUCapture.makeWholePassScope(commandQueue: oracle.commandQueue, label: "MetalPipelineTestScope")
    }

    @Test
    func reflectsOverlayShaderABILayoutsAcrossAllNineStructs() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)

        let radial = try await pipelineLibrary.renderPipeline(
            vertexFunction: "radial_menu_vertex",
            fragmentFunction: "radial_menu_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            reflection: [.bindingInfo, .bufferTypeInfo],
        )
        let radialUniforms = try requireRenderBuffer(in: radial.reflection?.fragmentBindings ?? [], index: 0)
        expectNoDifference(radialUniforms.dataSize, 176)
        expectNoDifference(radialUniforms.memberOffsets["viewport"], 0)
        expectNoDifference(radialUniforms.memberOffsets["primary_color"], 16)
        expectNoDifference(radialUniforms.memberOffsets["center"], 80)
        expectNoDifference(radialUniforms.memberOffsets["time"], 112)
        expectNoDifference(radialUniforms.memberOffsets["entry_scale"], 156)
        expectNoDifference(radialUniforms.memberOffsets["ring_index"], 160)
        expectNoDifference(radialUniforms.memberOffsets["flags"], 172)

        let viewport = try requireSubstruct(in: radial.reflection?.fragmentBindings ?? [], index: 0, memberName: "viewport")
        expectNoDifference(viewport.dataSize, 16)
        expectNoDifference(viewport.memberOffsets["inv_size"], 0)
        expectNoDifference(viewport.memberOffsets["pixel_scale"], 8)
        expectNoDifference(viewport.memberOffsets["inv_pixel_scale"], 12)

        let zoneOverlay = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex",
            fragmentFunction: "zone_overlay_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            reflection: [.bindingInfo, .bufferTypeInfo],
        )
        let zoneUniforms = try requireRenderBuffer(in: zoneOverlay.reflection?.fragmentBindings ?? [], index: 0)
        expectNoDifference(zoneUniforms.dataSize, 80)
        expectNoDifference(zoneUniforms.memberOffsets["morph_k"], 48)
        expectNoDifference(zoneUniforms.memberOffsets["zone_offset"], 64)
        expectNoDifference(zoneUniforms.memberOffsets["flags"], 76)

        let zoneInstance = try requireRenderBuffer(in: zoneOverlay.reflection?.fragmentBindings ?? [], index: 1)
        expectNoDifference(zoneInstance.dataSize, 112)
        expectNoDifference(zoneInstance.memberOffsets["border_width"], 80)
        expectNoDifference(zoneInstance.memberOffsets["halo_width"], 92)
        expectNoDifference(zoneInstance.memberOffsets["shadow_offset"], 104)

        let tilingGuide = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex",
            fragmentFunction: "tiling_guide_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            reflection: [.bindingInfo, .bufferTypeInfo],
        )
        let guideInstance = try requireRenderBuffer(in: tilingGuide.reflection?.fragmentBindings ?? [], index: 1)
        expectNoDifference(guideInstance.dataSize, 80)
        expectNoDifference(guideInstance.memberOffsets["pointer"], 48)
        expectNoDifference(guideInstance.memberOffsets["kind"], 72)
        expectNoDifference(guideInstance.memberOffsets["active_sector"], 76)

        let focusConstants = makeFocusBorderConstants(style: 0, glowEnabled: false)
        let focusBorder = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: focusConstants,
            reflection: [.bindingInfo, .bufferTypeInfo],
        )
        let focusUniforms = try requireRenderBuffer(in: focusBorder.reflection?.fragmentBindings ?? [], index: 0)
        expectNoDifference(focusUniforms.dataSize, 40)
        expectNoDifference(focusUniforms.memberOffsets["time"], 16)
        expectNoDifference(focusUniforms.memberOffsets["style"], 32)
        expectNoDifference(focusUniforms.memberOffsets["flags"], 36)

        let focusInstance = try requireRenderBuffer(in: focusBorder.reflection?.fragmentBindings ?? [], index: 1)
        expectNoDifference(focusInstance.dataSize, 112)
        expectNoDifference(focusInstance.memberOffsets["thickness"], 80)
        expectNoDifference(focusInstance.memberOffsets["alignment"], 104)
        expectNoDifference(focusInstance.memberOffsets["flags"], 108)

        let windowProxy = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex",
            fragmentFunction: "window_proxy_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            reflection: [.bindingInfo, .bufferTypeInfo],
        )
        let proxyUniforms = try requireRenderBuffer(in: windowProxy.reflection?.fragmentBindings ?? [], index: 0)
        expectNoDifference(proxyUniforms.dataSize, 96)
        expectNoDifference(proxyUniforms.memberOffsets["shadow_feather"], 64)
        expectNoDifference(proxyUniforms.memberOffsets["burn_ember_width"], 76)
        expectNoDifference(proxyUniforms.memberOffsets["mode"], 88)
        expectNoDifference(proxyUniforms.memberOffsets["flags"], 92)

        let proxyInstance = try requireRenderBuffer(in: windowProxy.reflection?.fragmentBindings ?? [], index: 1)
        expectNoDifference(proxyInstance.dataSize, 96)
        expectNoDifference(proxyInstance.memberOffsets["progress"], 64)
        expectNoDifference(proxyInstance.memberOffsets["edge"], 88)
        expectNoDifference(proxyInstance.memberOffsets["flags"], 92)

        expectNoDifference(MemoryLayout<OverlayViewportABI>.stride, 16)
        expectNoDifference(MemoryLayout<RadialMenuUniformsABI>.stride, 176)
        expectNoDifference(MemoryLayout<ZonePassUniformsABI>.stride, 80)
        expectNoDifference(MemoryLayout<ZoneInstanceABI>.stride, 112)
        expectNoDifference(MemoryLayout<TilingGuideInstanceABI>.stride, 80)
        expectNoDifference(MemoryLayout<FocusBorderUniformsABI>.stride, 40)
        expectNoDifference(MemoryLayout<FocusBorderInstanceABI>.stride, 112)
        expectNoDifference(MemoryLayout<WindowProxyUniformsABI>.stride, 96)
        expectNoDifference(MemoryLayout<WindowProxyInstanceABI>.stride, 96)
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
            blendingEnabled: [true],
        )

        let width = 64
        let height = 64
        let sourceTexture = try makeSolidTexture(device: oracle.device, width: width, height: height, rgba: (255, 128, 64, 255))
        let uniforms = WindowProxyUniformsABI(
            viewport: OverlayViewportABI(width: width, height: height),
            rimColor: SIMD4<Float>(1, 1, 1, 1),
            shadowColor: SIMD4<Float>(0, 0, 0, 1),
            burnColor: SIMD4<Float>(1, 0.5, 0, 1),
            shadowFeather: 6,
            rimWidth: 2,
            hdrBoost: 0,
            burnEmberWidth: 1.5,
            shadowOffset: SIMD2<Float>(0, 2),
            mode: 2,
            flags: 0,
        )

        let visibleTarget = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let startInstance = WindowProxyInstanceABI(
            bounds: SIMD4<Float>(8, 8, 48, 48),
            targetBounds: SIMD4<Float>(8, 8, 48, 48),
            uvBounds: SIMD4<Float>(0, 0, 1, 1),
            cornerRadii: SIMD4<Float>(4, 4, 4, 4),
            progress: 0,
            opacity: 1,
            pixelBlockSize: 4,
            edgePeekExtent: 12,
            feather: 0.2,
            shadowPad: 8,
            edge: 0,
            flags: 3,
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

        for mode: UInt32 in [2, 3, 4, 6, 7] {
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
        let burnUniforms = WindowProxyUniformsABI(
            viewport: uniforms.viewport,
            rimColor: uniforms.rimColor,
            shadowColor: uniforms.shadowColor,
            burnColor: SIMD4<Float>(0, 1, 0, 1),
            shadowFeather: uniforms.shadowFeather,
            rimWidth: uniforms.rimWidth,
            hdrBoost: uniforms.hdrBoost,
            burnEmberWidth: uniforms.burnEmberWidth,
            shadowOffset: uniforms.shadowOffset,
            mode: 3,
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
            blendingEnabled: [true],
        )

        let width = 64
        let height = 64
        let center = SIMD2<Float>(32, 32)
        let segmentCount: UInt32 = 32
        let vertexCount = Int(segmentCount + 1) * 2
        let sectorHalfCos = cos(Float.pi / 8)

        let directions: [(label: String, pointer: SIMD2<Float>, expectedIndex: Int)] = [
            ("North", SIMD2<Float>(32, 14), 0),
            ("East", SIMD2<Float>(50, 32), 2),
            ("South", SIMD2<Float>(32, 50), 4),
            ("West", SIMD2<Float>(14, 32), 6),
        ]

        for entry in directions {
            let dx = Double(entry.pointer.x - center.x)
            let dy = Double(entry.pointer.y - center.y)
            let radians = atan2(dx, -dy)
            let degrees = radians * (180 / .pi)
            let cwDegrees = degrees < 0 ? degrees + 360 : degrees
            let slotIndex = Int(floor(((cwDegrees + 22.5).truncatingRemainder(dividingBy: 360)) / 45.0)) % 8
            expectNoDifference(slotIndex, entry.expectedIndex)

            let axis = SIMD2<Float>(Float(sin(radians)), Float(-cos(radians)))
            let uniforms = RadialMenuUniformsABI(
                viewport: OverlayViewportABI(width: width, height: height),
                primaryColor: SIMD4<Float>(0, 1, 0, 1),
                secondaryColor: SIMD4<Float>(0, 0, 1, 1),
                borderColor: SIMD4<Float>(0, 0, 0, 0),
                glowColor: SIMD4<Float>(0, 0, 0, 0),
                center: center,
                pointer: entry.pointer,
                sectorAxis: axis,
                sectorArc: SIMD2<Float>(sectorHalfCos * 0.96, sectorHalfCos),
                time: 0,
                progress: 1,
                innerRadius: 10,
                outerRadius: 26,
                cornerRadius: 26,
                borderWidth: 0,
                deadzoneRadius: 6,
                ringStepWidth: 0,
                rimIntensity: 0,
                rippleAmplitude: 0,
                hdrBoost: 0,
                entryScale: 0.84,
                ringIndex: 0,
                maxVisitedRing: 0,
                segmentCount: segmentCount,
                flags: 1 << 2,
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
            blendingEnabled: [true],
            functionConstants: makeFocusBorderConstants(style: 0, glowEnabled: false),
        )
        let noGlowB = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeFocusBorderConstants(style: 0, glowEnabled: false),
        )
        let glowPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeFocusBorderConstants(style: 5, glowEnabled: true),
        )
        #expect(noGlowA === noGlowB)
        #expect(noGlowA !== glowPipeline)

        let width = 64
        let height = 64
        let uniforms = FocusBorderUniformsABI(
            viewport: OverlayViewportABI(width: width, height: height),
            time: 0,
            hdrBoost: 0,
            railWidth: 0,
            sheenWidth: 0.2,
            style: 0,
            flags: 0,
        )
        let instance = FocusBorderInstanceABI(
            bounds: SIMD4<Float>(12, 12, 40, 40),
            cornerRadii: SIMD4<Float>(4, 4, 4, 4),
            primaryColor: SIMD4<Float>(1, 0, 0, 1),
            secondaryColor: SIMD4<Float>(0, 0, 1, 1),
            glowColor: SIMD4<Float>(0, 1, 0, 1),
            thickness: 2,
            glowRadius: 3,
            progress: 1,
            animationSpeed: 1,
            railOffset: 0,
            railSpan: 0,
            alignment: 1,
            flags: 0,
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
            blendingEnabled: [true],
        )
        let zoneFieldPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_field_vertex",
            fragmentFunction: "zone_field_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
        )
        let guidePipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex",
            fragmentFunction: "tiling_guide_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
        )

        let width = 64
        let height = 64
        let baseUniforms = ZonePassUniformsABI(
            viewport: OverlayViewportABI(width: width, height: height),
            glowColor: SIMD4<Float>(0, 0, 0, 0),
            shadowColor: SIMD4<Float>(0, 0, 0, 0),
            morphK: 12,
            shadowFeather: 0,
            hdrBoost: 0,
            glassRimIntensity: 0.25,
            zoneOffset: 0,
            zoneCount: 2,
            appearance: 0,
            flags: 0,
        )

        let quadZones = [
            ZoneInstanceABI(
                bounds: SIMD4<Float>(4, 4, 20, 20),
                cornerRadii: SIMD4<Float>(2, 2, 2, 2),
                fillColor: SIMD4<Float>(1, 0, 0, 1),
                accentColor: SIMD4<Float>(1, 0, 0, 1),
                borderColor: SIMD4<Float>(1, 0, 0, 1),
                borderWidth: 1,
                glowRadius: 0,
                sensitivityHalo: 0,
                haloWidth: 1,
                progress: 1,
                stateFlags: 0,
                shadowOffset: .zero,
            ),
            ZoneInstanceABI(
                bounds: SIMD4<Float>(40, 40, 20, 20),
                cornerRadii: SIMD4<Float>(2, 2, 2, 2),
                fillColor: SIMD4<Float>(0, 1, 0, 1),
                accentColor: SIMD4<Float>(0, 1, 0, 1),
                borderColor: SIMD4<Float>(0, 1, 0, 1),
                borderWidth: 1,
                glowRadius: 0,
                sensitivityHalo: 0,
                haloWidth: 1,
                progress: 1,
                stateFlags: 0,
                shadowOffset: .zero,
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
        fieldUniforms.zoneOffset = 1
        fieldUniforms.zoneCount = 2
        let spannedFlags: UInt32 = (1 << 1) | (1 << 2)
        let z0 = ZoneInstanceABI(
            bounds: SIMD4<Float>(2, 2, 12, 12),
            cornerRadii: SIMD4<Float>(2, 2, 2, 2),
            fillColor: SIMD4<Float>(1, 1, 1, 1),
            accentColor: SIMD4<Float>(1, 1, 1, 1),
            borderColor: SIMD4<Float>(1, 1, 1, 1),
            borderWidth: 1,
            glowRadius: 0,
            sensitivityHalo: 0,
            haloWidth: 1,
            progress: 1,
            stateFlags: spannedFlags,
            shadowOffset: .zero,
        )
        let z1 = ZoneInstanceABI(
            bounds: SIMD4<Float>(16, 24, 14, 16),
            cornerRadii: SIMD4<Float>(2, 2, 2, 2),
            fillColor: SIMD4<Float>(0, 0.5, 1, 1),
            accentColor: SIMD4<Float>(0, 0.5, 1, 1),
            borderColor: SIMD4<Float>(0, 0.5, 1, 1),
            borderWidth: 1,
            glowRadius: 0,
            sensitivityHalo: 0,
            haloWidth: 1,
            progress: 1,
            stateFlags: spannedFlags,
            shadowOffset: .zero,
        )
        let z2 = ZoneInstanceABI(
            bounds: SIMD4<Float>(34, 24, 14, 16),
            cornerRadii: SIMD4<Float>(2, 2, 2, 2),
            fillColor: SIMD4<Float>(0, 0.5, 1, 1),
            accentColor: SIMD4<Float>(0, 0.5, 1, 1),
            borderColor: SIMD4<Float>(0, 0.5, 1, 1),
            borderWidth: 1,
            glowRadius: 0,
            sensitivityHalo: 0,
            haloWidth: 1,
            progress: 1,
            stateFlags: spannedFlags,
            shadowOffset: .zero,
        )
        let z3 = ZoneInstanceABI(
            bounds: SIMD4<Float>(50, 50, 12, 12),
            cornerRadii: SIMD4<Float>(2, 2, 2, 2),
            fillColor: SIMD4<Float>(1, 1, 1, 1),
            accentColor: SIMD4<Float>(1, 1, 1, 1),
            borderColor: SIMD4<Float>(1, 1, 1, 1),
            borderWidth: 1,
            glowRadius: 0,
            sensitivityHalo: 0,
            haloWidth: 1,
            progress: 1,
            stateFlags: spannedFlags,
            shadowOffset: .zero,
        )
        let fieldZones: [ZoneInstanceABI] = [z0, z1, z2, z3]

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

        let guide = TilingGuideInstanceABI(
            bounds: SIMD4<Float>(8, 8, 48, 48),
            primaryColor: SIMD4<Float>(1, 1, 1, 1),
            secondaryColor: SIMD4<Float>(0, 1, 0, 1),
            pointer: SIMD2<Float>(48, 32),
            lineWidth: 2,
            centerRatio: 0.25,
            cornerRadius: 4,
            progress: 1,
            kind: 0,
            activeSector: 2,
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
            blendingEnabled: [true],
            functionConstants: makeUintConstant(1, index: 0),
        )

        let width = 64
        let height = 64
        let quadrantTexture = try makeQuadrantTexture(device: oracle.device, width: 64, height: 64)
        let uniforms = WindowProxyUniformsABI(
            viewport: OverlayViewportABI(width: width, height: height),
            rimColor: SIMD4<Float>(0, 0, 0, 0),
            shadowColor: SIMD4<Float>(0, 0, 0, 0),
            burnColor: SIMD4<Float>(0, 0, 0, 0),
            shadowFeather: 0,
            rimWidth: 0,
            hdrBoost: 0,
            burnEmberWidth: 1.5,
            shadowOffset: .zero,
            mode: 1,
            flags: 0,
        )

        let edgeCases: [(edge: UInt32, targetBounds: SIMD4<Float>, funnelProbe: (x: Int, y: Int), expectedRGB: (UInt8, UInt8, UInt8))] = [
            (0, SIMD4<Float>(28, 54, 8, 8), (30, 58), (0, 0, 255)),
            (1, SIMD4<Float>(28, 2, 8, 8), (30, 6), (255, 0, 0)),
            (2, SIMD4<Float>(2, 28, 8, 8), (6, 30), (255, 0, 0)),
            (3, SIMD4<Float>(54, 28, 8, 8), (58, 30), (0, 255, 0)),
        ]

        for edgeCase in edgeCases {
            let midInstance = WindowProxyInstanceABI(
                bounds: SIMD4<Float>(16, 16, 32, 32),
                targetBounds: edgeCase.targetBounds,
                uvBounds: SIMD4<Float>(0, 0, 1, 1),
                cornerRadii: SIMD4<Float>(2, 2, 2, 2),
                progress: 0.45,
                opacity: 1,
                pixelBlockSize: 2,
                edgePeekExtent: 6,
                feather: 0.2,
                shadowPad: 0,
                edge: edgeCase.edge,
                flags: 0,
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
            if edgeCase.expectedRGB.0 > 0 { #expect(midTexels[probeIdx] >= 180) }
            if edgeCase.expectedRGB.1 > 0 { #expect(midTexels[probeIdx + 1] >= 180) }
            if edgeCase.expectedRGB.2 > 0 { #expect(midTexels[probeIdx + 2] >= 180) }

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
            blendingEnabled: [true],
            functionConstants: makeFocusBorderConstants(style: 5, glowEnabled: true),
        )
        let zonePipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex",
            fragmentFunction: "zone_overlay_fragment",
            colorPixelFormats: [.rgba16Float],
            blendingEnabled: [true],
        )

        let targetWidth = 64
        let targetHeight = 64
        let viewport = OverlayViewportABI(width: 6_016, height: 3_384, pixelScale: 2)

        let focusTarget = try oracle.makeTexture(width: targetWidth, height: targetHeight, pixelFormat: .rgba16Float, usage: [.renderTarget, .shaderRead])
        let focusUniforms = FocusBorderUniformsABI(
            viewport: viewport,
            time: 0,
            hdrBoost: 0.5,
            railWidth: 0,
            sheenWidth: 0.2,
            style: 5,
            flags: 0,
        )
        let focusInstance = FocusBorderInstanceABI(
            bounds: SIMD4<Float>(4_000, 2_000, 1_900, 1_300),
            cornerRadii: SIMD4<Float>(64, 64, 64, 64),
            primaryColor: SIMD4<Float>(0.2, 0.7, 1.0, 1.0),
            secondaryColor: SIMD4<Float>(0.8, 0.3, 1.0, 1.0),
            glowColor: SIMD4<Float>(0.3, 0.9, 1.0, 0.8),
            thickness: 120,
            glowRadius: 0.02,
            progress: 1,
            animationSpeed: 1,
            railOffset: 0,
            railSpan: 0,
            alignment: 2,
            flags: 0,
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
        let zoneUniforms = ZonePassUniformsABI(
            viewport: viewport,
            glowColor: SIMD4<Float>(0.2, 0.8, 1.0, 0.9),
            shadowColor: SIMD4<Float>(0, 0, 0, 0.5),
            morphK: 16,
            shadowFeather: 8,
            hdrBoost: 0.25,
            glassRimIntensity: 0.25,
            zoneOffset: 0,
            zoneCount: 1,
            appearance: 1,
            flags: 1 << 6,
        )
        let zoneInstance = ZoneInstanceABI(
            bounds: SIMD4<Float>(4_000, 2_000, 1_900, 1_300),
            cornerRadii: SIMD4<Float>(64, 64, 64, 64),
            fillColor: SIMD4<Float>(0.1, 0.3, 0.8, 0.7),
            accentColor: SIMD4<Float>(0.4, 0.8, 1.0, 0.8),
            borderColor: SIMD4<Float>(1, 1, 1, 0.9),
            borderWidth: 2,
            glowRadius: 0.02,
            sensitivityHalo: 6,
            haloWidth: 1,
            progress: 1,
            stateFlags: (1 << 1) | (1 << 6),
            shadowOffset: SIMD2<Float>(0, 4),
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
            blendingEnabled: [true],
            functionConstants: makeFocusBorderConstants(style: 1, glowEnabled: false),
        )
        let cachedRotating = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeFocusBorderConstants(style: 1, glowEnabled: false),
        )
        let reversedOrderRotating = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeFocusBorderConstantsReversed(style: 1, glowEnabled: false),
        )
        let defaultNilConstants = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: nil,
        )
        let defaultEmptyConstants = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: MTLFunctionConstantValues(),
        )
        let auroraPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeFocusBorderConstants(style: 2, glowEnabled: false),
        )
        let rotatingGlowPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "focus_border_vertex",
            fragmentFunction: "focus_border_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeFocusBorderConstants(style: 1, glowEnabled: true),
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
            blendingEnabled: [true],
            functionConstants: makeUintConstant(2, index: 0),
        )
        let burnProxy = try await pipelineLibrary.renderPipeline(
            vertexFunction: "window_proxy_vertex",
            fragmentFunction: "window_proxy_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeUintConstant(3, index: 0),
        )
        #expect(dissolveProxy !== burnProxy)

        let glassZone = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex",
            fragmentFunction: "zone_overlay_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeUintConstant(1, index: 0),
        )
        let customZone = try await pipelineLibrary.renderPipeline(
            vertexFunction: "zone_quad_vertex",
            fragmentFunction: "zone_overlay_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeUintConstant(2, index: 0),
        )
        #expect(glassZone !== customZone)

        let dropGuide = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex",
            fragmentFunction: "tiling_guide_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeUintConstant(0, index: 1),
        )
        let splitGuide = try await pipelineLibrary.renderPipeline(
            vertexFunction: "tiling_guide_vertex",
            fragmentFunction: "tiling_guide_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
            functionConstants: makeUintConstant(1, index: 1),
        )
        #expect(dropGuide !== splitGuide)
    }

    @Test
    func layerEffectsSdfAndRadialStepRingsRenderAccurately() async throws {
        let oracle = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
        let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
        let ring = try FrameRing(device: oracle.device, depth: .double)

        let width = 64
        let height = 64
        let source = try makeSolidTexture(device: oracle.device, width: width, height: height, rgba: (0, 0, 0, 255))
        let zeroRimOutput = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.shaderRead, .shaderWrite])
        let zeroRimUniforms = ClearGlassUniformsABI(
            bounds: SIMD4<Float>(32, 32, 16, 16),
            cornerRadii: SIMD4<Float>(0, 0, 0, 0),
            tintColor: SIMD4<Float>(0, 0, 1, 1),
            rimColor: SIMD4<Float>(1, 0, 0, 1),
            feather: 1,
            bend: 0,
            dispersion: 0,
            frost: 0,
            rimWidth: 0,
            refractiveIndex: 1.5,
            flags: 0,
            specularStrength: 0,
        )
        let zeroRimBuffer = try oracle.makeBuffer(copying: zeroRimUniforms)
        try await oracle.runCompute(
            library: library,
            functionName: "layer_effects_sdf",
            gridSize: MTLSize(width: width, height: height, depth: 1),
            threadgroupSize: MTLSize(width: 8, height: 8, depth: 1),
            residentAllocations: [zeroRimOutput, source, zeroRimBuffer],
        ) { table in
            table.setTexture(zeroRimOutput.gpuResourceID, index: 0)
            table.setTexture(source.gpuResourceID, index: 1)
            table.setAddress(zeroRimBuffer.gpuAddress, index: 0)
        }
        let zeroRimTexels = MetalOracleHarness.readRGBA8Texels(from: zeroRimOutput)
        let edgeIdx = (16 * width + 32) * 4
        expectNoDifference(zeroRimTexels[edgeIdx], 0)
        #expect(zeroRimTexels[edgeIdx + 2] >= 120)

        var withRimUniforms = zeroRimUniforms
        withRimUniforms.rimWidth = 2
        let rimOutput = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.shaderRead, .shaderWrite])
        let rimBuffer = try oracle.makeBuffer(copying: withRimUniforms)
        try await oracle.runCompute(
            library: library,
            functionName: "layer_effects_sdf",
            gridSize: MTLSize(width: width, height: height, depth: 1),
            threadgroupSize: MTLSize(width: 8, height: 8, depth: 1),
            residentAllocations: [rimOutput, source, rimBuffer],
        ) { table in
            table.setTexture(rimOutput.gpuResourceID, index: 0)
            table.setTexture(source.gpuResourceID, index: 1)
            table.setAddress(rimBuffer.gpuAddress, index: 0)
        }
        let rimTexels = MetalOracleHarness.readRGBA8Texels(from: rimOutput)
        #expect(rimTexels[edgeIdx] >= 240)

        let radialPipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: "radial_menu_vertex",
            fragmentFunction: "radial_menu_fragment",
            colorPixelFormats: [.rgba8Unorm],
            blendingEnabled: [true],
        )
        let radialTarget = try oracle.makeTexture(width: 64, height: 64, pixelFormat: .rgba8Unorm, usage: [.renderTarget, .shaderRead])
        let radialUniforms = RadialMenuUniformsABI(
            viewport: OverlayViewportABI(width: 64, height: 64),
            primaryColor: SIMD4<Float>(0, 0, 1, 1),
            secondaryColor: SIMD4<Float>(0, 0, 1, 1),
            borderColor: SIMD4<Float>(0, 0, 0, 0),
            glowColor: SIMD4<Float>(0, 1, 0, 1),
            center: SIMD2<Float>(32, 32),
            pointer: SIMD2<Float>(32, 12),
            sectorAxis: SIMD2<Float>(0, -1),
            sectorArc: SIMD2<Float>(0.9, 0.96),
            time: 0,
            progress: 1,
            innerRadius: 10,
            outerRadius: 28,
            cornerRadius: 28,
            borderWidth: 0,
            deadzoneRadius: 5,
            ringStepWidth: 8,
            rimIntensity: 0,
            rippleAmplitude: 0,
            hdrBoost: 0,
            entryScale: 0.84,
            ringIndex: 1,
            maxVisitedRing: 2,
            segmentCount: 32,
            flags: 1 << 2,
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

// --- [ABI_MIRRORS] ---------------------------------------------------------------------

private struct OverlayViewportABI: BitwiseCopyable {
    let invSize: SIMD2<Float>
    let pixelScale: Float
    let invPixelScale: Float

    init(width: Int, height: Int, pixelScale: Float = 1) {
        self.invSize = SIMD2<Float>(1 / Float(width), 1 / Float(height))
        self.pixelScale = pixelScale
        self.invPixelScale = 1 / pixelScale
    }
}

private struct RadialMenuUniformsABI: BitwiseCopyable {
    let viewport: OverlayViewportABI
    let primaryColor: SIMD4<Float>
    let secondaryColor: SIMD4<Float>
    let borderColor: SIMD4<Float>
    let glowColor: SIMD4<Float>
    let center: SIMD2<Float>
    let pointer: SIMD2<Float>
    let sectorAxis: SIMD2<Float>
    let sectorArc: SIMD2<Float>
    let time: Float
    let progress: Float
    let innerRadius: Float
    let outerRadius: Float
    let cornerRadius: Float
    let borderWidth: Float
    let deadzoneRadius: Float
    let ringStepWidth: Float
    let rimIntensity: Float
    let rippleAmplitude: Float
    let hdrBoost: Float
    let entryScale: Float
    let ringIndex: UInt32
    let maxVisitedRing: UInt32
    let segmentCount: UInt32
    let flags: UInt32
}

private struct ZonePassUniformsABI: BitwiseCopyable {
    let viewport: OverlayViewportABI
    let glowColor: SIMD4<Float>
    let shadowColor: SIMD4<Float>
    let morphK: Float
    let shadowFeather: Float
    let hdrBoost: Float
    let glassRimIntensity: Float
    var zoneOffset: UInt32
    var zoneCount: UInt32
    let appearance: UInt32
    let flags: UInt32
}

private struct ZoneInstanceABI: BitwiseCopyable {
    let bounds: SIMD4<Float>
    let cornerRadii: SIMD4<Float>
    let fillColor: SIMD4<Float>
    let accentColor: SIMD4<Float>
    let borderColor: SIMD4<Float>
    let borderWidth: Float
    let glowRadius: Float
    let sensitivityHalo: Float
    let haloWidth: Float
    let progress: Float
    let stateFlags: UInt32
    let shadowOffset: SIMD2<Float>
}

private struct TilingGuideInstanceABI: BitwiseCopyable {
    let bounds: SIMD4<Float>
    let primaryColor: SIMD4<Float>
    let secondaryColor: SIMD4<Float>
    let pointer: SIMD2<Float>
    let lineWidth: Float
    let centerRatio: Float
    let cornerRadius: Float
    let progress: Float
    let kind: UInt32
    let activeSector: UInt32
}

private struct FocusBorderUniformsABI: BitwiseCopyable {
    let viewport: OverlayViewportABI
    let time: Float
    let hdrBoost: Float
    let railWidth: Float
    let sheenWidth: Float
    let style: UInt32
    let flags: UInt32
}

private struct FocusBorderInstanceABI: BitwiseCopyable {
    let bounds: SIMD4<Float>
    let cornerRadii: SIMD4<Float>
    let primaryColor: SIMD4<Float>
    let secondaryColor: SIMD4<Float>
    let glowColor: SIMD4<Float>
    let thickness: Float
    let glowRadius: Float
    let progress: Float
    let animationSpeed: Float
    let railOffset: Float
    let railSpan: Float
    let alignment: UInt32
    let flags: UInt32
}

private struct WindowProxyUniformsABI: BitwiseCopyable {
    let viewport: OverlayViewportABI
    let rimColor: SIMD4<Float>
    let shadowColor: SIMD4<Float>
    let burnColor: SIMD4<Float>
    let shadowFeather: Float
    let rimWidth: Float
    let hdrBoost: Float
    let burnEmberWidth: Float
    let shadowOffset: SIMD2<Float>
    var mode: UInt32
    let flags: UInt32
}

private struct WindowProxyInstanceABI: BitwiseCopyable {
    let bounds: SIMD4<Float>
    let targetBounds: SIMD4<Float>
    let uvBounds: SIMD4<Float>
    let cornerRadii: SIMD4<Float>
    var progress: Float
    let opacity: Float
    let pixelBlockSize: Float
    let edgePeekExtent: Float
    let feather: Float
    let shadowPad: Float
    let edge: UInt32
    let flags: UInt32
}

private struct ClearGlassUniformsABI: BitwiseCopyable {
    let bounds: SIMD4<Float>
    let cornerRadii: SIMD4<Float>
    let tintColor: SIMD4<Float>
    let rimColor: SIMD4<Float>
    let feather: Float
    let bend: Float
    let dispersion: Float
    let frost: Float
    var rimWidth: Float
    let refractiveIndex: Float
    let flags: UInt32
    let specularStrength: Float
}

// --- [HELPERS] -------------------------------------------------------------------------

private func makeFocusBorderConstants(style: UInt32, glowEnabled: Bool) -> MTLFunctionConstantValues {
    let constants = MTLFunctionConstantValues()
    var styleValue = style
    var glowValue = glowEnabled
    withUnsafePointer(to: &styleValue) { ptr in
        unsafe constants.setConstantValue(ptr, type: .uint, index: 0)
    }
    withUnsafePointer(to: &glowValue) { ptr in
        unsafe constants.setConstantValue(ptr, type: .bool, index: 1)
    }
    return constants
}

private func makeFocusBorderConstantsReversed(style: UInt32, glowEnabled: Bool) -> MTLFunctionConstantValues {
    let constants = MTLFunctionConstantValues()
    var styleValue = style
    var glowValue = glowEnabled
    withUnsafePointer(to: &glowValue) { ptr in
        unsafe constants.setConstantValue(ptr, type: .bool, index: 1)
    }
    withUnsafePointer(to: &styleValue) { ptr in
        unsafe constants.setConstantValue(ptr, type: .uint, index: 0)
    }
    return constants
}

private func makeUintConstant(_ value: UInt32, index: Int) -> MTLFunctionConstantValues {
    let constants = MTLFunctionConstantValues()
    var stored = value
    withUnsafePointer(to: &stored) { ptr in
        unsafe constants.setConstantValue(ptr, type: .uint, index: index)
    }
    return constants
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

private func requireRenderBuffer(in bindings: [any MTLBinding], index: Int) throws(MetalOracleError) -> BufferBindingContract {
    guard let bufferBinding = bindings.first(where: { binding in binding.type == .buffer && binding.index == index }) as? any MTLBufferBinding else {
        throw .reflectionUnavailable("Missing buffer binding at index \(index)")
    }
    let structType: MTLStructType? = bufferBinding.bufferStructType ?? bufferBinding.bufferPointerType?.elementStructType()
    let dataSize: Int = bufferBinding.bufferPointerType?.dataSize ?? bufferBinding.bufferDataSize
    let offsets: [String: Int] = structType.map { reflected in Dictionary(uniqueKeysWithValues: reflected.members.map { member in (member.name, member.offset) }) } ?? [:]
    return BufferBindingContract(name: bufferBinding.name, index: bufferBinding.index, dataSize: dataSize, memberOffsets: offsets)
}

private func requireSubstruct(in bindings: [any MTLBinding], index: Int, memberName: String) throws(MetalOracleError) -> BufferBindingContract {
    guard let bufferBinding = bindings.first(where: { binding in binding.type == .buffer && binding.index == index }) as? any MTLBufferBinding else {
        throw .reflectionUnavailable("Missing buffer binding at index \(index)")
    }
    let rootStruct = bufferBinding.bufferStructType ?? bufferBinding.bufferPointerType?.elementStructType()
    guard let member = rootStruct?.members.first(where: { entry in entry.name == memberName }), let sub = member.structType() else {
        throw .reflectionUnavailable("Missing struct member \(memberName) at buffer index \(index)")
    }
    let offsets: [String: Int] = Dictionary(uniqueKeysWithValues: sub.members.map { field in (field.name, field.offset) })
    let size = sub.members.map { field in field.offset + fieldSize(field.dataType) }.max() ?? 0
    return BufferBindingContract(name: memberName, index: index, dataSize: size, memberOffsets: offsets)
}

private func fieldSize(_ dataType: MTLDataType) -> Int {
    switch dataType {
        case .float, .uint, .int: 4
        case .float2: 8
        case .float3, .float4: 16
        default: 0
    }
}

private struct OverlayBindingLayout: ShaderBindingLayout {
    struct Parameters: BitwiseCopyable {
        let uniformAddress: MTLGPUAddress
        let instanceAddress: MTLGPUAddress
        let textureID: MTLResourceID?
    }

    static let tableSizes = ArgumentTableSizes(buffers: 2, textures: 1)

    static func bind(_ parameters: borrowing Parameters, into table: borrowing ArgumentTableWriter, scratch _: inout ScratchArena) throws(MetalPipelineError) {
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
        graph.residency.retain(renderPipeline: pipeline)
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
