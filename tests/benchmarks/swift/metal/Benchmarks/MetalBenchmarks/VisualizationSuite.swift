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

// --- [OPERATIONS] ----------------------------------------------------------------------

private func sampleGlyphOutlines(_ count: Int) -> [GlyphOutline] {
    (0..<count).map { index in
        let angle = Float(index) * 0.4
        let c = SIMD2<Float>(0.5, 0.5)
        let r: Float = 0.34
        let p0 = c + r * SIMD2(cos(angle), sin(angle))
        let p1 = c + r * SIMD2(cos(angle + 2.094), sin(angle + 2.094))
        let p2 = c + r * SIMD2(cos(angle + 4.188), sin(angle + 4.188))
        let contour: [VectorSegment] = [
            .quadratic(p0, (p0 + p1) * 0.5 + SIMD2(0.08, -0.06), p1), .quadratic(p1, (p1 + p2) * 0.5 + SIMD2(-0.06, 0.08), p2), .quadratic(p2, (p2 + p0) * 0.5 + SIMD2(0.05, 0.05), p0)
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

private func samplePlotTracks(_ count: Int, width: Int, height: Int, frame: Int) -> [PathVisualization.Track] {
    let medium = DryMedium(color: SIMD4(0.18, 0.14, 0.12, 0.9), grainSize: 3, pressureCurve: 1.2, tiltResponse: 0.4, opacity: 0.9, seed: 5)
    return (0..<count).map { index in
        let yBase = Float(height) * (Float(index) + 0.5) / Float(max(1, count))
        let points = (0..<12).map { step -> PlotStroke.Point in
            let t = Float(step) / 11
            let x = Float(width) * (0.05 + 0.9 * t)
            let y = yBase + sin(t * 9 + Float(index + frame)) * 28
            return PlotStroke.Point(SIMD2(x, y), radius: 2 + 2.5 * sin(t * .pi))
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

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum VisualizationSuite {
    internal static func register() {
        let ramp = defaultVisualizationRamp()

        [16_384, 131_072].forEach { sampleCount in
            registerMetalWorkload("ChartVisualization.line", tags: ["samples": "\(sampleCount)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let valsA = (0..<sampleCount).map { index in sin(Float(index) * 0.01) * 0.7 + cos(Float(index) * 0.037) * 0.3 }
                let valsB = (0..<sampleCount).map { index in cos(Float(index) * 0.012) * 0.7 + sin(Float(index) * 0.041) * 0.3 }
                let seriesA = try SeriesSamples(valsA, on: surfaces.device)
                let seriesB = try SeriesSamples(valsB, on: surfaces.device)
                return WorkloadDescriptor(
                    label: "Viz.line", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8 + sampleCount * 4,
                    resourceBytes: surfaces.resourceBytes + seriesA.buffer.allocatedSize + seriesB.buffer.allocatedSize, inspectedFunction: "chart_reduce", outputTexture: surfaces.output,
                    trackedAllocations: surfaces.allocations + [seriesA.buffer, seriesB.buffer]
                ) { frame, graph throws(RenderingError) in
                    let passes = try ChartVisualization.line(frame == 0 ? seriesA : seriesB, into: surfaces.output, values: -1...1, color: SIMD4(0.2, 0.78, 1, 1), width: 2.5, fill: ramp, load: .clear)
                    try graph.encode(passes)
                }
            }

            registerMetalWorkload("ChartVisualization.waveform", tags: ["samples": "\(sampleCount)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let valsA = (0..<sampleCount).map { index in sin(Float(index) * 0.015) * (0.4 + 0.5 * abs(cos(Float(index) * 0.002))) }
                let valsB = (0..<sampleCount).map { index in cos(Float(index) * 0.018) * (0.4 + 0.5 * abs(sin(Float(index) * 0.003))) }
                let seriesA = try SeriesSamples(valsA, on: surfaces.device)
                let seriesB = try SeriesSamples(valsB, on: surfaces.device)
                return WorkloadDescriptor(
                    label: "Viz.waveform", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8 + sampleCount * 4,
                    resourceBytes: surfaces.resourceBytes + seriesA.buffer.allocatedSize + seriesB.buffer.allocatedSize, inspectedFunction: "chart_reduce", outputTexture: surfaces.output,
                    trackedAllocations: surfaces.allocations + [seriesA.buffer, seriesB.buffer]
                ) { frame, graph throws(RenderingError) in
                    let passes = try ChartVisualization.waveform(
                        frame == 0 ? seriesA : seriesB, into: surfaces.output, peak: 1, form: .bars(width: 3, gap: 1), playhead: frame == 0 ? 0.35 : 0.72, played: SIMD4(0.25, 0.85, 0.55, 1),
                        remaining: SIMD4(0.45, 0.48, 0.54, 0.7), load: .clear)
                    try graph.encode(passes)
                }
            }
        }

        [16_384, 131_072].forEach { pointCount in
            registerMetalWorkload("ChartVisualization.density", tags: ["points": "\(pointCount)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                var lcgA = DeterministicLCG(seed: BenchScales.seedBase ^ 0x9100)
                var lcgB = DeterministicLCG(seed: BenchScales.seedBase ^ 0x9101)
                let bufA = try makeBuffer((0..<pointCount).map { _ in SIMD2<Float>(lcgA.nextUnit(), lcgA.nextUnit()) }, device: surfaces.device)
                let bufB = try makeBuffer((0..<pointCount).map { _ in SIMD2<Float>(lcgB.nextUnit(), lcgB.nextUnit()) }, device: surfaces.device)
                let grid = ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(128, 128), cellSize: 1 / 128)
                let viewport = PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
                return WorkloadDescriptor(
                    label: "Viz.density", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8 + pointCount * 8, resourceBytes: surfaces.resourceBytes + bufA.allocatedSize + bufB.allocatedSize,
                    inspectedFunction: "density_resolve", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [bufA, bufB]
                ) { frame, graph throws(RenderingError) in
                    let passes = try ChartVisualization.density(
                        frame == 0 ? bufA : bufB, count: pointCount, into: surfaces.output, grid: grid, viewport: viewport, ramp: ramp, referenceCount: 16, scale: .logarithmic)
                    try graph.encode(passes)
                }
            }
        }

        [1_024, 16_384].forEach { markCount in
            registerMetalWorkload("ChartVisualization.scatter", tags: ["marks": "\(markCount)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                var lcgA = DeterministicLCG(seed: BenchScales.seedBase ^ 0x9200)
                var lcgB = DeterministicLCG(seed: BenchScales.seedBase ^ 0x9201)
                let marksA = (0..<markCount).map { index in ChartVisualization.ScatterMark(at: SIMD2(lcgA.nextUnit(), lcgA.nextUnit()), radius: 4, category: UInt32(index % 4)) }
                let marksB = (0..<markCount).map { index in ChartVisualization.ScatterMark(at: SIMD2(lcgB.nextUnit(), lcgB.nextUnit()), radius: 4, category: UInt32(index % 4)) }
                let grid = ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
                let viewport = PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
                return WorkloadDescriptor(
                    label: "Viz.scatter", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8 + markCount * 32, resourceBytes: surfaces.resourceBytes, inspectedFunction: "density_accumulate",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    let passes = try ChartVisualization.scatter(frame == 0 ? marksA : marksB, into: surfaces.output, grid: grid, viewport: viewport, palette: ramp, load: .clear)
                    try graph.encode(passes)
                }
            }
        }

        [64, 1_024].forEach { leaves in
            registerMetalWorkload("ChartVisualization.treemap", tags: ["nodes": "\(leaves)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let roots = sampleTreemapNodes(leaves)
                return WorkloadDescriptor(
                    label: "Viz.treemap", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8, resourceBytes: surfaces.resourceBytes, inspectedFunction: nil, outputTexture: surfaces.output,
                    trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    let light = frame == 0 ? SIMD3<Float>(0.5, 0.6, 1) : SIMD3<Float>(-0.5, 0.4, 1)
                    try graph.encode(try ChartVisualization.treemap(roots, into: surfaces.output, height: 0.6, attenuation: 0.75, light: light, inset: 2, load: .clear))
                }
            }
        }

        [4_096, 32_768].forEach { count in
            registerMetalWorkload("FlowTrails.advance", tags: ["particles": "\(count)", "resolution": "1024x1024"]) { () async throws(RenderingError) in
                let renderer = try Renderer.shared
                let device = renderer.device
                let velA = try velocity2DTexture(device: device, width: 256, height: 256, frame: 0)
                let velB = try velocity2DTexture(device: device, width: 256, height: 256, frame: 1)
                let started = try FlowTrails.start(device: device, size: SIMD2(1_024, 1_024), count: count, lifetime: 0.5...2.5, seed: 11)
                _ = try await renderer.run(started.passes, bundle: EffectLibrary.bundle)
                let stepped0 = try started.state.advance(with: velA, deltaTime: 1 / 60, speed: 120, persistence: 0.9, radius: 1.5, colorReferenceStep: 3, ramp: ramp)
                let stepped1 = try stepped0.next.advance(with: velB, deltaTime: 1 / 60, speed: 120, persistence: 0.9, radius: 1.5, colorReferenceStep: 3, ramp: ramp)
                return WorkloadDescriptor(
                    label: "Viz.flowTrails", pixels: 1_024 * 1_024, bytesPerFrame: 1_024 * 1_024 * 16 + count * 32,
                    resourceBytes: started.state.texture.allocatedSize * 2 + velA.allocatedSize + velB.allocatedSize, inspectedFunction: "flow_trails_step", outputTexture: stepped0.next.texture,
                    requireDistinctFrames: false, trackedAllocations: [velA, velB, started.state.texture, stepped0.next.texture]
                ) { frame, graph throws(RenderingError) in try graph.encode(frame == 0 ? stepped0.passes : stepped1.passes) }
            }
        }

        registerMetalWorkload("GlyphAtlas.buildAndRender", tags: ["glyphs": "32", "resolution": "1920x1080"]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
            let outlines = sampleGlyphOutlines(32)
            let built = try GlyphAtlas.build(outlines, tile: SIMD2(64, 64), columns: 8, distanceRange: 6, on: surfaces.device)
            let styleA = GlyphFieldStyle.extrude(face: SIMD4(0.95, 0.92, 0.88, 1), wall: SIMD4(0.28, 0.32, 0.45, 1), displacement: SIMD2(12, 16), bevel: 2, light: SIMD2(0.6, -0.8), steps: 32)
            let styleB = GlyphFieldStyle.neon(
                core: SIMD4(1, 0.95, 0.9, 1), gas: SIMD4(1, 0.25, 0.55, 1), bloom: SIMD4(0.95, 0.15, 0.45, 0.8), wall: SIMD4(0.1, 0.1, 0.14, 1), radius: 2.5, bloomRadius: 12, wallRadius: 4,
                wallOffset: SIMD2(4, 4), power: 1.8)
            return WorkloadDescriptor(
                label: "Viz.glyphAtlas", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 12, resourceBytes: surfaces.resourceBytes + built.atlas.texture.allocatedSize,
                inspectedFunction: "glyph_shade_extrude", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [built.atlas.texture]
            ) { frame, graph throws(RenderingError) in try graph.encode([built.pass, try built.atlas.render(glyph: frame % outlines.count, into: surfaces.output, style: frame == 0 ? styleA : styleB)])
            }
        }

        [64, 512].forEach { glyphCount in
            registerMetalWorkload("GlyphVisualization.draw", tags: ["glyphs": "\(glyphCount)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let outlines = sampleGlyphOutlines(16)
                let makeInstances: (Float) -> [GlyphVisualization.Instance] = { shift in
                    let cols = 16
                    let rows = max(1, (glyphCount + cols - 1) / cols)
                    return (0..<glyphCount).map { index in
                        let col = Float(index % cols)
                        let row = Float(index / cols)
                        let sx = 1.6 / Float(cols)
                        let sy = 1.6 / Float(rows)
                        let tx = -0.85 + col * (1.7 / Float(cols)) + shift
                        let ty = -0.85 + row * (1.7 / Float(rows))
                        let mat = simd_float4x4(columns: (SIMD4(sx, 0, 0, 0), SIMD4(0, sy, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(tx, ty, 0, 1)))
                        return GlyphVisualization.Instance(outlines[index % outlines.count], clipTransform: mat, color: SIMD4(0.92, 0.94, 0.98, 1))
                    }
                }
                let instA = makeInstances(0)
                let instB = makeInstances(0.04)
                return WorkloadDescriptor(
                    label: "Viz.glyphCurves", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8, resourceBytes: surfaces.resourceBytes, inspectedFunction: nil,
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    try graph.encode(try GlyphVisualization.draw(frame == 0 ? instA : instB, into: surfaces.output, bands: 16, antialiasing: .eight, load: .clear))
                }
            }
        }

        registerMetalWorkload("GlyphVisualization.dryMedia", tags: ["resolution": "1920x1080"]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
            let paper = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
            let medium = DryMedium(color: SIMD4(0.16, 0.14, 0.12, 0.92), grainSize: 3, pressureCurve: 1.15, tiltResponse: 0.35, opacity: 0.9, seed: 3)
            let substrate = DryMedium.Substrate(height: paper, heightRange: 0...1)
            return WorkloadDescriptor(
                label: "Viz.dryMedia", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes + paper.allocatedSize, inspectedFunction: "dry_media",
                outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [paper]
            ) { frame, graph throws(RenderingError) in
                try graph.encode(try GlyphVisualization.dryMedia(frame == 0 ? surfaces.naturalA : surfaces.naturalB, into: surfaces.output, medium: medium, substrate: substrate))
            }
        }

        [32, 256].forEach { trackCount in
            registerMetalWorkload("PathVisualization.draw", tags: ["tracks": "\(trackCount)", "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                let paper = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let substrate = DryMedium.Substrate(height: paper, heightRange: 0...1)
                let tracksA = samplePlotTracks(trackCount, width: 1_920, height: 1_080, frame: 0)
                let tracksB = samplePlotTracks(trackCount, width: 1_920, height: 1_080, frame: 1)
                return WorkloadDescriptor(
                    label: "Viz.paths", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8, resourceBytes: surfaces.resourceBytes + paper.allocatedSize, inspectedFunction: nil,
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [paper]
                ) { frame, graph throws(RenderingError) in try graph.encode(try PathVisualization.draw(frame == 0 ? tracksA : tracksB, into: surfaces.output, substrate: substrate, load: .clear)) }
            }
        }

        BenchScales.mediumResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"

            registerMetalWorkload("RasterVisualization.compare", tags: ["mode": "perceptual", "resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                return WorkloadDescriptor(
                    label: "Viz.compare", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes, inspectedFunction: "image_compare",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    let mode: RasterVisualization.Comparison = frame == 0 ? .perceptual(tolerance: 0.02, gain: 2, alignmentRadius: 2) : .signedLightness(tolerance: 0.02, gain: 2, alignmentRadius: 2)
                    try graph.encode(try RasterVisualization.compare(surfaces.naturalA, with: surfaces.naturalB, into: surfaces.output, mode: mode, ramp: ramp))
                }
            }

            registerMetalWorkload("RasterVisualization.heatCells", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let fieldA = try scalarR16Texture(device: surfaces.device, width: 128, height: 128, frame: 0)
                let fieldB = try scalarR16Texture(device: surfaces.device, width: 128, height: 128, frame: 1)
                return WorkloadDescriptor(
                    label: "Viz.heatCells", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 10, resourceBytes: surfaces.resourceBytes + fieldA.allocatedSize + fieldB.allocatedSize,
                    inspectedFunction: "heat_cells", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [fieldA, fieldB]
                ) { frame, graph throws(RenderingError) in
                    try graph.encode(
                        try RasterVisualization.heatCells(frame == 0 ? fieldA : fieldB, into: surfaces.output, domain: 0...1, ramp: ramp, gap: 1, cornerRadius: 2, smoothing: 0.3, levels: 8))
                }
            }

            registerMetalWorkload("RasterVisualization.hillshade", tags: ["lights": "3", "resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let terrainA = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 0)
                let terrainB = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 1)
                let lights = [
                    RasterVisualization.TerrainLight(toward: SIMD3(0.6, 0.5, 0.9), weight: 0.6), RasterVisualization.TerrainLight(toward: SIMD3(-0.5, 0.4, 0.8), weight: 0.25),
                    RasterVisualization.TerrainLight(toward: SIMD3(0.1, -0.7, 0.7), weight: 0.15)
                ]
                return WorkloadDescriptor(
                    label: "Viz.hillshade", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 10, resourceBytes: surfaces.resourceBytes + terrainA.allocatedSize + terrainB.allocatedSize,
                    inspectedFunction: "hillshade", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [terrainA, terrainB]
                ) { frame, graph throws(RenderingError) in
                    try graph.encode(try RasterVisualization.hillshade(frame == 0 ? terrainA : terrainB, into: surfaces.output, cellSize: SIMD2(1, 1), exaggeration: 2.5, lights: lights, ramp: ramp))
                }
            }

            [UInt8(8), UInt8(32)].forEach { steps in
                registerMetalWorkload("RasterVisualization.lineConvolution", tags: ["steps": "\(steps)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let vecA = try velocity2DTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let vecB = try velocity2DTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    return WorkloadDescriptor(
                        label: "Viz.lic", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 12, resourceBytes: surfaces.resourceBytes + vecA.allocatedSize + vecB.allocatedSize,
                        inspectedFunction: "line_convolution", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [vecA, vecB]
                    ) { frame, graph throws(RenderingError) in
                        try graph.encode(
                            try RasterVisualization.lineConvolution(
                                frame == 0 ? vecA : vecB, into: surfaces.output, direction: .vectors, ramp: ramp, magnitude: 0...1, length: 18, noiseScale: 4, steps: steps, phase: Float(frame) * 0.2))
                    }
                }
            }

            registerMetalWorkload("SpectrogramRing.appendAndResolve", tags: ["bins": "512", "resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let ring = try SpectrogramRing(device: surfaces.device, timeColumns: 256, frequencyBins: 512)
                let colA = try makeBuffer((0..<512).map { index in Float(-60 + 55 * abs(sin(Float(index) * 0.05))) }, device: surfaces.device)
                let colB = try makeBuffer((0..<512).map { index in Float(-60 + 55 * abs(cos(Float(index) * 0.07))) }, device: surfaces.device)
                return WorkloadDescriptor(
                    label: "Viz.spectrogram", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 12,
                    resourceBytes: surfaces.resourceBytes + ring.texture.allocatedSize + colA.allocatedSize + colB.allocatedSize, inspectedFunction: "spectrogram_resolve",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [ring.texture, colA, colB]
                ) { frame, graph throws(RenderingError) in
                    let appended = try ring.appending(frame == 0 ? colA : colB, encoding: .decibels)
                    let resolved = try appended.next.resolve(into: surfaces.output, decibels: -80...0, frequencies: .logarithmic(1...512), ramp: ramp)
                    try graph.encode([appended.pass, resolved])
                }
            }
        }
    }
}
