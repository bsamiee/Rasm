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

private struct LiquidRow: Sendable {
    let particles: Int
    let cellSize: Int

    static let all: [Self] = [Self(particles: 1_024, cellSize: 8), Self(particles: 4_096, cellSize: 8), Self(particles: 4_096, cellSize: 16)]
}

private let blurs: [(name: String, scale: String, blur: any DrawnEffect)] = [
    ("gaussian", "r4", BlurEffect.Gaussian(radius: 4)), ("gaussian", "r16", BlurEffect.Gaussian(radius: 16)), ("dualKawase", "p2", BlurEffect.DualKawase(radius: 24, passes: 2)),
    ("dualKawase", "p4", BlurEffect.DualKawase(radius: 24, passes: 4)), ("progressive", "r24", BlurEffect.Progressive(radius: Varying(24, follows: .linear(start: .top, end: .bottom)))),
    ("backdrop", "r28", BlurEffect.Backdrop(radius: 28)), ("directional", "s20", BlurEffect.Directional(zoom: 20)), ("spectralRainbow", "s12", BlurEffect.Directional(travel: 12, zoom: 0, dispersion: 1))
]

private let flint = LensGlass(curve: dielectric_n_sf11.index, index: 0, spread: 2.5)

private let glasses: KeyValuePairs<[String: String], any DrawnEffect> = [
    ["variant": "clearGlass", "frost": "0"]: GlassEffect.Clear(refraction: .dome(glass: flint), frost: 0),
    ["variant": "clearGlass", "frost": "12"]: GlassEffect.Clear(refraction: .dome(glass: flint), frost: 12), ["variant": "liquidLens"]: GlassEffect.Lens(thickness: 28),
    ["variant": "enclosureBevel"]: GlassEffect.Bevel(), ["variant": "reliefSurface"]: GlassEffect.Relief()
]

private let ribs: KeyValuePairs<String, (crown: Float, shoulder: Float)> = ["rounded": (0, 1), "reeded": (1, 1), "block": (0, 0.28)]

private let liquids: KeyValuePairs<String, any DrawnEffect> = [
    "organicLiquidGlass": LiquidDynamicsEffect.OrganicGlass(), "orbitingDrops": LiquidDynamicsEffect.OrbitingDrops(), "droplets": LiquidDynamicsEffect.Droplets(),
    "volumetricJelly": LiquidDynamicsEffect.Jelly(), "waterCaustics": LiquidDynamicsEffect.Caustics()
]

private let lights: KeyValuePairs<String, any DrawnEffect> = [
    "bloom": LightingEffect.Bloom(), "halation": LightingEffect.Halation(), "lensFlare": LightingEffect.LensFlare(), "godRays": LightingEffect.GodRays(),
    "rimLight": LightingEffect.RimLight(), "layerStylesSDF": LightingEffect.LayerStyles(outerGlow: .init(radius: 6, opacity: 0.65), innerGlow: .init(radius: 6, opacity: 0.25)),
    "backlitIconTile": LightingEffect.BacklitIconTile(), "ambientWash": LightingEffect.AmbientWash(), "radianceCascades": LightingEffect.RadianceCascades(),
    "indirectLighting": LightingEffect.IndirectLighting()
]

private let opticsCatalog: KeyValuePairs<String, any DrawnEffect> = [
    "bokehDoF": OpticsEffect.BokehDoF(), "velocityMotionBlur": OpticsEffect.VelocityMotionBlur(), "anisotropicKuwahara": OpticsEffect.AnisotropicKuwahara(),
    "adaptiveSharpen": OpticsEffect.AdaptiveSharpen(), "bilateral": OpticsEffect.Bilateral(), "diffractionPSF": OpticsEffect.DiffractionPSF()
]

private let fringes: KeyValuePairs<String, OpticsEffect.ChromaticMode> = ["radial": .radial, "directional": .directional]

