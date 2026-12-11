internal import Benchmark
internal import BenchmarkSupport
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import MetalPipeline
internal import ShaderLayout
internal import TestSupport
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private enum GPUEnvironment: Sendable {
    case metal4(MetalGPUScene)
    case unavailable
}

// --- [MODELS] --------------------------------------------------------------------------

private struct TwoTextureUniformLayout<Uniforms: BitwiseCopyable>: ShaderBindingLayout {
    struct Parameters {
        let output: any MTLTexture
        let input: any MTLTexture
        let uniforms: Uniforms
    }

    static var tableSizes: ArgumentTableSizes { ArgumentTableSizes(buffers: 1, textures: 2) }

    static func bind(
        _ parameters: borrowing Parameters,
        into table: borrowing ArgumentTableWriter,
        scratch: inout ScratchArena,
        residency: inout RecordingResidency,
    ) throws(MetalPipelineError) {
        let slice = try scratch.allocate(parameters.uniforms)
        table.setTexture(parameters.output, at: 0, residency: &residency)
        table.setTexture(parameters.input, at: 1, residency: &residency)
        table.setAddress(slice.gpuAddress, at: 0)
    }
}

private struct MetalGPUScene: Sendable {
    let regime: Regime
    let width: Int
    let height: Int
    let frameRing: FrameRing
    let primer: TimestampPrimer
    let counterHeapPool: CounterHeapPool
    let clearGlassPipeline: any MTLComputePipelineState
    let liquidLensPipeline: any MTLComputePipelineState
    let kawaseDownPipeline: any MTLComputePipelineState
    let kawaseUpPipeline: any MTLComputePipelineState
    let vectorPipeline: any MTLComputePipelineState
    let sourceHDR: any MTLTexture
    let destinationHDR: any MTLTexture
    let halfHDR: any MTLTexture
    let destinationRGBA8: any MTLTexture
    let vectorBuffers: VectorSceneBuffers
    let timestampFrequencyHz: UInt64
}

private struct VectorCPUSceneFixture: Sendable {
    let paths: [VectorPath]
    let width: UInt32
    let height: UInt32
}

private struct FrameSlotCPUFixture: Sendable {
    let device: (any MTLDevice)?
    let drawCount: Int
    let uniforms: [SIMD4<Float>]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func verifyShaderLayoutConformance(pipelineLibrary: PipelineLibrary) async throws {
    func verify<Uniforms>(
        _ type: Uniforms.Type,
        for functionName: String,
        expectedOffsets: [String: Int],
    ) async throws {
        let bindings = try await pipelineLibrary.reflectComputeBindings(functionName: functionName)
        guard let binding = bindings.first(where: { item in item.type == .buffer && item.index == 0 }) as? any MTLBufferBinding,
            let members = binding.bufferStructType?.members
        else {
            throw MetalOracleError.reflectionUnavailable(functionName)
        }
        let contract = BufferBindingContract(
            name: binding.name,
            index: binding.index,
            dataSize: binding.bufferDataSize,
            memberOffsets: Dictionary(uniqueKeysWithValues: members.map { member in (member.name, member.offset) }),
        )
        try MetalOracleHarness.verifyStructLayout(type, against: contract, expectedOffsets: expectedOffsets)
    }

    try await verify(
        rasm_clear_glass_uniforms.self,
        for: "clear_glass_effect",
        expectedOffsets: ["bounds": 0, "feather": 64, "specular_strength": 92],
    )
    try await verify(
        rasm_liquid_lens_uniforms.self,
        for: "liquid_lens_effect",
        expectedOffsets: ["bounds": 0, "corner_radius": 64, "flags": 92],
    )
    try await verify(
        rasm_blur_uniforms.self,
        for: "blur_kawase_downsample",
        expectedOffsets: ["direction": 0, "radius": 8, "flags": 20],
    )
}

private func openMetalOracle() throws -> MetalOracleHarness? {
    do {
        return try MetalOracleHarness()
    } catch MetalOracleError.deviceUnavailable {
        return nil
    }
}

private func makeMetalGPUScene(for regime: Regime) async throws -> GPUEnvironment {
    guard let oracle = try openMetalOracle() else {
        return .unavailable
    }
    let (width, height, pathCount): (Int, Int, Int) =
        switch regime {
            case .easy: (1_920, 1_080, 32)
            case .hard: (3_840, 2_160, 256)
        }
    let library = try PipelineLibrary.loadEffectsLibrary(device: oracle.device)
    let pipelineLibrary = try PipelineLibrary(device: oracle.device, library: library)
    try await verifyShaderLayoutConformance(pipelineLibrary: pipelineLibrary)
    let primer = try await pipelineLibrary.makeTimestampPrimer()
    let clearGlassPipeline = try await pipelineLibrary.computePipeline(functionName: "clear_glass_effect")
    let liquidLensPipeline = try await pipelineLibrary.computePipeline(functionName: "liquid_lens_effect")
    let kawaseDownPipeline = try await pipelineLibrary.computePipeline(functionName: "blur_kawase_downsample")
    let kawaseUpPipeline = try await pipelineLibrary.computePipeline(functionName: "blur_kawase_upsample")
    let vectorPipeline = try await pipelineLibrary.computePipeline(functionName: "vector_resolve_compute")
    let frameRing = try FrameRing(device: oracle.device, depth: .triple, label: "MetalBenchmarks.\(regime.label)")
    let counterHeapPool = CounterHeapPool(device: oracle.device)

    let sourceDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: true)
    sourceDescriptor.storageMode = .shared
    sourceDescriptor.usage = .shaderRead
    guard let sourceHDR = oracle.device.makeTexture(descriptor: sourceDescriptor) else {
        throw MetalOracleError.resourceCreationFailed("Mipmapped HDR source texture")
    }
    let destinationHDR = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
    let halfHDR = try oracle.makeTexture(width: max(1, width / 2), height: max(1, height / 2), pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
    let destinationRGBA8 = try oracle.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm, usage: [.shaderRead, .shaderWrite])
    fillGradientHDRTexture(sourceHDR)

