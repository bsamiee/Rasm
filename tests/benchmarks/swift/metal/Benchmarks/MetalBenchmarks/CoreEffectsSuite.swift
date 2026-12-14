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

private let legacyComputeEffects: [(label: String, function: String, effect: any ComputeEffect)] = [
    ("clearGlass", "clear_glass_effect", GlassEffect.clearGlass()), ("liquidLens", "liquid_lens_effect", GlassEffect.liquidLens()), ("dualKawase", "blur_surface_karis", BlurEffect.dualKawase()),
    ("gaussian", "blur_surface_gaussian", BlurEffect.gaussian())
]

private struct GlassRow: Sendable {
    let label: String
    let scaleTag: String
    let function: String
    let effect: GlassEffect
}

private let glassRows: [GlassRow] = [
    GlassRow(label: "clearGlass", scaleTag: "frost0", function: "clear_glass_effect", effect: .clearGlass(frost: 0)),
    GlassRow(label: "clearGlass", scaleTag: "frost6", function: "clear_glass_effect", effect: .clearGlass(frost: 6, material: .flint)),
    GlassRow(label: "liquidLens", scaleTag: "t28", function: "liquid_lens_effect", effect: .liquidLens(thickness: 28, material: .crown))
]

private struct BlurRow: Sendable {
    let label: String
    let scaleTag: String
    let function: String
    let effect: BlurEffect
    let useRasterField: Bool
}

