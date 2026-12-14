internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let compileTargets: [(family: String, function: String)] = [
    ("glass", "clear_glass_effect"), ("blur", "blur_surface_gaussian"), ("finishing", "finishing_ink_contours"), ("viewport", "viewport_ambient_occlusion"), ("visualization", "glyph_shade_extrude")
]

private let stitchableFamilies: [(family: String, effects: [any InlineSurfaceEffect])] = [
    (
        "distortion",
        [
            WarpEffect.heatVibration(), WarpEffect.lensWarp(), WarpEffect.projectionReproject(), WarpEffect.curvedEdgeScroll(), WarpEffect.liquify(), WarpEffect.waveEquation(),
            WarpEffect.meshDeform(), WarpEffect.ripple(), WarpEffect.parametricDisplacement(), WarpEffect.embossRelief(), WarpEffect.pixelSort()
        ]
    ),
    (
        "media",
        [
            MediaEffect.grain(), MediaEffect.damage(), MediaEffect.crtRaster(), MediaEffect.vhsStatic(), MediaEffect.blockGlitch(), MediaEffect.jpegDegrade(), MediaEffect.dither(),
            MediaEffect.halftone(), MediaEffect.mosaic(), MediaEffect.asciiMosaic()
        ]
    ),
    (
        "optics",
        [
            OpticsEffect.bokehDoF(), OpticsEffect.velocityMotionBlur(), OpticsEffect.anisotropicKuwahara(), OpticsEffect.adaptiveSharpen(), OpticsEffect.nonLocalMeansDenoise(),
            OpticsEffect.diffractionPSF(), OpticsEffect.chromaticFringe()
        ]
    ),
    (
        "color",
        [
            ColorGradeEffect.wideGamut(), ColorGradeEffect.cdlGrade(), ColorGradeEffect.colorMixer(), ColorGradeEffect.parametricCurves(), ColorGradeEffect.toneMap(), ColorGradeEffect.clarity(),
            ColorGradeEffect.blend(), ColorGradeEffect.falseColorThermal(), ColorGradeEffect.chromaKey(), ColorGradeEffect.vignette(), ColorGradeEffect.threshold()
        ]
    ), ("glass", [LiquidDynamicsEffect.organicLiquidGlass(), LiquidDynamicsEffect.orbitingDrops(), LiquidDynamicsEffect.volumetricJelly(), LiquidDynamicsEffect.waterCaustics()]),
    ("materials", [SurfaceFinishEffect.foil(), SurfaceFinishEffect.glitter(), SurfaceFinishEffect.metallicCoat(), SurfaceFinishEffect.specularSweep(), SurfaceFinishEffect.pointGlare()]),
    ("transitions", [ImageTransition.linearCrossfade().frame(at: 0.5), ImageTransition.pageCurl().frame(at: 0.5), ImageTransition.tileFlip().frame(at: 0.5)]),
    ("viewport", [IsolineBands(interval: 0.1, indexEvery: 5, lineWidth: 1.5, bandFill: 0.4, low: .blue, high: .red, ink: .black)])
]

// --- [MODELS] --------------------------------------------------------------------------

private struct PassTimingFixture: Sendable {
    let renderer: Renderer
    let passes: [Pass]
    let output: any MTLTexture
}

private struct StageTimestampFixture: Sendable {
    let ring: FrameRing
    let heapPool: CounterHeapPool
    let primer: TimestampPrimer
    let copyPipeline: any MTLComputePipelineState
    let renderPipeline: any MTLRenderPipelineState
    let source: any MTLTexture
    let computeOut: any MTLTexture
    let renderOut: any MTLTexture
}

