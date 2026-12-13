internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [CONSTANTS] -----------------------------------------------------------------------

private let gpuTime: BenchmarkMetric = .custom("gpu_ns", useScalingFactor: false)
private let resolutions: [(width: Int, height: Int)] = [(1_920, 1_080), (3_840, 2_160)]

// --- [MODELS] --------------------------------------------------------------------------

private struct Surface {
    let ring: FrameRing
    let source: any MTLTexture
    let destination: any MTLTexture
}

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage private struct MetalBenchmarkError: DomainError { @ErrorReason enum Reason { case rendering(RenderingError) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func paths(_ count: Int, width: Int, height: Int) -> [VectorPath] {
    (0..<count).map { index in
        let turn = Float(index) * 0.618_034
        let center = SIMD2<Float>(Float(width) * turn.truncatingRemainder(dividingBy: 1), Float(height) * (turn * 1.7).truncatingRemainder(dividingBy: 1))
        let radius = 24 + Float(index % 9) * 18
        let corners = (0..<4).map { quadrant in center + radius * SIMD2<Float>(cos(Float(quadrant) * .pi / 2), sin(Float(quadrant) * .pi / 2)) }
        let segments: [VectorSegment] = corners.indices.map { quadrant in
            let (start, end) = (corners[quadrant], corners[(quadrant + 1) % corners.count])
            return .cubic(start, start + 0.552_284_8 * (end - center), end + 0.552_284_8 * (start - center), end)
        }
        return VectorPath(
            segments: segments, fillColor: SIMD4(turn.truncatingRemainder(dividingBy: 1), 0.45, 1 - turn.truncatingRemainder(dividingBy: 1), 0.85),
            fillRule: index.isMultiple(of: 3) ? .evenOdd : .nonZero)
    }
}

private func scene(_ count: Int, width: Int, height: Int) -> VectorSceneData {
    VectorGeometry.buildScene(paths: paths(count, width: width, height: height), viewportWidth: UInt32(width), viewportHeight: UInt32(height))
}

private func surface(width: Int, height: Int) async throws(MetalBenchmarkError) -> Surface {
    try await MetalBenchmarkError.catching(as: MetalBenchmarkError.Reason.rendering) { () async throws(RenderingError) in
        let renderer = try Renderer.shared
        let imaging = try renderer.imageContext()
        let source = try imaging.makeTexture(width: width, height: height)
        _ = try await renderer.run([.vector(scene(256, width: width, height: height), into: source)])
        return Surface(ring: try FrameRing(device: renderer.device), source: source, destination: try imaging.makeTexture(width: width, height: height))
    }
}

private func target(width: Int, height: Int) throws(MetalBenchmarkError) -> (renderer: Renderer, texture: any MTLTexture) {
    try MetalBenchmarkError.catching(as: MetalBenchmarkError.Reason.rendering) { () throws(RenderingError) in
        let renderer = try Renderer.shared
        return (renderer, try renderer.imageContext().makeTexture(width: width, height: height))
    }
}

// --- [WORKLOADS]

private func encoded(_ effect: some ComputeEffect, on surface: Surface) async throws(MetalBenchmarkError) -> GPUCommitMetrics {
    try await MetalBenchmarkError.catching(as: MetalBenchmarkError.Reason.rendering) { () async throws(RenderingError) in
        let submission = try await surface.ring.submit { graph throws(RenderingError) in
            try effect.encode(source: surface.source, destination: surface.destination, context: .idle, budget: .full, into: &graph)
        }
        return try await surface.ring.awaitCompletion(submission)
    }
}

private func rasterized(_ scene: VectorSceneData, by renderer: Renderer, into texture: any MTLTexture) async throws(MetalBenchmarkError) -> GPUCommitMetrics {
    try await MetalBenchmarkError.catching(as: MetalBenchmarkError.Reason.rendering) { () async throws(RenderingError) in try await renderer.run([.vector(scene, into: texture)]) }
}

private func record(_ metrics: GPUCommitMetrics, in benchmark: Benchmark) {
    benchmark.stopMeasurement()
    let (start, end) = (metrics.gpuStartTime, metrics.gpuEndTime)
    switch Int(exactly: ((end - start) * 1e9).rounded()) {
    case let elapsed? where start > 0 && elapsed > 0: benchmark.measurement(gpuTime, elapsed)
    default: benchmark.error("Metal command produced no valid GPU timestamp interval")
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    let measurement = Measurement.current
    Benchmark.defaultConfiguration = measurement.configuration()
    let effects: [(label: String, effect: any ComputeEffect)] = [
        ("clearGlass", GlassEffect.clearGlass()), ("liquidLens", GlassEffect.liquidLens()), ("dualKawase", BlurEffect.dualKawase()), ("gaussian", BlurEffect.gaussian())
    ]
    resolutions.forEach { width, height in
        let resolution = "\(width)x\(height)"
        effects.forEach { label, effect in
            Benchmark("ComputeEffect.encode", configuration: measurement.configuration(tags: ["effect": label, "resolution": resolution], timing: [gpuTime])) { benchmark, surface in
                record(try await encoded(effect, on: surface), in: benchmark)
            } setup: {
                try await surface(width: width, height: height)
            }
        }
        [64, 1_024].forEach { count in
            let tags = ["paths": "\(count)", "resolution": resolution]
            Benchmark("VectorGeometry.buildScene", configuration: .init(tags: tags)) { _, input in
                blackHole(VectorGeometry.buildScene(paths: input, viewportWidth: UInt32(width), viewportHeight: UInt32(height)))
            } setup: {
                paths(count, width: width, height: height)
            }
            Benchmark("Pass.vector", configuration: measurement.configuration(tags: tags, timing: [gpuTime])) { benchmark, fixture in
                record(try await rasterized(fixture.scene, by: fixture.target.renderer, into: fixture.target.texture), in: benchmark)
            } setup: {
                (scene: scene(count, width: width, height: height), target: try target(width: width, height: height))
            }
        }
    }
}