private let blurRows: [BlurRow] = [
    BlurRow(label: "dualKawase", scaleTag: "r8p2", function: "blur_surface_karis", effect: .dualKawase(radius: 8, applyKarisFilter: true, passes: 2), useRasterField: false),
    BlurRow(label: "dualKawase", scaleTag: "r24p4", function: "blur_surface_downsample", effect: .dualKawase(radius: 24, applyKarisFilter: true, passes: 4), useRasterField: false),
    BlurRow(label: "gaussianBoth", scaleTag: "r4", function: "blur_surface_gaussian", effect: .gaussian(radius: 4, axis: .both), useRasterField: false),
    BlurRow(label: "gaussianBoth", scaleTag: "r16", function: "blur_surface_gaussian", effect: .gaussian(radius: 16, axis: .both), useRasterField: false),
    BlurRow(label: "gaussianHorizontal", scaleTag: "r12", function: "blur_surface_gaussian", effect: .gaussian(radius: 12, axis: .horizontal), useRasterField: false),
    BlurRow(label: "variableMask", scaleTag: "r8", function: "blur_surface_squircle", effect: .variableMask(maxRadius: 8), useRasterField: false),
    BlurRow(label: "variableMask", scaleTag: "r24", function: "blur_surface_squircle", effect: .variableMask(maxRadius: 24), useRasterField: false),
    BlurRow(label: "variableRadius", scaleTag: "analytic", function: "blur_surface_field", effect: .variableRadius(maxRadius: 18), useRasterField: false),
    BlurRow(label: "variableRadius", scaleTag: "raster", function: "blur_surface_field", effect: .variableRadius(maxRadius: 18), useRasterField: true),
    BlurRow(label: "backdrop", scaleTag: "r12", function: "blur_surface_backdrop", effect: .backdrop(radius: 12), useRasterField: false),
    BlurRow(label: "backdrop", scaleTag: "r28", function: "blur_surface_backdrop", effect: .backdrop(radius: 28), useRasterField: false),
    BlurRow(label: "directional", scaleTag: "zoom", function: "blur_surface_directional", effect: .directional(mode: .zoom, strength: 20), useRasterField: false),
    BlurRow(label: "directional", scaleTag: "spin", function: "blur_surface_directional", effect: .directional(mode: .spin, strength: 20), useRasterField: false),
    BlurRow(label: "spectralRainbow", scaleTag: "s12", function: "blur_surface_spectral", effect: .spectralRainbow(spread: 12), useRasterField: false),
    BlurRow(label: "copyBypass", scaleTag: "r0", function: "blur_surface_copy", effect: .gaussian(radius: 0.1), useRasterField: false)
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
    let width: Int
    let height: Int
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum CoreEffectsSuite {
    internal static func register() {
        let measurement = Measurement.current

        BenchScales.legacyResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"
            legacyComputeEffects.forEach { label, function, effect in
                registerMetalWorkload("ComputeEffect.encode", tags: ["effect": label, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let session = ComputeEffectSession(device: surfaces.device)
                    return WorkloadDescriptor(
                        label: "ComputeEffect.\(label)", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: function,
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in
                        let src = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                        let ctx = EffectContext(time: Double(frame) * 0.5)
                        _ = session
                        try effect.encode(source: src, destination: surfaces.output, context: ctx, budget: .full, into: &graph)
                    }
                }
            }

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
                    return WorkloadDescriptor(
                        label: "Pass.vector", pixels: width * height, bytesPerFrame: width * height * 8, resourceBytes: output.allocatedSize, inspectedFunction: nil, outputTexture: output,
                        trackedAllocations: [output]
                    ) { frame, graph throws(RenderingError) in try graph.encode(.vector(frame == 0 ? sceneA : sceneB, into: output)) }
                }
            }
        }

        glassRows.forEach { row in
            BenchScales.mediumResolutions.forEach { width, height in
                let resolution = "\(width)x\(height)"
                registerMetalWorkload("GlassEffect.encode", tags: ["variant": row.label, "scale": row.scaleTag, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    return WorkloadDescriptor(
                        label: "Glass.\(row.label)", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: row.function,
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in
                        let src = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                        try row.effect.encode(source: src, destination: surfaces.output, context: EffectContext(time: Double(frame) * 0.5), budget: .full, into: &graph)
                    }
                }
            }
        }

        blurRows.forEach { row in
            BenchScales.mediumResolutions.forEach { width, height in
                let resolution = "\(width)x\(height)"
                registerMetalWorkload("BlurEffect.encode", tags: ["variant": row.label, "scale": row.scaleTag, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let session = ComputeEffectSession(device: surfaces.device)
                    let fieldTex = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 0)
                    let rasterField = row.useRasterField ? CoverageField.Raster(fieldTex, pixelExtent: CGRect(x: 0, y: 0, width: width, height: height)) : nil
                    return WorkloadDescriptor(
                        label: "Blur.\(row.label)", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes + fieldTex.allocatedSize,
                        inspectedFunction: row.function, outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [fieldTex]
                    ) { frame, graph throws(RenderingError) in
                        let src = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                        try row.effect.encode(source: src, destination: surfaces.output, session: session, budget: .full, into: &graph, context: .idle, radiusField: rasterField)
                    }
                }
            }
        }

        BenchScales.mediumResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"
            Benchmark("BlurEffect.prepareSource", configuration: measurement.configuration(tags: ["resolution": resolution], timing: [MetalMetrics.gpuNs])) {
                (benchmark: Benchmark, fixture: PrepareSourceFixture) in
                let start = ContinuousClock.now
                let prepared = try await BlurEffect.prepareSource(
                    fixture.textures[benchmark.currentIteration % 2], colorSpace: .extendedLinearDisplayP3, revision: UInt64(benchmark.currentIteration + 1), using: fixture.ring)
                let elapsed = elapsedNanoseconds(ContinuousClock.now - start)
                benchmark.stopMeasurement()
                blackHole(prepared)
                benchmark.measurement(MetalMetrics.gpuNs, max(1, elapsed))
            } setup: { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                let ring = try FrameRing(device: device, depth: .triple, label: "MetalBench.BlurPrepare")
                let texA = try naturalTexture(device: device, width: width, height: height, frame: 0)
                let texB = try naturalTexture(device: device, width: width, height: height, frame: 1)
                return PrepareSourceFixture(ring: ring, textures: [texA, texB], width: width, height: height)
            }

            [("exact", SurfaceLumaSensor.Sampling.exact), ("bounded", SurfaceLumaSensor.Sampling.bounded)].forEach { mode, sampling in
                Benchmark("SurfaceLumaSensor.measureLuminance", configuration: measurement.configuration(tags: ["sampling": mode, "resolution": resolution], timing: [MetalMetrics.gpuNs])) {
                    (benchmark: Benchmark, fixture: LumaFixture) in
                    let start = ContinuousClock.now
                    let luma = try await fixture.sensor.measureLuminance(of: fixture.textures[benchmark.currentIteration % 2], sampling: fixture.sampling)
                    let elapsed = elapsedNanoseconds(ContinuousClock.now - start)
                    benchmark.stopMeasurement()
                    switch luma {
                    case let value? where value.isFinite: benchmark.measurement(MetalMetrics.gpuNs, max(1, elapsed))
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

            [(SIMD3<UInt32>(8, 8, 4), "8x8x4"), (SIMD3<UInt32>(16, 16, 8), "16x16x8")].forEach { grid, gridTag in
                registerMetalWorkload("PlatformImagePass.learnedTone", tags: ["grid": gridTag, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let thumbA = try naturalTexture(device: surfaces.device, width: 64, height: 64, frame: 0)
                    let thumbB = try naturalTexture(device: surfaces.device, width: 64, height: 64, frame: 1)
                    return WorkloadDescriptor(
                        label: "LearnedTone", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes + thumbA.allocatedSize + thumbB.allocatedSize,
                        inspectedFunction: "learned_tone", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [thumbA, thumbB]
                    ) { frame, graph throws(RenderingError) in
                        try PlatformImagePass.learnedTone(
                            source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, thumbnail: frame == 0 ? thumbA : thumbB, destination: surfaces.output, weights: learnedToneWeights,
                            into: &graph, grid: grid)
                    }
                }
            }

            registerMetalWorkload("SelectionAnts.encode", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let distA = try signedDistanceMaskTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let distB = try signedDistanceMaskTexture(device: surfaces.device, width: width, height: height, frame: 1)
                let ants = SelectionAnts()
                return WorkloadDescriptor(
                    label: "SelectionAnts", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes + distA.allocatedSize + distB.allocatedSize,
                    inspectedFunction: "interface_selection_ants_kernel", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [distA, distB]
                ) { frame, graph throws(RenderingError) in
                    try ants.encode(distance: frame == 0 ? distA : distB, into: surfaces.output, graph: &graph, over: frame == 0 ? surfaces.naturalA : surfaces.naturalB, phase: CGFloat(frame) * 3)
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
                return WorkloadDescriptor(
                    label: "LiquidParticles", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes + containerA.allocatedSize + containerB.allocatedSize,
                    inspectedFunction: "liquid_particles_surface", outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations + [containerA, containerB]
                ) { frame, graph throws(RenderingError) in
                    try liquid.encode(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, container: frame == 0 ? containerA : containerB, destination: surfaces.output, deltaTime: 1 / 60,
                        tint: SIMD4(0.25, 0.72, 0.95, 0.85), refraction: 12, session: session, into: &graph)
                }
            }
        }
    }
}
