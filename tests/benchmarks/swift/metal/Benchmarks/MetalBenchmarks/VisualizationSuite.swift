internal import CoreGraphics
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import VectorLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let atlasGlyphs = 32

private let spectrogramBins = 512

private let terrainLights = [
    RasterVisualization.TerrainLight(toward: SIMD3(0.6, 0.5, 0.9), weight: 0.6), RasterVisualization.TerrainLight(toward: SIMD3(-0.5, 0.4, 0.8), weight: 0.25),
    RasterVisualization.TerrainLight(toward: SIMD3(0.1, -0.7, 0.7), weight: 0.15)
]

private func sampleGlyphOutlines(_ count: Int) -> [GlyphOutline] {
    (0..<count).map { index in
        let angle = Float(index) * 0.4
        let center = SIMD2<Float>(0.5, 0.5)
        let radius: Float = 0.34
        let first = center + radius * SIMD2(cos(angle), sin(angle))
        let second = center + radius * SIMD2(cos(angle + 2.094), sin(angle + 2.094))
        let third = center + radius * SIMD2(cos(angle + 4.188), sin(angle + 4.188))
        let contour: [VectorSegment] = [
            .quadratic(first, (first + second) * 0.5 + SIMD2(0.08, -0.06), second), .quadratic(second, (second + third) * 0.5 + SIMD2(-0.06, 0.08), third),
            .quadratic(third, (third + first) * 0.5 + SIMD2(0.05, 0.05), first)
        ]
        return GlyphOutline(contours: [contour])
    }
}

private func sampleTreemapNodes(_ leaves: Int) -> [ChartVisualization.TreemapNode] {
    let side = max(1, Int(Double(leaves).squareRoot().rounded(.up)))
    let step = 1 / Float(side)
    let children = (0..<leaves).map { index -> ChartVisualization.TreemapNode in
        let col = Float(index % side)
        let row = Float(index / side)
        let hue = Float(index % 17) / 17
        return ChartVisualization.TreemapNode(
            normalizedRegion: PlotRegion(minimum: SIMD2(col * step, row * step), extent: SIMD2(step, step)), color: SIMD4(0.2 + 0.7 * hue, 0.4 + 0.5 * (1 - hue), 0.75 - 0.5 * hue, 1))
    }
    return [ChartVisualization.TreemapNode(normalizedRegion: PlotRegion(minimum: .zero, extent: SIMD2(1, 1)), color: SIMD4(0.15, 0.2, 0.28, 1), children: children)]
}

private func samplePlotTracks(_ count: Int, resolution: Resolution, frame: Int) -> [PathVisualization.Track] {
    let medium = DryMedium(color: SIMD4(0.18, 0.14, 0.12, 0.9), grainSize: 3, pressureCurve: 1.2, tiltResponse: 0.4, opacity: 0.9, seed: 5)
    return (0..<count).map { index in
        let baseline = Float(resolution.height) * (Float(index) + 0.5) / Float(max(1, count))
        let points = (0..<12).map { step -> PlotStroke.Point in
            let progress = Float(step) / 11
            let xCoord = Float(resolution.width) * (0.05 + 0.9 * progress)
            let yCoord = baseline + sin(progress * 9 + Float(index + frame)) * 28
            return PlotStroke.Point(SIMD2(xCoord, yCoord), radius: 2 + 2.5 * sin(progress * .pi))
        }
        let stroke = PlotStroke(points)
        let treatment: PathVisualization.Treatment =
            switch index % 3 {
            case 0: .reveal(progress: frame == 0 ? 0.65 : 0.9, color: SIMD4(0.2, 0.75, 0.95, 1))
            case 1: .pigment(medium: medium, pressureRadius: 4, tilt: SIMD2(0.2, -0.15), progress: frame == 0 ? 0.75 : 1)
            default: .link(color: SIMD4(0.95, 0.6, 0.2, 0.9), highlight: SIMD4(1, 0.95, 0.6, 1), spacing: 32, pulseLength: 10, speed: 60, time: Float(frame) * 0.4, arrow: SIMD2(6, 4))
            }
        return PathVisualization.Track(stroke, treatment: treatment)
    }
}

