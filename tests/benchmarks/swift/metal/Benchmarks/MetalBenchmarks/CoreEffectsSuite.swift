internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Effects
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import VectorLayout
internal import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let blurs: [(name: String, blur: BlurEffect)] = [
    ("gaussian", .gaussian(radius: 4)), ("gaussian", .gaussian(radius: 16)), ("dualKawase", .dualKawase(radius: 24, passes: 2)), ("dualKawase", .dualKawase(radius: 24, passes: 4)),
    ("progressive", .progressive(radius: Varying(24, follows: .linear(start: .top, end: .bottom)))), ("backdrop", .backdrop(radius: 28)), ("directional", .directional(strength: 20)),
    ("spectralRainbow", .spectralRainbow(spread: 12))
]

private let glasses: KeyValuePairs<String, GlassEffect> = [
    "clearGlass": .clearGlass(frost: 0, material: .flint), "clearGlass": .clearGlass(frost: 12, material: .flint), "liquidLens": .liquidLens(thickness: 28, material: .crown),
    "enclosureBevel": .enclosureBevel(), "reliefSurface": .reliefSurface()
]

private let ribProfiles: KeyValuePairs<String, RibProfile> = ["rounded": .rounded, "reeded": .reeded, "block": .block]

private let liquids: KeyValuePairs<String, LiquidDynamicsEffect> = [
    "organicLiquidGlass": .organicLiquidGlass(), "orbitingDrops": .orbitingDrops(), "droplets": .droplets(), "volumetricJelly": .volumetricJelly(), "waterCaustics": .waterCaustics()
]

private let lights: KeyValuePairs<String, LightingEffect> = [
    "bloom": .bloom(), "halation": .halation(), "lensFlare": .lensFlare(), "godRays": .godRays(), "rimLight": .rimLight(), "layerStylesSDF": .layerStylesSDF(), "backlitIconTile": .backlitIconTile(),
    "ambientWash": .ambientWash(), "radianceCascades": .radianceCascades(), "indirectLighting": .indirectLighting()
]

private let opticsCatalog: KeyValuePairs<String, OpticsEffect> = [
    "bokehDoF": .bokehDoF(), "velocityMotionBlur": .velocityMotionBlur(), "anisotropicKuwahara": .anisotropicKuwahara(), "adaptiveSharpen": .adaptiveSharpen(), "bilateral": .bilateral(),
    "diffractionPSF": .diffractionPSF()
]

private let fringes: KeyValuePairs<String, OpticsEffect.ChromaticMode> = ["radial": .radial, "directional": .directional]

private let gradeCatalog: KeyValuePairs<String, ColorGradeEffect> = [
    "exposure": .exposure(stops: 0.5), "channelMixer": .channelMixer(red: SIMD3(0.9, 0.1, 0), green: SIMD3(0.05, 0.9, 0.05), blue: SIMD3(0, 0.15, 0.85)), "wideGamut": .wideGamut(),
    "cdlGrade": .cdlGrade(slope: SIMD3(1.1, 1, 0.9)), "colorMixer": .colorMixer(), "parametricCurves": .parametricCurves(shadowLift: 0.05, midtoneGamma: 1.1),
    "rgbCurves": .rgbCurves(master: [SIMD3(0, 0, 1), SIMD3(0.5, 0.58, 1.1), SIMD3(1, 1, 1)]), "clarity": .clarity(), "blend": .blend(color: .orange), "falseColorThermal": .falseColorThermal(),
    "chromaKey": .chromaKey(keyColor: .green), "vignette": .vignette()
]

private let toneMaps: KeyValuePairs<String, ColorGradeEffect.ToneCurve> = ["aces": .aces, "pbrNeutral": .pbrNeutral, "reinhard": .reinhard(), "filmic": .filmic(), "bt2390": .bt2390()]

private let thresholds: KeyValuePairs<String, ColorGradeEffect.ThresholdMode> = ["threshold": .threshold, "edgeContour": .edgeContour]

private let lutSize = 17

private let foils: KeyValuePairs<String, FoilPattern> = [
    "rainbow": .rainbow, "etched": .etched, "liquid": .liquid, "crackedIce": .crackedIce, "cosmos": .cosmos, "galaxy": .galaxy, "sunburst": .sunburst
]

private let finishCatalog: KeyValuePairs<[String: String], SurfaceFinishEffect> = [
    ["variant": "glitter"]: .glitter(), ["variant": "metallicCoat", "preset": "brushedAluminum"]: .metallicCoat(preset: .brushedAluminum), ["variant": "specularSweep"]: .specularSweep(),
    ["variant": "pointGlare"]: .pointGlare(radius: 120)
]

private let learnedToneWeights: [Float] = (0..<110).map { index in 0.08 * sin(Float(index) * 0.37) + 0.02 }

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

