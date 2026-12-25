internal import CoreGraphics
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import VectorLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let waveformForms: KeyValuePairs<String, ChartVisualization.WaveformStyle> = ["bars": .bars(width: 3, gap: 1), "envelope": .envelope]

private let glyphStyles: KeyValuePairs<String, GlyphFieldStyle> = [
    "extrude": .extrude(face: SIMD4(0.95, 0.92, 0.88, 1), wall: SIMD4(0.28, 0.32, 0.45, 1), displacement: SIMD2(12, 16), bevel: 2, light: SIMD2(0.6, -0.8), steps: 32),
    "neon": .neon(
        core: SIMD4(1, 0.95, 0.9, 1), gas: SIMD4(1, 0.25, 0.55, 1), bloom: SIMD4(0.95, 0.15, 0.45, 0.8), wall: SIMD4(0.1, 0.1, 0.14, 1), radius: 2.5, bloomRadius: 12, wallRadius: 4,
        wallOffset: SIMD2(4, 4), power: 1.8), "ink": .ink(tint: SIMD4(0.1, 0.1, 0.14, 1), spread: 1.5, strokeWidth: 2, fiberScale: 4)
]

private let comparisons: KeyValuePairs<String, RasterVisualization.Comparison> = [
    "split": .split(location: 0.5, along: .vertical), "blink": .blink(showSecond: true), "perceptual": .perceptual(tolerance: 0.02, gain: 2, alignmentRadius: 2),
    "signedLightness": .signedLightness(tolerance: 0.02, gain: 2, alignmentRadius: 2)
]

private let atlasGlyphs = 32

private let gaugeValues: [Float] = [0.35, 1.6]

private let antsDistances: KeyValuePairs<String, SelectionAnts.Distance> = ["signed": .signed, "normalized": .normalized(range: 8)]

private let spectrogramBins = 512

private let terrainLights: [(toward: SIMD3<Float>, weight: Float)] = [(SIMD3(0.6, 0.5, 0.9), 0.6), (SIMD3(-0.5, 0.4, 0.8), 0.25), (SIMD3(0.1, -0.7, 0.7), 0.15)]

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