private let gradeCatalog: KeyValuePairs<String, any DrawnEffect> = [
    "exposure": ColorGradeEffect.Grade.exposure(stops: 0.5), "channelMixer": ColorGradeEffect.Grade.channelMixer(red: SIMD3(0.9, 0.1, 0), green: SIMD3(0.05, 0.9, 0.05), blue: SIMD3(0, 0.15, 0.85)),
    "wideGamut": ColorGradeEffect.WideGamut(), "cdlGrade": ColorGradeEffect.Grade.cdl(slope: SIMD3(1.1, 1, 0.9)), "colorMixer": ColorGradeEffect.Mixer(saturationShift: 0.2),
    "parametricCurves": ColorGradeEffect.ParametricCurves(shadowLift: 0.05, midtoneGamma: 1.1),
    "rgbCurves": ColorGradeEffect.RGBCurves(master: [SIMD3(0, 0, 1), SIMD3(0.5, 0.58, 1.1), SIMD3(1, 1, 1)]), "clarity": ColorGradeEffect.Clarity(), "blend": ColorGradeEffect.Blend(color: .orange),
    "falseColorThermal": ColorGradeEffect.GradientMap.thermal, "chromaKey": ColorGradeEffect.ChromaKey(keyColor: .green), "vignette": ColorGradeEffect.Vignette()
]

private let toneMaps: KeyValuePairs<String, ColorGradeEffect.ToneMap.Curve> = ["aces": .aces(), "pbrNeutral": .pbrNeutral, "reinhard": .reinhard(), "filmic": .filmic(), "bt2390": .bt2390()]

private let thresholds: KeyValuePairs<String, ColorGradeEffect.Threshold.Mode> = ["threshold": .threshold, "edgeContour": .edgeContour]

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

private let foils: KeyValuePairs<String, FoilRelief> = [
    "flat": .flat, "etched": .etched, "liquid": .liquid, "crackedIce": .crackedIce, "spiral": .spiral, "sunburst": .sunburst
]

private let finishCatalog: KeyValuePairs<[String: String], any DrawnEffect> = [
    ["variant": "glitter"]: SurfaceFinishEffect.Glitter(), ["variant": "metallicCoat", "preset": "brushedAluminum"]: SurfaceFinishEffect.MetallicCoat(.brushedAluminum),
    ["variant": "specularSweep"]: SurfaceFinishEffect.SpecularSweep(), ["variant": "pointGlare"]: SurfaceFinishEffect.PointGlare()
]