    let paths = makeProceduralVectorPaths(count: pathCount, width: Float(width), height: Float(height))
    let scene = VectorGeometry.buildScene(paths: paths, viewportWidth: UInt32(width), viewportHeight: UInt32(height))
    let vectorBuffers = try await scene.makeBuffers(frameRing: frameRing, pipelineLibrary: pipelineLibrary)
    let frequency = oracle.device.queryTimestampFrequency()

    return .metal4(
        MetalGPUScene(
            regime: regime,
            width: width,
            height: height,
            frameRing: frameRing,
            primer: primer,
            counterHeapPool: counterHeapPool,
            clearGlassPipeline: clearGlassPipeline,
            liquidLensPipeline: liquidLensPipeline,
            kawaseDownPipeline: kawaseDownPipeline,
            kawaseUpPipeline: kawaseUpPipeline,
            vectorPipeline: vectorPipeline,
            sourceHDR: sourceHDR,
            destinationHDR: destinationHDR,
            halfHDR: halfHDR,
            destinationRGBA8: destinationRGBA8,
            vectorBuffers: vectorBuffers,
            timestampFrequencyHz: frequency,
        )
    )
}

private func fillGradientHDRTexture(_ texture: any MTLTexture) {
    for level in 0..<texture.mipmapLevelCount {
        let width = max(1, texture.width >> level)
        let height = max(1, texture.height >> level)
        let row: [SIMD4<Float16>] = (0..<width).map { x in
            let u = (Float(x) + 0.5) / Float(width)
            return SIMD4(Float16(0.2 + 0.6 * u), Float16(0.35 + 0.4 * (1.0 - u)), Float16(0.55), Float16(1))
        }
        row.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for y in 0..<height {
                unsafe texture.replace(
                    region: MTLRegionMake2D(0, y, width, 1),
                    mipmapLevel: level,
                    withBytes: base,
                    bytesPerRow: raw.count,
                )
            }
        }
    }
}

private func readCenterPatchDigest(from texture: any MTLTexture, bytesPerPixel: Int) -> Digest {
    let patch = 16
    let originX = max(0, (texture.width - patch) / 2)
    let originY = max(0, (texture.height - patch) / 2)
    let clampedWidth = min(patch, texture.width)
    let clampedHeight = min(patch, texture.height)
    let rowBytes = clampedWidth * bytesPerPixel
    var bytes = [UInt8](repeating: 0, count: rowBytes * clampedHeight)
    bytes.withUnsafeMutableBytes { destination in
        if let base = destination.baseAddress {
            unsafe texture.getBytes(
                base,
                bytesPerRow: rowBytes,
                from: MTLRegionMake2D(originX, originY, clampedWidth, clampedHeight),
                mipmapLevel: 0,
            )
        }
    }
    let hasSignal = bytes.contains { byte in byte != 0 }
    verifyCondition(hasSignal, label: "GPU output center patch non-zero")
    return Digest.compute { digest in
        digest.combine(texture.width)
        digest.combine(texture.height)
        digest.combine(bytes: bytes)
    }
}