private struct HeapFixture: Sendable {
    let ring: FrameRing
    let heap: any MTLHeap
    let source: any MTLTexture
    let destination: any MTLTexture
    let residencySet: (any MTLResidencySet)?
    let residencyNs: Int
    let residencyBytes: Int
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func extractShader(_ pass: InlinePass) -> (shader: Shader, usage: Shader.UsageType) {
    switch pass {
    case .color(let shader): (shader, .colorEffect)
    case .distortion(let shader, _): (shader, .distortionEffect)
    case .layer(let shader, _): (shader, .layerEffect)
    }
}

private func resolvedTicks(_ heap: any MTL4CounterHeap, count: Int) -> [UInt64] {
    let stride = MemoryLayout<MTL4TimestampHeapEntry>.stride
    return switch try? heap.resolveCounterRange(0..<count) {
    case let data? where data.count >= count * stride:
        unsafe data.withUnsafeBytes { bytes in (0..<count).map { index in unsafe bytes.loadUnaligned(fromByteOffset: index * stride, as: MTL4TimestampHeapEntry.self).timestamp } }
    default: Array(repeating: 0, count: count)
    }
}

private func ticksToNs(start: UInt64, end: UInt64, frequency: UInt64) -> Int { frequency > 0 && start > 0 && end >= start ? Int((Double(end - start) * 1e9 / Double(frequency)).rounded()) : 0 }

private func makePassTimingFixture(width: Int, height: Int) throws(RenderingError) -> PassTimingFixture {
    let renderer = try Renderer.shared
    let device = renderer.device
    var lcg = DeterministicLCG(seed: BenchScales.seedBase ^ 0xA101)
    let points = (0..<8_192).map { _ in SIMD2<Float>(lcg.nextUnit(), lcg.nextUnit()) }
    let pointBuffer = try makeBuffer(points, device: device)
    let densityOut = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
    let terrain = try scalarR16Texture(device: device, width: width, height: height, frame: 0)
    let hillOut = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
    let grid = ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
    let region = PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
    let ramp = defaultVisualizationRamp()
    let densityPasses = try ChartVisualization.density(pointBuffer, count: points.count, into: densityOut, grid: grid, viewport: region, ramp: ramp, referenceCount: 8, scale: .logarithmic)
    let hillPass = try RasterVisualization.hillshade(
        terrain, into: hillOut, cellSize: SIMD2(1, 1), exaggeration: 2, lights: [RasterVisualization.TerrainLight(toward: simd_normalize(SIMD3(0.5, 0.5, 1)))], ramp: ramp)
    return PassTimingFixture(renderer: renderer, passes: densityPasses + [hillPass], output: hillOut)
}

private func makeStageTimestampFixture(width: Int, height: Int) async throws(RenderingError) -> StageTimestampFixture {
    let renderer = try Renderer.shared
    let device = renderer.device
    let ring = try FrameRing(device: device, depth: .triple, label: "MetalBench.StageTimestamps")
    let heapPool = CounterHeapPool(device: device)
    let renderLib = try renderer.pipelineLibrary()
    let primer = try await renderLib.makeTimestampPrimer()
    let effectLib = try EffectLibrary.pipelineLibrary(on: device)
    let copyPipeline = try await effectLib.computePipeline(functionName: "field_copy")
    let renderPipeline = try await effectLib.renderPipeline(vertexFunction: "celebration_burst", fragmentFunction: "celebration_paper", colorPixelFormats: [.rgba16Float], blendModes: [.additive])
    let source = try naturalTexture(device: device, width: width, height: height, frame: 0)
    let computeOut = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
    let renderOut = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .renderTarget])
    return StageTimestampFixture(
        ring: ring, heapPool: heapPool, primer: primer, copyPipeline: copyPipeline, renderPipeline: renderPipeline, source: source, computeOut: computeOut, renderOut: renderOut)
}

