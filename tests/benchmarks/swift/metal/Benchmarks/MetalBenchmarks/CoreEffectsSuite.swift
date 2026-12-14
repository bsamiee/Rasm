internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import VectorLayout
internal import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let effects: [(label: String, effect: any ComputeEffect)] = [
    ("clearGlass.frost6", GlassEffect.clearGlass(frost: 6, material: .flint)), ("liquidLens", GlassEffect.liquidLens(thickness: 28, material: .crown)),
    ("flutedGlass", FlutedGlassEffect(pitch: 14, depth: 8, blur: 2)), ("waterCaustics", LiquidDynamicsEffect.waterCaustics()),
    ("dualKawase.24", BlurEffect.dualKawase(radius: 24, applyKarisFilter: true, passes: 4)), ("gaussian.4", BlurEffect.gaussian(radius: 4)), ("gaussian.16", BlurEffect.gaussian(radius: 16)),
    ("variableMask.24", BlurEffect.variableMask(maxRadius: 24)), ("variableRadius.18", BlurEffect.variableRadius(maxRadius: 18)), ("backdrop.28", BlurEffect.backdrop(radius: 28)),
    ("directional.zoom", BlurEffect.directional(mode: .zoom, strength: 20)), ("spectralRainbow", BlurEffect.spectralRainbow(spread: 12)), ("jpeg", MediaEffect.jpegDegrade()),
    ("layerStyles", LightingEffect.layerStylesSDF())
]

private let learnedToneWeights: [Float] = (0..<110).map { index in 0.08 * sin(Float(index) * 0.37) + 0.02 }

// --- [MODELS] --------------------------------------------------------------------------

private struct LumaFixture: Sendable {
    let sensor: SurfaceLumaSensor
    let textures: [any MTLTexture]
    let sampling: SurfaceLumaSensor.Sampling
}

private struct PrepareSourceFixture: Sendable {
    let ring: FrameRing
    let textures: [any MTLTexture]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum CoreEffectsSuite {
    internal static func register() {
        let measurement = Measurement.current

        BenchScales.legacyResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"
            [64, 1_024].forEach { count in
                let tags = ["paths": "\(count)", "resolution": resolution]
                Benchmark("VectorGeometry.buildScene", configuration: measurement.configuration(tags: tags)) { _, input in
                    blackHole(VectorGeometry.buildScene(paths: input, viewportWidth: UInt32(width), viewportHeight: UInt32(height)))
                } setup: {
                    vectorPaths(count, width: width, height: height)
                }

                registerMetalWorkload("Pass.vector", tags: tags) { () async throws(RenderingError) in
                    let device = try Renderer.shared.device
                    let sceneA = vectorScene(count, width: width, height: height, phase: 0)
                    let sceneB = vectorScene(count, width: width, height: height, phase: 0.25)
                    let output = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite, .renderTarget])
                    return WorkloadDescriptor(label: "Pass.vector", outputTexture: output, trackedAllocations: [output]) { frame, graph throws(RenderingError) in
                        try graph.encode(.vector(frame == 0 ? sceneA : sceneB, into: output))
                    }
                }
            }
        }

        effects.forEach { label, effect in registerEffect(label) { _ in effect } }

        BenchScales.singleHD.forEach { width, height in
            let resolution = "\(width)x\(height)"
            Benchmark("BlurEffect.prepareSource", configuration: measurement.configuration(tags: ["resolution": resolution])) { (benchmark: Benchmark, fixture: PrepareSourceFixture) in
                blackHole(
                    try await BlurEffect.prepareSource(
                        fixture.textures[benchmark.currentIteration % 2], colorSpace: .extendedLinearDisplayP3, revision: UInt64(benchmark.currentIteration + 1), using: fixture.ring))
            } setup: { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                let ring = try FrameRing(device: device, depth: .triple, label: "MetalBench.BlurPrepare")
                let texA = try naturalTexture(device: device, width: width, height: height, frame: 0)
                let texB = try naturalTexture(device: device, width: width, height: height, frame: 1)
                return PrepareSourceFixture(ring: ring, textures: [texA, texB])
            }

            [("exact", SurfaceLumaSensor.Sampling.exact), ("bounded", SurfaceLumaSensor.Sampling.bounded)].forEach { mode, sampling in
                Benchmark("SurfaceLumaSensor.measureLuminance", configuration: measurement.configuration(tags: ["sampling": mode, "resolution": resolution])) {
                    (benchmark: Benchmark, fixture: LumaFixture) in
                    let luma = try await fixture.sensor.measureLuminance(of: fixture.textures[benchmark.currentIteration % 2], sampling: fixture.sampling)
                    benchmark.stopMeasurement()
                    switch luma {
                    case let value? where value.isFinite: ()
                    default: benchmark.error("SurfaceLumaSensor returned no finite luminance")
                    }
                } setup: { () async throws(RenderingError) in
                    let device = try Renderer.shared.device
                    let sensor = try SurfaceLumaSensor(device: device)
                    let texA = try naturalTexture(device: device, width: width, height: height, frame: 0)
                    let texB = try naturalTexture(device: device, width: width, height: height, frame: 1)
                    return LumaFixture(sensor: sensor, textures: [texA, texB], sampling: sampling)
                }
            }

            registerMetalWorkload("PlatformImagePass.learnedTone", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let session = ComputeEffectSession(device: surfaces.device)
                let thumbnails = try [UInt32(0), 1].map { frame throws(RenderingError) in try naturalTexture(device: surfaces.device, width: 64, height: 64, frame: frame) }
                return WorkloadDescriptor(label: "LearnedTone", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + thumbnails) { frame, graph throws(RenderingError) in
                    try PlatformImagePass.learnedTone(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, thumbnail: thumbnails[frame], destination: surfaces.output, weights: learnedToneWeights, session: session,
                        into: &graph)
                }
            }
        }

        [(1_024, 8), (4_096, 8), (4_096, 16)].forEach { count, cellSize in
            registerMetalWorkload("LiquidParticles.encode", tags: ["particles": "\(count)", "cellSize": "\(cellSize)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let containerA = try signedDistanceMaskTexture(device: surfaces.device, width: 1_920, height: 1_080, frame: 0)
                let containerB = try signedDistanceMaskTexture(device: surfaces.device, width: 1_920, height: 1_080, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let liquid = LiquidParticles(count: count, spawnPixels: SIMD4(400, 200, 800, 400), cellSize: cellSize, seed: 7)
                return WorkloadDescriptor(label: "LiquidParticles", outputTexture: surfaces.output, evolves: true, trackedAllocations: surfaces.allocations + [containerA, containerB]) {
                    frame, graph throws(RenderingError) in
                    try liquid.encode(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, container: frame == 0 ? containerA : containerB, destination: surfaces.output, deltaTime: 1 / 60,
                        tint: SIMD4(0.25, 0.72, 0.95, 0.85), refraction: 12, session: session, into: &graph)
                }
            }
        }
    }
}