private func sampleTreemapNodes(_ leaves: Int) throws(RenderingError) -> [ChartVisualization.TreemapNode] {
    let side = max(1, Int(Double(leaves).squareRoot().rounded(.up)))
    let step = 1 / Float(side)
    let children = try (0..<leaves).map { index throws(RenderingError) -> ChartVisualization.TreemapNode in
        let col = Float(index % side)
        let row = Float(index / side)
        let hue = Float(index % 17) / 17
        return ChartVisualization.TreemapNode(
            normalizedRegion: try PlotRegion(minimum: SIMD2(col * step, row * step), extent: SIMD2(step, step)), color: SIMD4(0.2 + 0.7 * hue, 0.4 + 0.5 * (1 - hue), 0.75 - 0.5 * hue, 1))
    }
    return [ChartVisualization.TreemapNode(normalizedRegion: try PlotRegion(minimum: .zero, extent: SIMD2(1, 1)), color: SIMD4(0.15, 0.2, 0.28, 1), children: children)]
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

private func interfaceEffects(_ resolution: Resolution) -> KeyValuePairs<String, InterfaceEffect> {
    let extent = CGSize(width: resolution.width, height: resolution.height)
    let center = CGPoint(x: extent.width / 2, y: extent.height / 2)
    let region = { (origin: CGFloat, share: CGFloat) in
        SurfaceRegion(CGRect(x: origin * extent.width, y: origin * extent.height, width: share * extent.width, height: share * extent.height), radius: 12)
    }
    let marker = Image(size: CGSize(width: 1, height: 1)) { _ in }
    return [
        "controlMerge": .controlMerge([.init(region(0.1, 0.3)), .init(region(0.3, 0.3))], radius: 16, fill: .blue, rim: .white, rimWidth: 1.5),
        "mergedContent": .mergedContent([region(0.1, 0.3), region(0.3, 0.3)], radius: 16, rim: .white, rimWidth: 1.5), "pointerLight": .pointerLight(.init(at: center)),
        "contrastVeil": .contrastVeil(text: .white), "spotlight": .spotlight([region(0.3, 0.4)]), "selectionAnts": .selectionAnts(distance: marker, range: 8),
        "voiceOrb": .voiceOrb(VoiceOrbActivity(state: .speaking, level: 0.6)), "pixelLoupe": .pixelLoupe(center: center, zoom: 8), "liquidLevel": .liquidLevel(.init(0.55)),
        "holdFill": .holdFill(progress: 0.6, press: center), "scanReveal": .scanReveal(progress: 0.5, analysis: marker)
    ]
}

private func readsImage(_ effect: InterfaceEffect) -> Bool {
    switch effect {
    case .selectionAnts, .scanReveal: true
    case .controlMerge, .mergedContent, .pointerLight, .contrastVeil, .spotlight, .voiceOrb, .pixelLoupe, .liquidLevel, .holdFill: false
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum VisualizationSuite {
    internal static func register() {
        Resolution.hdOnly.forEach { resolution in
            [16_384, 131_072].forEach { sampleCount in
                registerMetalWorkload("ChartVisualization.line", tags: ["samples": "\(sampleCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let ramp = try defaultVisualizationRamp()
                    let valuesA = (0..<sampleCount).map { index in sin(Float(index) * 0.01) * 0.7 + cos(Float(index) * 0.037) * 0.3 }
                    let valuesB = (0..<sampleCount).map { index in cos(Float(index) * 0.012) * 0.7 + sin(Float(index) * 0.041) * 0.3 }
                    let seriesA = try SeriesSamples(valuesA, on: surfaces.device)
                    let seriesB = try SeriesSamples(valuesB, on: surfaces.device)
                    return WorkloadDescriptor(label: "Viz.line", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [seriesA.buffer, seriesB.buffer]) {
                        frame, graph throws(RenderingError) in
                        let passes = try ChartVisualization.line(
                            frame == 0 ? seriesA : seriesB, into: surfaces.output, values: -1...1, color: SIMD4(0.2, 0.78, 1, 1), width: 2.5, fill: ramp, load: .clear)
                        try graph.encode(passes)
                    }
                }
            }

            waveformForms.forEach { name, form in
                [16_384, 131_072].forEach { sampleCount in
                    registerMetalWorkload("ChartVisualization.waveform", tags: ["form": name, "samples": "\(sampleCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                        let surfaces = try sharedSurfaces(resolution)
                        let valuesA = (0..<sampleCount).map { index in sin(Float(index) * 0.015) * (0.4 + 0.5 * abs(cos(Float(index) * 0.002))) }
                        let valuesB = (0..<sampleCount).map { index in cos(Float(index) * 0.018) * (0.4 + 0.5 * abs(sin(Float(index) * 0.003))) }
                        let seriesA = try SeriesSamples(valuesA, on: surfaces.device)
                        let seriesB = try SeriesSamples(valuesB, on: surfaces.device)
                        return WorkloadDescriptor(label: "Viz.waveform", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [seriesA.buffer, seriesB.buffer]) {
                            frame, graph throws(RenderingError) in
                            try graph.encode(
                                ChartVisualization.waveform(
                                    frame == 0 ? seriesA : seriesB, into: surfaces.output, peak: 1, form: form, playhead: frame == 0 ? 0.35 : 0.72, played: SIMD4(0.25, 0.85, 0.55, 1),
                                    remaining: SIMD4(0.45, 0.48, 0.54, 0.7), load: .clear))
                        }
                    }
                }
            }

            [4_096, 32_768].forEach { count in
                registerMetalWorkload("FlowTrails.advance", tags: ["particles": "\(count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let device = try Renderer.shared.device
                    let ramp = try defaultVisualizationRamp()
                    let velocityA = try velocity2DTexture(device: device, width: 256, height: 256, frame: 0)
                    let velocityB = try velocity2DTexture(device: device, width: 256, height: 256, frame: 1)
                    let started = try FlowTrails.start(device: device, size: SIMD2(UInt16(resolution.width), UInt16(resolution.height)), count: count, lifetime: 0.5...2.5, seed: 11)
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
            }

            glyphStyles.forEach { name, style in
                registerMetalWorkload("GlyphAtlas.buildAndRender", tags: ["style": name, "glyphs": "\(atlasGlyphs)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let outlines = sampleGlyphOutlines(atlasGlyphs)
                    let built = try GlyphAtlas.build(outlines, tile: SIMD2(64, 64), columns: 8, distanceRange: 6, on: surfaces.device)
                    return WorkloadDescriptor(label: "Viz.glyphAtlas", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [built.atlas.texture]) {
                        frame, graph throws(RenderingError) in try graph.encode([built.pass, built.atlas.render(glyph: frame % outlines.count, into: surfaces.output, style: style)])
                    }
                }
            }

            [16_384, 131_072].forEach { pointCount in
                registerMetalWorkload("ChartVisualization.density", tags: ["points": "\(pointCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let ramp = try defaultVisualizationRamp()
                    let points = try (0x9100...0x9101).map { salt throws(RenderingError) in
                        var random = DeterministicLCG(seed: workloadSeed ^ UInt32(salt))
                        return try makeBuffer((0..<pointCount).map { _ in SIMD2<Float>(random.nextUnit(), random.nextUnit()) }, device: surfaces.device)
                    }
                    let grid = try ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(128, 128), cellSize: 1 / 128)
                    let viewport = try PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
                    return WorkloadDescriptor(label: "Viz.density", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + points) { frame, graph throws(RenderingError) in
                        let passes = try ChartVisualization.density(
                            points[frame], count: pointCount, into: surfaces.output, grid: grid, viewport: viewport, ramp: ramp, referenceCount: 16, scale: .logarithmic)
                        try graph.encode(passes)
                    }
                }
            }

            [1_024, 16_384].forEach { markCount in
                registerMetalWorkload("ChartVisualization.scatter", tags: ["marks": "\(markCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let ramp = try defaultVisualizationRamp()
                    var lcgA = DeterministicLCG(seed: workloadSeed ^ 0x9200)
                    var lcgB = DeterministicLCG(seed: workloadSeed ^ 0x9201)
                    let marksA = (0..<markCount).map { index in ChartVisualization.ScatterMark(at: SIMD2(lcgA.nextUnit(), lcgA.nextUnit()), radius: 4, category: UInt32(index % 4)) }
                    let marksB = (0..<markCount).map { index in ChartVisualization.ScatterMark(at: SIMD2(lcgB.nextUnit(), lcgB.nextUnit()), radius: 4, category: UInt32(index % 4)) }
                    let grid = try ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
                    let viewport = try PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
                    return WorkloadDescriptor(label: "Viz.scatter", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        let passes = try ChartVisualization.scatter(frame == 0 ? marksA : marksB, into: surfaces.output, grid: grid, viewport: viewport, palette: ramp, load: .clear)
                        try graph.encode(passes)
                    }
                }
            }

            [64, 1_024].forEach { leaves in
                registerMetalWorkload("ChartVisualization.treemap", tags: ["nodes": "\(leaves)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let roots = try sampleTreemapNodes(leaves)
                    return WorkloadDescriptor(label: "Viz.treemap", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        let light = frame == 0 ? SIMD3<Float>(0.5, 0.6, 1) : SIMD3<Float>(-0.5, 0.4, 1)
                        try graph.encode(try ChartVisualization.treemap(roots, into: surfaces.output, height: 0.6, attenuation: 0.75, light: light, inset: 2, load: .clear))
                    }
                }
            }

            [64, 512].forEach { glyphCount in
                registerMetalWorkload("GlyphVisualization.draw", tags: ["glyphs": "\(glyphCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let outlines = sampleGlyphOutlines(16)
                    let makeInstances: (Float) -> [GlyphVisualization.Instance] = { shift in
                        let cols = 16
                        let rows = max(1, (glyphCount + cols - 1) / cols)
                        return (0..<glyphCount).map { index in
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
            }

            [32, 256].forEach { trackCount in
                registerMetalWorkload("PathVisualization.draw", tags: ["tracks": "\(trackCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let paper = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
                    let substrate = try DryMedium.Substrate(height: paper, heightRange: 0...1)
                    let tracksA = samplePlotTracks(trackCount, resolution: resolution, frame: 0)
                    let tracksB = samplePlotTracks(trackCount, resolution: resolution, frame: 1)
                    return WorkloadDescriptor(label: "Viz.paths", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [paper]) { frame, graph throws(RenderingError) in
                        try graph.encode(try PathVisualization.draw(frame == 0 ? tracksA : tracksB, into: surfaces.output, substrate: substrate, load: .clear))
                    }
                }
            }
        }

        gaugeValues.forEach { value in
            registerEffect("RadialGaugeEffect.encode", tags: ["value": "\(value)"]) { _ in
                RadialGaugeEffect(
                    value: value, range: 0...1, width: 0.12, ramp: [.cyan, .blue, .purple], track: .gray.opacity(0.3), tickCount: 24, tickLength: 0.05, glowRadius: 0.05, glowOpacity: 0.5)
            }
        }

        Resolution.sweep.forEach { resolution in
            interfaceEffects(resolution).forEach { name, effect in
                registerEffect(
                    "InterfaceEffect.encode", tags: ["variant": name], resolutions: [resolution],
                    reading: { surfaces throws(RenderingError) in
                        try readsImage(effect) ? signedDistanceMaskTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) : nil
                    }
                ) { _ in effect }
            }

            antsDistances.forEach { name, encoding in
                registerMetalWorkload("SelectionAnts.encode", tags: ["distance": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let distanceA = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let distanceB = try signedDistanceMaskTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    let ants = SelectionAnts()
                    return WorkloadDescriptor(label: "Viz.selectionAnts", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [distanceA, distanceB]) {
                        frame, graph throws(RenderingError) in
                        try ants.encode(
                            distance: frame == 0 ? distanceA : distanceB, into: surfaces.output, graph: &graph, encoding: encoding, over: frame == 0 ? surfaces.naturalA : surfaces.naturalB)
                    }
                }
            }

            registerMetalWorkload("GlyphVisualization.dryMedia", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let paper = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let medium = DryMedium(color: SIMD4(0.16, 0.14, 0.12, 0.92), grainSize: 3, pressureCurve: 1.15, tiltResponse: 0.35, opacity: 0.9, seed: 3)
                let substrate = try DryMedium.Substrate(height: paper, heightRange: 0...1)
                return WorkloadDescriptor(label: "Viz.dryMedia", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [paper]) { frame, graph throws(RenderingError) in
                    try graph.encode(GlyphVisualization.dryMedia(frame == 0 ? surfaces.naturalA : surfaces.naturalB, into: surfaces.output, medium: medium, substrate: substrate))
                }
            }

            comparisons.forEach { name, mode in
                registerMetalWorkload("RasterVisualization.compare", tags: ["mode": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let ramp = try defaultVisualizationRamp()
                    let candidate = try naturalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 2)
                    return WorkloadDescriptor(label: "Viz.compare", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [candidate]) { frame, graph throws(RenderingError) in
                        try graph.encode(RasterVisualization.compare(surfaces.naturalA, with: frame == 0 ? surfaces.naturalB : candidate, into: surfaces.output, mode: mode, ramp: ramp))
                    }
                }
            }

            registerMetalWorkload("RasterVisualization.heatCells", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let ramp = try defaultVisualizationRamp()
                let fieldA = try scalarR16Texture(device: surfaces.device, width: 128, height: 128, frame: 0)
                let fieldB = try scalarR16Texture(device: surfaces.device, width: 128, height: 128, frame: 1)
                return WorkloadDescriptor(label: "Viz.heatCells", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [fieldA, fieldB]) { frame, graph throws(RenderingError) in
                    try graph.encode(RasterVisualization.heatCells(frame == 0 ? fieldA : fieldB, into: surfaces.output, domain: 0...1, ramp: ramp, gap: 1, cornerRadius: 2, smoothing: 0.3, levels: 8))
                }
            }

            registerMetalWorkload("RasterVisualization.hillshade", tags: ["lights": "\(terrainLights.count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let ramp = try defaultVisualizationRamp()
                let lights = try terrainLights.map { light throws(RenderingError) in try RasterVisualization.TerrainLight(toward: light.toward, weight: light.weight) }
                let terrainA = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let terrainB = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                return WorkloadDescriptor(label: "Viz.hillshade", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [terrainA, terrainB]) {
                    frame, graph throws(RenderingError) in
                    try graph.encode(RasterVisualization.hillshade(frame == 0 ? terrainA : terrainB, into: surfaces.output, cellSize: SIMD2(1, 1), exaggeration: 2.5, lights: lights, ramp: ramp))
                }
            }

            registerMetalWorkload("SpectrogramRing.appendAndResolve", tags: ["bins": "\(spectrogramBins)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let ramp = try defaultVisualizationRamp()
                let ring = try SpectrogramRing(device: surfaces.device, timeColumns: 256, frequencyBins: spectrogramBins)
                let columnA = try makeBuffer((0..<spectrogramBins).map { index in -60 + 55 * abs(sin(Float(index) * 0.05)) }, device: surfaces.device)
                let columnB = try makeBuffer((0..<spectrogramBins).map { index in -60 + 55 * abs(cos(Float(index) * 0.07)) }, device: surfaces.device)
                return WorkloadDescriptor(label: "Viz.spectrogram", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [ring.texture, columnA, columnB]) {
                    frame, graph throws(RenderingError) in
                    let appended = try ring.appending(frame == 0 ? columnA : columnB, encoding: .decibels)
                    try graph.encode([appended.pass, appended.next.resolve(into: surfaces.output, decibels: -80...0, frequencies: .logarithmic(1...Float(spectrogramBins)), ramp: ramp)])
                }
            }

            [UInt8(8), UInt8(32)].forEach { steps in
                registerMetalWorkload("RasterVisualization.lineConvolution", tags: ["steps": "\(steps)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let ramp = try defaultVisualizationRamp()
                    let vectorsA = try velocity2DTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let vectorsB = try velocity2DTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    return WorkloadDescriptor(label: "Viz.lic", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [vectorsA, vectorsB]) {
                        frame, graph throws(RenderingError) in
                        try graph.encode(
                            try RasterVisualization.lineConvolution(
                                frame == 0 ? vectorsA : vectorsB, into: surfaces.output, direction: .vectors, ramp: ramp, magnitude: 0...1, length: 18, noiseScale: 4, steps: steps,
                                phase: Float(frame) * 0.2))
                    }
                }
            }
        }
    }
}