private func makeHeapFixture(width: Int, height: Int) async throws(RenderingError) -> HeapFixture {
    let renderer = try Renderer.shared
    let device = renderer.device
    let ring = try FrameRing(device: device, depth: .triple, label: "MetalBench.HeapPlacement")
    let texDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
    texDesc.usage = [.shaderRead, .shaderWrite]
    texDesc.storageMode = .private
    let sizeAlign = device.heapTextureSizeAndAlign(descriptor: texDesc)
    let heapDesc = MTLHeapDescriptor()
    heapDesc.type = .placement
    heapDesc.storageMode = .private
    heapDesc.size = max(sizeAlign.size, sizeAlign.align) * 4
    let heap: any MTLHeap =
        switch device.makeHeap(descriptor: heapDesc) {
        case let made?: made
        case nil: throw RenderingError(.unavailable(.buffer(bytes: heapDesc.size)))
        }
    let aligned = ((sizeAlign.size + sizeAlign.align - 1) / sizeAlign.align) * sizeAlign.align
    let source: any MTLTexture =
        switch heap.makeTexture(descriptor: texDesc, offset: 0) {
        case let made?: made
        case nil: throw RenderingError(.unavailable(.texture(width: width, height: height)))
        }
    let destination: any MTLTexture =
        switch heap.makeTexture(descriptor: texDesc, offset: aligned) {
        case let made?: made
        case nil: throw RenderingError(.unavailable(.texture(width: width, height: height)))
        }
    let staging = try naturalTexture(device: device, width: width, height: height, frame: 0)
    let seed = try await ring.submit(label: "HeapSeed") { graph throws(RenderingError) in
        try BlurEffect.gaussian(radius: 1).encode(source: staging, destination: source, context: .idle, budget: .full, into: &graph)
    }
    _ = try await ring.awaitCompletion(seed)
    let resDesc = MTLResidencySetDescriptor()
    resDesc.initialCapacity = 2
    let residency: (set: (any MTLResidencySet)?, ns: Int, bytes: Int) =
        switch try? device.makeResidencySet(descriptor: resDesc) {
        case let set?:
            {
                set.addAllocation(heap)
                let start = ContinuousClock.now
                set.commit()
                set.requestResidency()
                ring.commandQueue.addResidencySet(set)
                return (set, elapsedNanoseconds(ContinuousClock.now - start), set.allocatedSize)
            }()
        case nil: (nil, 0, 0)
        }
    return HeapFixture(ring: ring, heap: heap, source: source, destination: destination, residencySet: residency.set, residencyNs: residency.ns, residencyBytes: residency.bytes)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum PipelineSuite {
    internal static func register() {
        let measurement = Measurement.current

        let passMetrics: [BenchmarkMetric] = [
            MetalMetrics.gpuNs, MetalMetrics.encodeNs, MetalMetrics.cpuWaitNs, MetalMetrics.passNs("clear"), MetalMetrics.passNs("accumulate"), MetalMetrics.passNs("resolve"),
            MetalMetrics.passNs("hillshade"), MetalMetrics.passNs("total")
        ]
        Benchmark("Pipeline.passTimings", configuration: measurement.configuration(tags: ["resolution": "1920x1080"], timing: passMetrics)) { (benchmark: Benchmark, fixture: PassTimingFixture) in
            let start = ContinuousClock.now
            let metrics = try await fixture.renderer.run(fixture.passes, bundle: EffectLibrary.bundle, measurePasses: true)
            let totalNs = elapsedNanoseconds(ContinuousClock.now - start)
            benchmark.stopMeasurement()
            let gpuNs = Int(((metrics.gpuEndTime - metrics.gpuStartTime) * 1e9).rounded())
            let timings = metrics.passTimings.map { pass in pass.duration.map(elapsedNanoseconds) ?? 0 }
            let clearNs = !timings.isEmpty ? timings[0] : 0
            let accumNs = timings.count > 1 ? timings[1] : 0
            let resolveNs = timings.count > 2 ? timings[2] : 0
            let hillNs = timings.count > 3 ? timings[3] : 0
            let sumNs = timings.reduce(0, +)
            benchmark.measurement(MetalMetrics.gpuNs, max(1, gpuNs))
            benchmark.measurement(MetalMetrics.encodeNs, max(0, totalNs - gpuNs))
            benchmark.measurement(MetalMetrics.cpuWaitNs, max(0, totalNs))
            benchmark.measurement(MetalMetrics.passNs("clear"), clearNs)
            benchmark.measurement(MetalMetrics.passNs("accumulate"), accumNs)
            benchmark.measurement(MetalMetrics.passNs("resolve"), resolveNs)
            benchmark.measurement(MetalMetrics.passNs("hillshade"), hillNs)
            benchmark.measurement(MetalMetrics.passNs("total"), sumNs)
        } setup: { () throws(RenderingError) in
            try makePassTimingFixture(width: 1_920, height: 1_080)
        }

        let stageMetrics: [BenchmarkMetric] = [
            MetalMetrics.gpuNs, MetalMetrics.encodeNs, MetalMetrics.cpuWaitNs, MetalMetrics.stageNs("compute"), MetalMetrics.stageNs("vertex"), MetalMetrics.stageNs("fragment")
        ]
        Benchmark("Pipeline.stageTimestamps", configuration: measurement.configuration(tags: ["resolution": "1920x1080"], timing: stageMetrics)) {
            (benchmark: Benchmark, fixture: StageTimestampFixture) in
            let heap = try fixture.heapPool.acquire()
            defer { fixture.heapPool.release(heap) }
            let encStart = ContinuousClock.now
            let sub = try await fixture.ring.submit(label: "StageTimestamps") { graph throws(RenderingError) in
                try graph.computePass(label: "CopyTimed") { pass throws(RenderingError) in
                    fixture.primer.prime(pass.encoder)
                    pass.writeTimestamp(counterHeap: heap, index: 0, granularity: .precise)
                    let table = try pass.argumentTable(buffers: 0, textures: 2)
                    table.setTexture(fixture.computeOut.gpuResourceID, index: 0)
                    table.setTexture(fixture.source.gpuResourceID, index: 1)
                    pass.retain([fixture.computeOut, fixture.source])
                    pass.retain(computePipeline: fixture.copyPipeline)
                    pass.encoder.setComputePipelineState(fixture.copyPipeline)
                    pass.encoder.setArgumentTable(table)
                    let tg = MTLSize(width: 16, height: 16, depth: 1)
                    let groups = MTLSize(width: (fixture.computeOut.width + 15) / 16, height: (fixture.computeOut.height + 15) / 16, depth: 1)
                    pass.encoder.dispatchThreadgroups(threadgroupsPerGrid: groups, threadsPerThreadgroup: tg)
                    pass.writeTimestamp(counterHeap: heap, index: 1, granularity: .precise)
                }
                let rpd = MTL4RenderPassDescriptor()
                rpd.colorAttachments[0].texture = fixture.renderOut
                rpd.colorAttachments[0].loadAction = .clear
                rpd.colorAttachments[0].storeAction = .store
                rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
                let header = SIMD4<Float>(Float(fixture.renderOut.width), Float(fixture.renderOut.height), 0.35, 1.2)
                let motion = SIMD4<Float>(0.5, 0.7, 350, 450)
                let shape = SIMD4<Float>(1.4, .pi, 5, 42)
                let colors: [SIMD4<Float>] = [SIMD4(1, 0.4, 0.2, 1), SIMD4(0.2, 0.8, 1, 1), SIMD4(0.9, 0.9, 0.2, 1)]
                let uniformBuf = try makeBuffer([header, motion, shape], device: fixture.ring.device)
                let colorBuf = try makeBuffer(colors, device: fixture.ring.device)
                try graph.renderPass(descriptor: rpd, label: "BurstTimed") { pass throws(RenderingError) in
                    pass.writeTimestamp(after: .vertex, counterHeap: heap, index: 2, granularity: .precise)
                    let vtable = try pass.argumentTable(buffers: 2, textures: 0)
                    vtable.setAddress(uniformBuf.gpuAddress, index: 0)
                    vtable.setAddress(colorBuf.gpuAddress, index: 1)
                    pass.retain([uniformBuf, colorBuf, fixture.renderOut])
                    pass.retain(renderPipeline: fixture.renderPipeline)
                    pass.encoder.setRenderPipelineState(fixture.renderPipeline)
                    pass.encoder.setArgumentTable(vtable, stages: .vertex)
                    pass.encoder.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 256)
                    pass.writeTimestamp(after: .vertex, counterHeap: heap, index: 3, granularity: .precise)
                    pass.writeTimestamp(after: .fragment, counterHeap: heap, index: 4, granularity: .precise)
                }
            }
            let encNs = elapsedNanoseconds(ContinuousClock.now - encStart)
            let waitStart = ContinuousClock.now
            let metrics = try await fixture.ring.awaitCompletion(sub)
            let waitNs = elapsedNanoseconds(ContinuousClock.now - waitStart)
            benchmark.stopMeasurement()
            let ticks = resolvedTicks(heap, count: 5)
            let freq = fixture.ring.device.queryTimestampFrequency()
            let gpuNs = Int(((metrics.gpuEndTime - metrics.gpuStartTime) * 1e9).rounded())
            benchmark.measurement(MetalMetrics.gpuNs, max(1, gpuNs))
            benchmark.measurement(MetalMetrics.encodeNs, encNs)
            benchmark.measurement(MetalMetrics.cpuWaitNs, waitNs)
            benchmark.measurement(MetalMetrics.stageNs("compute"), ticksToNs(start: ticks[0], end: ticks[1], frequency: freq))
            benchmark.measurement(MetalMetrics.stageNs("vertex"), ticksToNs(start: ticks[2], end: ticks[3], frequency: freq))
            benchmark.measurement(MetalMetrics.stageNs("fragment"), ticksToNs(start: ticks[3], end: ticks[4], frequency: freq))
        } setup: { () async throws(RenderingError) in
            try await makeStageTimestampFixture(width: 1_920, height: 1_080)
        }

        Benchmark("Pipeline.counterSampleBuffer", configuration: measurement.configuration(tags: ["resolution": "1920x1080"], timing: [MetalMetrics.sampleBufferGpuNs])) {
            (benchmark: Benchmark, surfaces: SharedSurfaces) in
            let probe = await PipelineInspector.shared.probeCounterSampleBuffer(device: surfaces.device, bundle: EffectLibrary.bundle, source: surfaces.naturalA, destination: surfaces.output)
            benchmark.stopMeasurement()
            benchmark.measurement(MetalMetrics.sampleBufferGpuNs, probe.gpuNs)
        } setup: { () async throws(RenderingError) in
            try sharedSurfaces(width: 1_920, height: 1_080)
        }

        let heapMetrics: [BenchmarkMetric] = [
            MetalMetrics.gpuNs, MetalMetrics.encodeNs, MetalMetrics.cpuWaitNs, MetalMetrics.heapBytes, MetalMetrics.heapUsedBytes, MetalMetrics.resourceBytes, MetalMetrics.residencyNs,
            MetalMetrics.residencyBytes
        ]
        Benchmark("Pipeline.heapPlacement", configuration: measurement.configuration(tags: ["resolution": "1920x1080"], timing: heapMetrics)) { (benchmark: Benchmark, fixture: HeapFixture) in
            let encStart = ContinuousClock.now
            let sub = try await fixture.ring.submit(label: "HeapBlur") { graph throws(RenderingError) in
                try BlurEffect.gaussian(radius: 8).encode(source: fixture.source, destination: fixture.destination, context: .idle, budget: .full, into: &graph)
            }
            let encNs = elapsedNanoseconds(ContinuousClock.now - encStart)
            let waitStart = ContinuousClock.now
            let metrics = try await fixture.ring.awaitCompletion(sub)
            let waitNs = elapsedNanoseconds(ContinuousClock.now - waitStart)
            benchmark.stopMeasurement()
            let gpuNs = Int(((metrics.gpuEndTime - metrics.gpuStartTime) * 1e9).rounded())
            benchmark.measurement(MetalMetrics.gpuNs, max(1, gpuNs))
            benchmark.measurement(MetalMetrics.encodeNs, encNs)
            benchmark.measurement(MetalMetrics.cpuWaitNs, waitNs)
            benchmark.measurement(MetalMetrics.heapBytes, fixture.heap.size)
            benchmark.measurement(MetalMetrics.heapUsedBytes, fixture.heap.usedSize)
            benchmark.measurement(MetalMetrics.resourceBytes, fixture.source.allocatedSize + fixture.destination.allocatedSize)
            benchmark.measurement(MetalMetrics.residencyNs, fixture.residencyNs)
            benchmark.measurement(MetalMetrics.residencyBytes, fixture.residencyBytes)
        } setup: { () async throws(RenderingError) in
            try await makeHeapFixture(width: 1_920, height: 1_080)
        }

        let compileMetrics: [BenchmarkMetric] = [
            MetalMetrics.compileColdNs, MetalMetrics.compileArchiveNs, MetalMetrics.compileBinaryArchiveNs, MetalMetrics.compileCachedNs, MetalMetrics.archiveBytes, MetalMetrics.binaryBytes,
            MetalMetrics.codeBytes, MetalMetrics.airInstructions, MetalMetrics.aluInstructions, MetalMetrics.textureInstructions, MetalMetrics.memoryInstructions
        ]
        compileTargets.forEach { family, function in
            Benchmark("Pipeline.compile", configuration: measurement.configuration(tags: ["family": family, "function": function], timing: compileMetrics)) {
                (benchmark: Benchmark, device: any MTLDevice) in
                let latency = try await PipelineInspector.shared.measureCompile(device: device, bundle: EffectLibrary.bundle, functionName: function)
                let air = await PipelineInspector.shared.airCounts(bundle: EffectLibrary.bundle, functionNames: [function])
                benchmark.stopMeasurement()
                benchmark.measurement(MetalMetrics.compileColdNs, latency.coldNs)
                benchmark.measurement(MetalMetrics.compileArchiveNs, latency.archiveNs)
                benchmark.measurement(MetalMetrics.compileBinaryArchiveNs, latency.binaryArchiveNs)
                benchmark.measurement(MetalMetrics.compileCachedNs, latency.cachedNs)
                benchmark.measurement(MetalMetrics.archiveBytes, latency.archiveBytes)
                benchmark.measurement(MetalMetrics.binaryBytes, latency.binaryBytes)
                benchmark.measurement(MetalMetrics.codeBytes, latency.codeBytes)
                benchmark.measurement(MetalMetrics.airInstructions, air.total)
                benchmark.measurement(MetalMetrics.aluInstructions, air.alu)
                benchmark.measurement(MetalMetrics.textureInstructions, air.texture)
                benchmark.measurement(MetalMetrics.memoryInstructions, air.memory)
            } setup: { () async throws(RenderingError) in
                try Renderer.shared.device
            }
        }

        stitchableFamilies.forEach { family, effects in
            Benchmark("Pipeline.stitchableCompile", configuration: measurement.configuration(tags: ["family": family, "shaders": "\(effects.count)"], timing: [MetalMetrics.stitchableCompileNs])) {
                (benchmark: Benchmark, compiledInputs: [(shader: Shader, usage: Shader.UsageType)]) in
                let start = ContinuousClock.now
                let failures = await withTaskGroup(of: Bool.self) { group in
                    compiledInputs.forEach { shader, usage in
                        group.addTask {
                            switch await Result(catching: { try await shader.compile(as: usage) }) {
                            case .success: false
                            case .failure: true
                            }
                        }
                    }
                    return await group.reduce(0) { count, failed in count + (failed ? 1 : 0) }
                }
                let elapsed = elapsedNanoseconds(ContinuousClock.now - start)
                benchmark.stopMeasurement()
                let _: Void =
                    switch failures == 0 {
                    case true: benchmark.measurement(MetalMetrics.stitchableCompileNs, elapsed)
                    case false: benchmark.error("Stitchable shader compilation failed for \(failures) entries in \(family)")
                    }
            } setup: {
                effects.map { effect in extractShader(effect.inlinePass(in: CGSize(width: 1_920, height: 1_080), context: .idle, budget: .full)) }
            }
        }
    }
}