private func merged(in resolution: Resolution) -> InterfaceEffect {
    let extent = CGSize(width: resolution.width, height: resolution.height)
    let regions = [0.1, 0.3].map { origin in MergeRegion(SurfaceRegion(CGRect(x: origin * extent.width, y: origin * extent.height, width: 0.3 * extent.width, height: 0.3 * extent.height), radius: 12))
    }
    return .controlMerge(regions, radius: 16, fill: .blue, rim: .white, rimWidth: 1.5)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum VisualizationSuite {
    internal static func register() {
        let ramp = defaultVisualizationRamp()

        Resolution.hdOnly.forEach { resolution in
            registerMetalWorkload("ChartVisualization.line", tags: ["samples": "131072", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let valuesA = (0..<131_072).map { index in sin(Float(index) * 0.01) * 0.7 + cos(Float(index) * 0.037) * 0.3 }
                let valuesB = (0..<131_072).map { index in cos(Float(index) * 0.012) * 0.7 + sin(Float(index) * 0.041) * 0.3 }
                let seriesA = try SeriesSamples(valuesA, on: surfaces.device)
                let seriesB = try SeriesSamples(valuesB, on: surfaces.device)
                return WorkloadDescriptor(label: "Viz.line", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [seriesA.buffer, seriesB.buffer]) {
                    frame, graph throws(RenderingError) in
                    let passes = try ChartVisualization.line(frame == 0 ? seriesA : seriesB, into: surfaces.output, values: -1...1, color: SIMD4(0.2, 0.78, 1, 1), width: 2.5, fill: ramp, load: .clear)
                    try graph.encode(passes)
                }
            }

            registerMetalWorkload("ChartVisualization.waveform", tags: ["form": "envelope", "samples": "131072", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let valuesA = (0..<131_072).map { index in sin(Float(index) * 0.015) * (0.4 + 0.5 * abs(cos(Float(index) * 0.002))) }
                let valuesB = (0..<131_072).map { index in cos(Float(index) * 0.018) * (0.4 + 0.5 * abs(sin(Float(index) * 0.003))) }
                let seriesA = try SeriesSamples(valuesA, on: surfaces.device)
                let seriesB = try SeriesSamples(valuesB, on: surfaces.device)
                return WorkloadDescriptor(label: "Viz.waveform", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [seriesA.buffer, seriesB.buffer]) {
                    frame, graph throws(RenderingError) in
                    try graph.encode(
                        ChartVisualization.waveform(
                            frame == 0 ? seriesA : seriesB, into: surfaces.output, peak: 1, form: ChartVisualization.WaveformStyle.envelope, playhead: frame == 0 ? 0.35 : 0.72,
                            played: SIMD4(0.25, 0.85, 0.55, 1), remaining: SIMD4(0.45, 0.48, 0.54, 0.7), load: .clear))
                }
            }

            registerMetalWorkload("FlowTrails.advance", tags: ["particles": "32768", "resolution": resolution.label]) { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                let velocityA = try velocity2DTexture(device: device, width: 256, height: 256, frame: 0)
                let velocityB = try velocity2DTexture(device: device, width: 256, height: 256, frame: 1)
                let started = try FlowTrails.start(device: device, size: SIMD2(UInt16(resolution.width), UInt16(resolution.height)), count: 32_768, lifetime: 0.5...2.5, seed: 11)
                try await prepareOnGPU(on: device, label: "FlowTrailsSetup") { graph throws(RenderingError) in try graph.encode(started.passes, bundle: EffectLibrary.bundle) }
                let first = try started.state.advance(with: velocityA, deltaTime: 1 / 60, speed: 120, fadeHalfLife: 0.11, colorReferenceSpeed: 180, ramp: ramp, radius: 1.5)
                let second = try first.next.advance(with: velocityB, deltaTime: 1 / 60, speed: 120, fadeHalfLife: 0.11, colorReferenceSpeed: 180, ramp: ramp, radius: 1.5)
                let steps = [first, second]
                return WorkloadDescriptor(label: "Viz.flowTrails", trackedAllocations: [velocityA, velocityB, started.state.texture, first.next.texture], evolves: true) {
                    frame, graph throws(RenderingError) in
                    try graph.encode(steps[frame].passes)
                    return .texture(steps[frame].next.texture)
                }
            }

            registerMetalWorkload("GlyphAtlas.buildAndRender", tags: ["style": "ink", "glyphs": "\(atlasGlyphs)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let outlines = sampleGlyphOutlines(atlasGlyphs)
                let built = try GlyphAtlas.build(outlines, tile: SIMD2(64, 64), columns: 8, distanceRange: 6, on: surfaces.device)
                return WorkloadDescriptor(label: "Viz.glyphAtlas", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [built.atlas.texture]) {
                    frame, graph throws(RenderingError) in
                    try graph.encode([
                        built.pass,
                        built.atlas.render(glyph: frame % outlines.count, into: surfaces.output, style: GlyphFieldStyle.ink(tint: SIMD4(0.1, 0.1, 0.14, 1), spread: 1.5, strokeWidth: 2, fiberScale: 4))
                    ])
                }
            }

            registerMetalWorkload("ChartVisualization.density", tags: ["points": "131072", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let points = try (0x9100...0x9101).map { salt throws(RenderingError) in
                    var random = DeterministicLCG(seed: workloadSeed ^ UInt32(salt))
                    return try makeBuffer((0..<131_072).map { _ in SIMD2<Float>(random.nextUnit(), random.nextUnit()) }, device: surfaces.device)
                }
                let grid = ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(128, 128), cellSize: 1 / 128)
                let viewport = PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
                return WorkloadDescriptor(label: "Viz.density", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + points) { frame, graph throws(RenderingError) in
                    let passes = try ChartVisualization.density(
                        points[frame], count: 131_072, into: surfaces.output, grid: grid, viewport: viewport, ramp: ramp, referenceCount: 16, scale: .logarithmic)
                    try graph.encode(passes)
                }
            }

            registerMetalWorkload("ChartVisualization.scatter", tags: ["marks": "16384", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                var lcgA = DeterministicLCG(seed: workloadSeed ^ 0x9200)
                var lcgB = DeterministicLCG(seed: workloadSeed ^ 0x9201)
                let marksA = (0..<16_384).map { index in ChartVisualization.ScatterMark(at: SIMD2(lcgA.nextUnit(), lcgA.nextUnit()), radius: 4, category: UInt32(index % 4)) }
                let marksB = (0..<16_384).map { index in ChartVisualization.ScatterMark(at: SIMD2(lcgB.nextUnit(), lcgB.nextUnit()), radius: 4, category: UInt32(index % 4)) }
                let grid = ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
                let viewport = PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
                return WorkloadDescriptor(label: "Viz.scatter", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    let passes = try ChartVisualization.scatter(frame == 0 ? marksA : marksB, into: surfaces.output, grid: grid, viewport: viewport, palette: ramp, load: .clear)
                    try graph.encode(passes)
                }
            }

            registerMetalWorkload("ChartVisualization.treemap", tags: ["nodes": "1024", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let roots = sampleTreemapNodes(1_024)
                return WorkloadDescriptor(label: "Viz.treemap", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    let light = frame == 0 ? SIMD3<Float>(0.5, 0.6, 1) : SIMD3<Float>(-0.5, 0.4, 1)
                    try graph.encode(try ChartVisualization.treemap(roots, into: surfaces.output, height: 0.6, attenuation: 0.75, light: light, inset: 2, load: .clear))
                }
            }

            registerMetalWorkload("GlyphVisualization.draw", tags: ["glyphs": "512", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let outlines = sampleGlyphOutlines(16)
                let makeInstances: (Float) -> [GlyphVisualization.Instance] = { shift in
                    let cols = 16
                    let rows = max(1, (512 + cols - 1) / cols)
                    return (0..<512).map { index in
                        let col = Float(index % cols)
                        let row = Float(index / cols)
                        let scaleX = 1.6 / Float(cols)
                        let scaleY = 1.6 / Float(rows)
                        let offsetX = -0.85 + col * (1.7 / Float(cols)) + shift
                        let offsetY = -0.85 + row * (1.7 / Float(rows))
                        let matrix = simd_float4x4(columns: (SIMD4(scaleX, 0, 0, 0), SIMD4(0, scaleY, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(offsetX, offsetY, 0, 1)))
                        return GlyphVisualization.Instance(outlines[index % outlines.count], clipTransform: matrix, color: SIMD4(0.92, 0.94, 0.98, 1))
                    }
                }
                let instancesA = makeInstances(0)
                let instancesB = makeInstances(0.04)
                return WorkloadDescriptor(label: "Viz.glyphCurves", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try graph.encode(try GlyphVisualization.draw(frame == 0 ? instancesA : instancesB, into: surfaces.output, bands: 16, antialiasing: .eight, load: .clear))
                }
            }

            registerMetalWorkload("PathVisualization.draw", tags: ["tracks": "256", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let paper = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let substrate = DryMedium.Substrate(height: paper, heightRange: 0...1)
                let tracksA = samplePlotTracks(256, resolution: resolution, frame: 0)
                let tracksB = samplePlotTracks(256, resolution: resolution, frame: 1)
                return WorkloadDescriptor(label: "Viz.paths", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [paper]) { frame, graph throws(RenderingError) in
                    try graph.encode(try PathVisualization.draw(frame == 0 ? tracksA : tracksB, into: surfaces.output, substrate: substrate, load: .clear))
                }
            }
        }

        registerEffect("RadialGaugeEffect.encode", tags: ["value": "\(0.35)"]) { _ in
            RadialGaugeEffect(value: 0.35, range: 0...1, width: 0.12, ramp: [.cyan, .blue, .purple], track: .gray.opacity(0.3), tickCount: 24, tickLength: 0.05, glowRadius: 0.05, glowOpacity: 0.5)
        }

        Resolution.hdOnly.forEach { resolution in
            registerEffect("InterfaceEffect.encode", tags: ["variant": "controlMerge"], resolutions: [resolution], reading: { _ in nil }) { _ in merged(in: resolution) }

            registerMetalWorkload("SelectionAnts.encode", tags: ["distance": "signed", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let distanceA = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let distanceB = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                let ants = SelectionAnts()
                return WorkloadDescriptor(label: "Viz.selectionAnts", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [distanceA, distanceB]) {
                    frame, graph throws(RenderingError) in
                    try ants.encode(
                        distance: frame == 0 ? distanceA : distanceB, into: surfaces.output, graph: &graph, encoding: SelectionAnts.Distance.signed,
                        over: frame == 0 ? surfaces.naturalA : surfaces.naturalB)
                }
            }

            registerMetalWorkload("GlyphVisualization.dryMedia", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let paper = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let medium = DryMedium(color: SIMD4(0.16, 0.14, 0.12, 0.92), grainSize: 3, pressureCurve: 1.15, tiltResponse: 0.35, opacity: 0.9, seed: 3)
                let substrate = DryMedium.Substrate(height: paper, heightRange: 0...1)
                return WorkloadDescriptor(label: "Viz.dryMedia", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [paper]) { frame, graph throws(RenderingError) in
                    try graph.encode(GlyphVisualization.dryMedia(frame == 0 ? surfaces.naturalA : surfaces.naturalB, into: surfaces.output, medium: medium, substrate: substrate))
                }
            }

            registerMetalWorkload("RasterVisualization.compare", tags: ["mode": "perceptual", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let candidate = try naturalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 2)
                return WorkloadDescriptor(label: "Viz.compare", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [candidate]) { frame, graph throws(RenderingError) in
                    try graph.encode(
                        RasterVisualization.compare(
                            surfaces.naturalA, with: frame == 0 ? surfaces.naturalB : candidate, into: surfaces.output,
                            mode: RasterVisualization.Comparison.perceptual(tolerance: 0.02, gain: 2, alignmentRadius: 2), ramp: ramp))
                }
            }

            registerMetalWorkload("RasterVisualization.heatCells", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let fieldA = try scalarR16Texture(device: surfaces.device, width: 128, height: 128, frame: 0)
                let fieldB = try scalarR16Texture(device: surfaces.device, width: 128, height: 128, frame: 1)
                return WorkloadDescriptor(label: "Viz.heatCells", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [fieldA, fieldB]) { frame, graph throws(RenderingError) in
                    try graph.encode(RasterVisualization.heatCells(frame == 0 ? fieldA : fieldB, into: surfaces.output, domain: 0...1, ramp: ramp, gap: 1, cornerRadius: 2, smoothing: 0.3, levels: 8))
                }
            }

            registerMetalWorkload("RasterVisualization.hillshade", tags: ["lights": "\(terrainLights.count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let terrainA = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let terrainB = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                return WorkloadDescriptor(label: "Viz.hillshade", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [terrainA, terrainB]) {
                    frame, graph throws(RenderingError) in
                    try graph.encode(
                        RasterVisualization.hillshade(frame == 0 ? terrainA : terrainB, into: surfaces.output, cellSize: SIMD2(1, 1), exaggeration: 2.5, lights: terrainLights, ramp: ramp))
                }
            }

            registerMetalWorkload("SpectrogramRing.appendAndResolve", tags: ["bins": "\(spectrogramBins)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let ring = try SpectrogramRing(device: surfaces.device, timeColumns: 256, frequencyBins: spectrogramBins)
                let columnA = try makeBuffer((0..<spectrogramBins).map { index in -60 + 55 * abs(sin(Float(index) * 0.05)) }, device: surfaces.device)
                let columnB = try makeBuffer((0..<spectrogramBins).map { index in -60 + 55 * abs(cos(Float(index) * 0.07)) }, device: surfaces.device)
                return WorkloadDescriptor(label: "Viz.spectrogram", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [ring.texture, columnA, columnB]) {
                    frame, graph throws(RenderingError) in
                    let appended = try ring.appending(frame == 0 ? columnA : columnB, encoding: .decibels)
                    try graph.encode([appended.pass, appended.next.resolve(into: surfaces.output, decibels: -80...0, frequencies: .logarithmic(1...Float(spectrogramBins)), ramp: ramp)])
                }
            }

            registerMetalWorkload("RasterVisualization.lineConvolution", tags: ["steps": "32", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let vectorsA = try velocity2DTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let vectorsB = try velocity2DTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                return WorkloadDescriptor(label: "Viz.lic", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [vectorsA, vectorsB]) { frame, graph throws(RenderingError) in
                    try graph.encode(
                        try RasterVisualization.lineConvolution(
                            frame == 0 ? vectorsA : vectorsB, into: surfaces.output, direction: .vectors, ramp: ramp, magnitude: 0...1, length: 18, noiseScale: 4, steps: UInt8(32),
                            phase: Float(frame) * 0.2))
                }
            }
        }
    }
}