private func makeProceduralVectorPaths(count: Int, width: Float, height: Float) -> [VectorPath] {
    var prng = DeterministicPRNG(seed: 0x0E7A_0001)
    return (0..<count).map { index in
        let cx = index == 0 ? width * 0.5 : prng.nextFloat(in: (width * 0.1)...(width * 0.9))
        let cy = index == 0 ? height * 0.5 : prng.nextFloat(in: (height * 0.1)...(height * 0.9))
        let r = index == 0 ? max(64, min(width, height) * 0.12) : prng.nextFloat(in: 24...180)
        let p0 = SIMD2<Float>(cx - r, cy - r * 0.5)
        let p1 = SIMD2<Float>(cx + r, cy - r)
        let p2 = SIMD2<Float>(cx + r * 0.8, cy + r)
        let p3 = SIMD2<Float>(cx - r * 0.6, cy + r * 0.8)
        let segments: [VectorSegment] =
            index.isMultiple(of: 2)
            ? [.line(p0, p1), .quadratic(p1, SIMD2<Float>(cx + r * 1.2, cy), p2), .line(p2, p3), .line(p3, p0)]
            : [.cubic(p0, p1, p2, p3), .line(p3, p0)]
        return VectorPath(
            segments: segments,
            fillColor: SIMD4<Float>(
                Float((index * 37) % 255) / 255.0,
                Float((index * 73) % 255) / 255.0,
                Float((index * 113) % 255) / 255.0,
                1.0,
            ),
        )
    }
}

private func makeVectorCPUFixture(for regime: Regime) -> VectorCPUSceneFixture {
    let count: Int =
        switch regime {
            case .easy: 16
            case .hard: 256
        }
    return VectorCPUSceneFixture(
        paths: makeProceduralVectorPaths(count: count, width: 3_840, height: 2_160),
        width: 3_840,
        height: 2_160,
    )
}

private func makeFrameSlotCPUFixture(for regime: Regime) -> FrameSlotCPUFixture {
    let drawCount: Int =
        switch regime {
            case .easy: 64
            case .hard: 1_000
        }
    let uniforms: [SIMD4<Float>] = (0..<drawCount).map { index in
        SIMD4<Float>(Float(index), Float(index % 16), 0.5, 1.0)
    }
    let device = MTLCreateSystemDefaultDevice()
    let metal4Device: (any MTLDevice)? = device.flatMap { dev in dev.supportsFamily(.metal4) ? dev : nil }
    return FrameSlotCPUFixture(device: metal4Device, drawCount: drawCount, uniforms: uniforms)
}

// --- [GPU_EXECUTION]

private func runTimedComputePass(
    scene: MetalGPUScene,
    label: String,
    record: (BenchmarkMetric, Int) -> Void,
    bindWorkload: (inout PassGraph) throws(MetalPipelineError) -> (inout ComputePassScope) -> Void,
) async throws {
    let counterHeap = try scene.counterHeapPool.acquire()
    defer { scene.counterHeapPool.release(counterHeap) }

    let slot = try await scene.frameRing.acquireSlot()
    let submissionID = try scene.frameRing.submit(slot, label: label) { graph throws(MetalPipelineError) in
        let encodeWorkload = try bindWorkload(&graph)
        graph.residency.retain(computePipeline: scene.primer.pipeline)
        try graph.computePass(label: label) { pass in
            scene.primer.prime(pass.encoder)
            pass.writeTimestamp(counterHeap: counterHeap, index: 0)
            pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
            encodeWorkload(&pass)
            pass.writeTimestamp(counterHeap: counterHeap, index: 1)
        }
    }
    let metrics = try await scene.frameRing.awaitCompletion(submissionID)
    verifyCondition(metrics.error == nil, label: "\(label) GPU commit error-free")
    verifyCondition(metrics.gpuEndTime >= metrics.gpuStartTime, label: "\(label) monotonic GPU commit timestamps")

    let frameMicroseconds = Int(((metrics.gpuEndTime - metrics.gpuStartTime) * 1_000_000.0).rounded())
    record(GPUMetric.frameTimeMicroseconds, max(0, frameMicroseconds))

    let ticks: [UInt64] = (try counterHeap.resolveCounterRange(0..<2)).map(TimestampPrimer.deduplicatedTicks(from:)) ?? []
    let elapsedTicks: UInt64 =
        if let first = ticks.first, let last = ticks.last, last >= first {
            last - first
        } else {
            0
        }
    if elapsedTicks > 0, scene.timestampFrequencyHz > 0 {
        let counterMicroseconds = Int((Double(elapsedTicks) / Double(scene.timestampFrequencyHz)) * 1_000_000.0)
        record(GPUMetric.counterTimeMicroseconds, max(0, counterMicroseconds))
    }
}

