internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Effects
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import VectorLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private struct LumaProbe: Sendable {
    let sensor: SurfaceLumaSensor
    let textures: [any MTLTexture]
    let sampling: SurfaceLumaSensor.Sampling
}

private struct PrepareProbe: Sendable {
    let ring: FrameRing
    let textures: [any MTLTexture]
}

private let effects: KeyValuePairs<String, [(variant: String, effect: any ComputeEffect)]> = [
    "BlurEffect.encode": [("gaussian-r4", BlurEffect.gaussian(radius: 4)), ("gaussian-r16", BlurEffect.gaussian(radius: 16)), ("dualKawase-p4", BlurEffect.dualKawase(radius: 24, passes: 4))],
    "GlassEffect.encode": [
        ("frost-0", GlassEffect.clearGlass(frost: 0, glass: LensGlass(curve: dielectric_n_sf11.index, index: 0, spread: 2.5))),
        ("frost-12", GlassEffect.clearGlass(frost: 12, glass: LensGlass(curve: dielectric_n_sf11.index, index: 0, spread: 2.5)))
    ], "FlutedGlassEffect.encode": [("rounded", FlutedGlassEffect(profile: .rounded))], "LiquidDynamicsEffect.encode": [("droplets", LiquidDynamicsEffect.droplets())],
    "LightingEffect.encode": [("halation", LightingEffect.halation()), ("layerStylesSDF", LightingEffect.layerStylesSDF()), ("radianceCascades", LightingEffect.radianceCascades())],
    "OpticsEffect.encode": [("diffractionPSF", OpticsEffect.diffractionPSF()), ("anisotropicKuwahara", OpticsEffect.anisotropicKuwahara())],
    "SurfaceFinishEffect.encode": [("glitter", SurfaceFinishEffect.glitter()), ("foil", SurfaceFinishEffect.foil(variant: .galaxy))]
]

private let lutSize = 17

private func warmCube() throws(RenderingError) -> ColorCube {
    let step = 1 / Float(lutSize - 1)
    return try ColorCube(
        size: lutSize,
        samples: (0..<(lutSize * lutSize * lutSize)).map { index in
            let lattice = SIMD3(Float(index % lutSize), Float((index / lutSize) % lutSize), Float(index / (lutSize * lutSize))) * step
            return simd_clamp(lattice * SIMD3(1.08, 1, 0.9) + SIMD3(0.02, 0, -0.02), SIMD3(repeating: 0), SIMD3(repeating: 1))
        })
}