private let learnedToneWeights: [Float] = (0..<110).map { index in 0.08 * sin(Float(index) * 0.37) + 0.02 }

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum CoreEffectsSuite {
    internal static func register() {
        let resolution = Resolution.fullHD
        let measurement = Measurement.current

        [8, 64, 1_024].forEach { count in
            Benchmark("VectorGeometry.buildScene", configuration: measurement.configuration(tags: ["paths": "\(count)"])) { (benchmark: Benchmark, input: [VectorPath]) in
                let scene = VectorGeometry.buildScene(paths: input, viewportWidth: 1_920, viewportHeight: 1_080)
                benchmark.stopMeasurement()
                try requireWorkload(scene.pathIndices.count == count && !scene.curves.isEmpty, or: .pixelsInvalid("VectorGeometry.buildScene"))
            } setup: {
                vectorPaths(count, width: 1_920, height: 1_080)
            }
        }

        blurs.forEach { name, scale, blur in registerEffect("BlurEffect.encode", tags: ["algorithm": name, "scale": scale]) { _ in blur } }

        glasses.forEach { tags, glass in registerEffect("GlassEffect.encode", tags: tags) { _ in glass } }

        ribs.forEach { name, rib in registerEffect("FlutedGlassEffect.encode", tags: ["profile": name]) { _ in FlutedGlassEffect(crown: rib.crown, shoulder: rib.shoulder) } }

        liquids.forEach { name, liquid in registerEffect("LiquidDynamicsEffect.encode", tags: ["variant": name]) { _ in liquid } }

        lights.forEach { name, light in registerEffect("LightingEffect.encode", tags: ["variant": name]) { _ in light } }

        opticsCatalog.forEach { name, optics in registerEffect("OpticsEffect.encode", tags: ["variant": name]) { _ in optics } }

        fringes.forEach { name, mode in registerEffect("OpticsEffect.encode", tags: ["variant": "chromaticFringe", "mode": name]) { _ in OpticsEffect.ChromaticFringe(mode: mode) } }

        gradeCatalog.forEach { name, grade in registerEffect("ColorGradeEffect.encode", tags: ["variant": name]) { _ in grade } }

        toneMaps.forEach { name, curve in registerEffect("ColorGradeEffect.encode", tags: ["variant": "toneMap", "curve": name]) { _ in ColorGradeEffect.ToneMap(curve: curve, input: .scene(.sRGB)) } }

        thresholds.forEach { name, mode in registerEffect("ColorGradeEffect.encode", tags: ["variant": "threshold", "mode": name]) { _ in ColorGradeEffect.Threshold(mode: mode) } }

        registerEffect("ColorGradeEffect.encode", tags: ["variant": "colorLUT", "lattice": "\(lutSize)"]) { _ throws(RenderingError) in try ColorGradeEffect.Cube(cube: warmCube()) }

        foils.forEach { name, relief in registerEffect("SurfaceFinishEffect.encode", tags: ["variant": "foil", "pattern": name]) { _ in SurfaceFinishEffect.Foil(relief: relief, stars: .foilStars) } }

        finishCatalog.forEach { tags, finish in registerEffect("SurfaceFinishEffect.encode", tags: tags) { _ in finish } }

        [64, 1_024].forEach { count in
            registerMetalWorkload("Pass.vector", tags: ["paths": "\(count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                let scenes = [vectorScene(count, resolution: resolution), vectorScene(count, resolution: resolution, phase: 0.25)]
                let output = try makeTexture(device: device, width: resolution.width, height: resolution.height)
                return WorkloadDescriptor(label: "Pass.vector", outputTexture: output, trackedAllocations: [output]) { frame, graph throws(RenderingError) in
                    try graph.encode(.vector(scenes[frame], into: output))
                }
            }
        }

        Benchmark("BlurEffect.prepareSource", configuration: measurement.configuration(tags: ["resolution": resolution.label])) { (benchmark: Benchmark, probe: PrepareProbe) in
            let revision = UInt64(benchmark.currentIteration + 1)
            let prepared = try await BlurEffect.prepareSource(
                probe.textures[benchmark.currentIteration % probe.textures.count], colorSpace: .extendedLinearDisplayP3, revision: revision, using: probe.ring)
            benchmark.stopMeasurement()
            try requireWorkload(prepared.revision == revision, or: .pixelsInvalid("BlurEffect.prepareSource"))
        } setup: {
            let device = try Renderer.shared.device
            let sourceA = try naturalTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
            let sourceB = try naturalTexture(device: device, width: resolution.width, height: resolution.height, frame: 1)
            try await prepareOnGPU(on: device, label: "Layout") { graph throws(RenderingError) in try graph.optimizeForGPU([sourceA, sourceB]) }
            return try PrepareProbe(ring: FrameRing(device: device, label: "MetalBench.BlurPrepare"), textures: [sourceA, sourceB])
        }

        [("bounded", SurfaceLumaSensor.Sampling.bounded), ("exact", SurfaceLumaSensor.Sampling.exact)].forEach { mode, sampling in
            Benchmark("SurfaceLumaSensor.measureLuminance", configuration: measurement.configuration(tags: ["sampling": mode, "resolution": resolution.label])) {
                (benchmark: Benchmark, probe: LumaProbe) in
                let luma = try await probe.sensor.measureLuminance(of: probe.textures[benchmark.currentIteration % 2], sampling: probe.sampling)
                benchmark.stopMeasurement()
                switch luma {
                case let value? where value.isFinite && value > 0: ()
                default: benchmark.error("SurfaceLumaSensor returned no positive finite luminance")
                }
            } setup: {
                let device = try Renderer.shared.device
                let sensor = try SurfaceLumaSensor(device: device)
                let texA = try naturalTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
                let texB = try naturalTexture(device: device, width: resolution.width, height: resolution.height, frame: 1)
                try await prepareOnGPU(on: device, label: "Layout") { graph throws(RenderingError) in try graph.optimizeForGPU([texA, texB]) }
                return LumaProbe(sensor: sensor, textures: [texA, texB], sampling: sampling)
            }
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

        LiquidRow.all.forEach { row in
            registerMetalWorkload("LiquidParticles.encode", tags: ["particles": "\(row.particles)", "cellSize": "\(row.cellSize)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let containerA = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let containerB = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                let session = ComputeEffectSession(device: surfaces.device)
                let side = Float(min(surfaces.output.width, surfaces.output.height))
                let liquid = LiquidParticles(count: row.particles, spawn: SIMD4(400, 200, 800, 400) / side, cellSize: Float(row.cellSize) / side, seed: 7)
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