// --- [WORKLOADS]

private func measureClearGlassGPU(
    _ environment: GPUEnvironment,
    record: (BenchmarkMetric, Int) -> Void,
) async throws -> Digest {
    guard case .metal4(let scene) = environment else {
        return Digest.compute { digest in digest.combine(0) }
    }
    let viewport = SIMD2<Float>(Float(scene.width), Float(scene.height))
    let extent = viewport * 0.42
    let origin = (viewport - extent) * 0.5
    let uniforms = rasm_clear_glass_uniforms(
        bounds: SIMD4<Float>(origin.x, origin.y, extent.x, extent.y),
        corner_radii: SIMD4<Float>(28, 28, 28, 28),
        tint_color: SIMD4<Float>(0.92, 0.95, 1.0, 0.18),
        rim_color: SIMD4<Float>(1.0, 1.0, 1.0, 0.35),
        feather: 1.5,
        bend: 0.08,
        dispersion: 2.5,
        frost: 1.5,
        rim_width: 1.5,
        refractive_index: 1.48,
        flags: .continuous,
        specular_strength: 0.25,
    )
    try await runTimedComputePass(scene: scene, label: "Bench.ClearGlass.\(scene.regime.label)", record: record) { graph throws(MetalPipelineError) in
        let table = try graph.bindLayout(
            TwoTextureUniformLayout<rasm_clear_glass_uniforms>.self,
            parameters: TwoTextureUniformLayout.Parameters(
                output: scene.destinationHDR,
                input: scene.sourceHDR,
                uniforms: uniforms,
            ),
        )
        return { pass in
            pass.setComputePipelineState(scene.clearGlassPipeline)
            pass.setArgumentTable(table)
            pass.dispatchThreads(
                MTLSize(width: scene.width, height: scene.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1),
            )
        }
    }
    return readCenterPatchDigest(from: scene.destinationHDR, bytesPerPixel: 8)
}

private func measureLiquidLensAndKawaseGPU(
    _ environment: GPUEnvironment,
    record: (BenchmarkMetric, Int) -> Void,
) async throws -> Digest {
    guard case .metal4(let scene) = environment else {
        return Digest.compute { digest in digest.combine(0) }
    }
    let lensUniforms = rasm_liquid_lens_uniforms(
        bounds: SIMD4<Float>(0, 0, Float(scene.width), Float(scene.height)),
        tint_color: SIMD4<Float>(0.85, 0.93, 1.0, 0.14),
        rim_color: SIMD4<Float>(1.0, 1.0, 1.0, 0.42),
        center: SIMD2<Float>(Float(scene.width) * 0.5, Float(scene.height) * 0.5),
        extent: SIMD2<Float>(Float(scene.width) * 0.36, Float(scene.height) * 0.36),
        corner_radius: 48,
        thickness: 0.85,
        refractive_index: 1.52,
        dispersion: 0.04,
        fresnel_strength: 0.65,
        band_angle: 0.65,
        band_width: 0.25,
        flags: [],
    )
    let blurUniforms = rasm_blur_uniforms(
        direction: SIMD2<Float>(1, 0),
        radius: 2.0,
        sigma: 4.0,
        tap_count: 8,
        flags: [],
    )
    try await runTimedComputePass(scene: scene, label: "Bench.LensKawase.\(scene.regime.label)", record: record) { graph throws(MetalPipelineError) in
        let lensTable = try graph.bindLayout(
            TwoTextureUniformLayout<rasm_liquid_lens_uniforms>.self,
            parameters: TwoTextureUniformLayout.Parameters(
                output: scene.destinationHDR,
                input: scene.sourceHDR,
                uniforms: lensUniforms,
            ),
        )
        let downTable = try graph.bindLayout(
            TwoTextureUniformLayout<rasm_blur_uniforms>.self,
            parameters: TwoTextureUniformLayout.Parameters(
                output: scene.halfHDR,
                input: scene.destinationHDR,
                uniforms: blurUniforms,
            ),
        )
        let upTable = try graph.bindLayout(
            TwoTextureUniformLayout<rasm_blur_uniforms>.self,
            parameters: TwoTextureUniformLayout.Parameters(
                output: scene.destinationHDR,
                input: scene.halfHDR,
                uniforms: blurUniforms,
            ),
        )
        return { pass in
            pass.setComputePipelineState(scene.liquidLensPipeline)
            pass.setArgumentTable(lensTable)
            pass.dispatchThreads(
                MTLSize(width: scene.width, height: scene.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1),
            )
            pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
            pass.setComputePipelineState(scene.kawaseDownPipeline)
            pass.setArgumentTable(downTable)
            pass.dispatchThreads(
                MTLSize(width: scene.halfHDR.width, height: scene.halfHDR.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1),
            )
            pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
            pass.setComputePipelineState(scene.kawaseUpPipeline)
            pass.setArgumentTable(upTable)
            pass.dispatchThreads(
                MTLSize(width: scene.width, height: scene.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1),
            )
        }
    }
    return readCenterPatchDigest(from: scene.destinationHDR, bytesPerPixel: 8)
}