private let learnedToneWeights: [Float] = (0..<110).map { index in 0.08 * sin(Float(index) * 0.37) + 0.02 }

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum CoreEffectsSuite {
    internal static func register() {
        let measurement = Measurement.current

        Benchmark("VectorGeometry.buildScene", configuration: measurement.configuration(tags: ["paths": "1024"])) { (benchmark: Benchmark, input: [VectorPath]) in
            let scene = VectorGeometry.buildScene(paths: input, viewportWidth: 1_920, viewportHeight: 1_080)
            benchmark.stopMeasurement()
            try requireWorkload(scene.pathIndices.count == 1_024 && !scene.curves.isEmpty, or: .pixelsInvalid("VectorGeometry.buildScene"))
        } setup: {
            vectorPaths(1_024, width: 1_920, height: 1_080)
        }

        effects.forEach { name, variants in variants.forEach { variant, effect in registerEffect(name, tags: ["variant": variant]) { _ in effect } } }

        registerEffect("ColorGradeEffect.encode", tags: ["variant": "colorLUT", "lattice": "\(lutSize)"]) { _ throws(RenderingError) in try ColorGradeEffect.colorLUT(warmCube()) }

        Resolution.hdOnly.forEach { resolution in
            registerMetalWorkload("Pass.vector", tags: ["paths": "1024", "resolution": resolution.label]) { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                let scenes = [vectorScene(1_024, resolution: resolution), vectorScene(1_024, resolution: resolution, phase: 0.25)]
                let output = try makeTexture(device: device, width: resolution.width, height: resolution.height)
                return WorkloadDescriptor(label: "Pass.vector", outputTexture: output, trackedAllocations: [output]) { frame, graph throws(RenderingError) in
                    try graph.encode(.vector(scenes[frame], into: output))
                }
            }

            Benchmark("BlurEffect.prepareSource", configuration: measurement.configuration(tags: ["resolution": resolution.label])) { (benchmark: Benchmark, probe: PrepareProbe) in
                let revision = UInt64(benchmark.currentIteration + 1)
                let prepared = try await bounded {
                    try await BlurEffect.prepareSource(probe.textures[benchmark.currentIteration % probe.textures.count], colorSpace: .extendedLinearDisplayP3, revision: revision, using: probe.ring)
                }
                benchmark.stopMeasurement()
                try requireWorkload(prepared.revision == revision, or: .pixelsInvalid("BlurEffect.prepareSource"))
            } setup: {
                let device = try Renderer.shared.device
                let sourceA = try naturalTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                let sourceB = try naturalTexture(device: device, width: resolution.width, height: resolution.height, frame: 1)
                return try PrepareProbe(ring: FrameRing(device: device, label: "MetalBench.BlurPrepare"), textures: [sourceA, sourceB])
            }

            Benchmark("SurfaceLumaSensor.measureLuminance", configuration: measurement.configuration(tags: ["sampling": "bounded", "resolution": resolution.label])) {
                (benchmark: Benchmark, probe: LumaProbe) in
                let luma = try await bounded { try await probe.sensor.measureLuminance(of: probe.textures[benchmark.currentIteration % 2], sampling: probe.sampling) }
                benchmark.stopMeasurement()
                switch luma {
                case let value? where value.isFinite && value > 0: ()
                default: throw WorkloadFailure.pixelsInvalid("SurfaceLumaSensor.measureLuminance")
                }
            } setup: {
                let device = try Renderer.shared.device
                let sensor = try SurfaceLumaSensor(device: device)
                let texA = try naturalTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                let texB = try naturalTexture(device: device, width: resolution.width, height: resolution.height, frame: 1)
                return LumaProbe(sensor: sensor, textures: [texA, texB], sampling: .bounded)
            }

            registerMetalWorkload("PlatformImagePass.learnedTone", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let session = ComputeEffectSession(device: surfaces.device)
                let thumbnailA = try naturalTexture(device: surfaces.device, width: 64, height: 64, frame: 0)
                let thumbnailB = try naturalTexture(device: surfaces.device, width: 64, height: 64, frame: 1)
                return WorkloadDescriptor(label: "LearnedTone", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [thumbnailA, thumbnailB]) {
                    frame, graph throws(RenderingError) in
                    try PlatformImagePass.learnedTone(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, thumbnail: frame == 0 ? thumbnailA : thumbnailB, destination: surfaces.output, weights: learnedToneWeights,
                        session: session, into: &graph)
                }
            }
        }

        Resolution.hdOnly.forEach { resolution in
            registerMetalWorkload("LiquidParticles.encode", tags: ["particles": "4096", "cellSize": "8", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let containerA = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let containerB = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let side = Float(min(surfaces.output.width, surfaces.output.height))
                let liquid = LiquidParticles(count: 4_096, spawn: SIMD4(400, 200, 800, 400) / side, cellSize: 8 / side, seed: 7)
                return WorkloadDescriptor(label: "LiquidParticles", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [containerA, containerB], evolves: true) {
                    frame, graph throws(RenderingError) in
                    try liquid.encode(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, container: frame == 0 ? containerA : containerB, destination: surfaces.output, deltaTime: 1 / 60,
                        tint: SIMD4(0.25, 0.72, 0.95, 0.85), refraction: 12 / side, session: session, into: &graph)
                }
            }
        }
    }
}