private func blurScale(_ blur: BlurEffect) -> String {
    switch blur {
    case .dualKawase(_, _, let passes, _): "p\(passes)"
    case .gaussian(let radius, _, _, _), .backdrop(let radius, _, _, _, _, _): "r\(Int(radius))"
    case .progressive(let radius, _): "r\(Int(radius.value))"
    case .directional(_, let strength, _, _, _, _): "s\(Int(strength))"
    case .spectralRainbow(let spread, _, _): "s\(Int(spread))"
    }
}

private func glassWork(_ glass: GlassEffect) -> [String: String] {
    switch glass {
    case .clearGlass(_, _, _, _, _, _, _, _, _, let frost, _, _, _, _, _, _, _): ["frost": "\(Int(frost))"]
    case .liquidLens, .enclosureBevel, .reliefSurface: [:]
    }
}

private func warmCube() throws(RenderingError) -> ColorCube {
    let step = 1 / Float(lutSize - 1)
    return try ColorCube(
        size: lutSize,
        samples: (0..<(lutSize * lutSize * lutSize)).map { index in
            let lattice = SIMD3(Float(index % lutSize), Float((index / lutSize) % lutSize), Float(index / (lutSize * lutSize))) * step
            return simd_clamp(lattice * SIMD3(1.08, 1, 0.9) + SIMD3(0.02, 0, -0.02), SIMD3(repeating: 0), SIMD3(repeating: 1))
        })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum CoreEffectsSuite {
    internal static func register() {
        let measurement = Measurement.current

        [8, 64, 1_024].forEach { count in
            Benchmark("VectorGeometry.buildScene", configuration: measurement.configuration(tags: ["paths": "\(count)"])) { (benchmark: Benchmark, input: [VectorPath]) in
                let scene = VectorGeometry.buildScene(paths: input, viewportWidth: 1_920, viewportHeight: 1_080)
                benchmark.stopMeasurement()
                try requireWorkload(scene.primitives.count == count && !scene.molecules.isEmpty, or: .pixelsInvalid("VectorGeometry.buildScene"))
            } setup: {
                vectorPaths(count, width: 1_920, height: 1_080)
            }
        }

        blurs.forEach { name, blur in registerEffect("BlurEffect.encode", tags: ["algorithm": name, "scale": blurScale(blur)]) { _ in blur } }

        glasses.forEach { name, glass in registerEffect("GlassEffect.encode", tags: glassWork(glass).merging(["variant": name]) { _, newest in newest }) { _ in glass } }

        ribProfiles.forEach { name, profile in registerEffect("FlutedGlassEffect.encode", tags: ["profile": name]) { _ in FlutedGlassEffect(profile: profile) } }

        liquids.forEach { name, liquid in registerEffect("LiquidDynamicsEffect.encode", tags: ["variant": name]) { _ in liquid } }

        lights.forEach { name, light in registerEffect("LightingEffect.encode", tags: ["variant": name]) { _ in light } }

        opticsCatalog.forEach { name, optics in registerEffect("OpticsEffect.encode", tags: ["variant": name]) { _ in optics } }

        fringes.forEach { name, mode in registerEffect("OpticsEffect.encode", tags: ["variant": "chromaticFringe", "mode": name]) { _ in OpticsEffect.chromaticFringe(mode: mode) } }

        gradeCatalog.forEach { name, grade in registerEffect("ColorGradeEffect.encode", tags: ["variant": name]) { _ in grade } }

        toneMaps.forEach { name, curve in registerEffect("ColorGradeEffect.encode", tags: ["variant": "toneMap", "curve": name]) { _ in ColorGradeEffect.toneMap(curve: curve) } }

        thresholds.forEach { name, mode in registerEffect("ColorGradeEffect.encode", tags: ["variant": "threshold", "mode": name]) { _ in ColorGradeEffect.threshold(mode: mode) } }

        registerEffect("ColorGradeEffect.encode", tags: ["variant": "colorLUT", "lattice": "\(lutSize)"]) { _ throws(RenderingError) in try ColorGradeEffect.colorLUT(warmCube()) }

        foils.forEach { name, pattern in registerEffect("SurfaceFinishEffect.encode", tags: ["variant": "foil", "pattern": name]) { _ in SurfaceFinishEffect.foil(variant: pattern) } }

        finishCatalog.forEach { tags, finish in registerEffect("SurfaceFinishEffect.encode", tags: tags) { _ in finish } }

        Resolution.sweep.forEach { resolution in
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
        }

        LiquidRow.all.forEach { row in
            Resolution.hdOnly.forEach { resolution in
                registerMetalWorkload("LiquidParticles.encode", tags: ["particles": "\(row.particles)", "cellSize": "\(row.cellSize)", "resolution": resolution.label]) {
                    () async throws(RenderingError) in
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
}