private func measureVectorRasterGPU(
    _ environment: GPUEnvironment,
    record: (BenchmarkMetric, Int) -> Void,
) async throws -> Digest {
    guard case .metal4(let scene) = environment else {
        return Digest.compute { digest in digest.combine(0) }
    }
    try await runTimedComputePass(scene: scene, label: "Bench.VectorRaster.\(scene.regime.label)", record: record) { graph throws(MetalPipelineError) in
        let table = try scene.vectorBuffers.bindResolve(output: scene.destinationRGBA8, into: &graph)
        return { pass in
            pass.setComputePipelineState(scene.vectorPipeline)
            pass.setArgumentTable(table)
            pass.dispatchThreads(
                MTLSize(width: scene.width, height: scene.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1),
            )
        }
    }
    return readCenterPatchDigest(from: scene.destinationRGBA8, bytesPerPixel: 4)
}

private func measureVectorGeometryCPU(_ fixture: VectorCPUSceneFixture) -> Digest {
    let scene = VectorGeometry.buildScene(
        paths: fixture.paths,
        viewportWidth: fixture.width,
        viewportHeight: fixture.height,
    )
    return Digest.compute { digest in
        digest.combine(scene.primitives.count)
        digest.combine(scene.molecules.count)
        digest.combine(scene.deduplicatedGeometryCount)
        for primitive in scene.primitives.prefix(16) {
            digest.combine(primitive.geometryDigest)
        }
    }
}

private func measureFrameSlotCPUEncoding(_ fixture: FrameSlotCPUFixture) throws -> Digest {
    guard let device = fixture.device else {
        return Digest.compute { digest in digest.combine(fixture.drawCount) }
    }
    var arena = ScratchArena(device: device, initialCapacity: 65_536)
    var pool = ArgumentTablePool(device: device)
    let sizes = ArgumentTableSizes(buffers: 2, textures: 1)
    let addressXor: UInt64 = try fixture.uniforms.reduce(0) { acc, uniform in
        let slice = try arena.allocate(uniform)
        let table = try pool.acquire(sizes: sizes)
        let writer = ArgumentTableWriter(table: table)
        writer.setAddress(slice.gpuAddress, at: 0)
        return acc ^ UInt64(slice.byteCount)
    }
    let activeCount = pool.activeTables.count
    let slabCount = arena.buffers.count
    arena.reset()
    pool.reset()
    return Digest.compute { digest in
        digest.combine(activeCount)
        digest.combine(slabCount)
        digest.combine(addressXor)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    registerAsyncRegimes(
        "Metal/ClearGlass4KBudget",
        profile: .gpu,
        maxIterations: 30,
        build: makeMetalGPUScene,
        measure: measureClearGlassGPU,
    )
    registerAsyncRegimes(
        "Metal/LiquidLensAndKawase4KBudget",
        profile: .gpu,
        maxIterations: 30,
        build: makeMetalGPUScene,
        measure: measureLiquidLensAndKawaseGPU,
    )
    registerAsyncRegimes(
        "Metal/VectorRaster4KBudget",
        profile: .gpu,
        maxIterations: 30,
        build: makeMetalGPUScene,
        measure: measureVectorRasterGPU,
    )
    registerRegimes(
        "Metal/VectorGeometryAndXXH64",
        profile: .alloc,
        maxIterations: 400,
        build: makeVectorCPUFixture,
        measure: measureVectorGeometryCPU,
    )
    registerRegimes(
        "Metal/FrameSlotCPUEncoding",
        profile: .alloc,
        maxIterations: 200,
        build: makeFrameSlotCPUFixture,
        measure: measureFrameSlotCPUEncoding,
    )
}
