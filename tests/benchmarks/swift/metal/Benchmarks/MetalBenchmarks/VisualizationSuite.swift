internal import ChartsLayout
internal import CoreGraphics
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Synchronization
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

private let charcoal: vector_medium = {
    var medium = vector_medium()
    (medium.compliance, medium.response, medium.softness) = (0.9, 1.2, 4e-6)
    (medium.tilt_loss, medium.tilt_reach) = (0.5, 1.5e-4)
    (medium.grain, medium.grain_size, medium.grain_detail) = (2.5e-5, SIMD2(6e-4, 2.5e-4), 2)
    (medium.pigment, medium.hiding, medium.seed) = (6, 1.2, 3)
    return medium
}()

private let screenPage: vector_page = {
    let pixel: Float = 0.0254 / 96
    var page = vector_page()
    (page.across, page.down, page.unit) = (packed_float3(x: pixel, y: 0, z: 0), packed_float3(x: 0, y: pixel, z: 0), pixel)
    (page.tooth, page.felt, page.detail, page.roughness) = (6e-5, SIMD2(1.6e-3, 1.6e-3), 5, 0.6)
    return page
}()

private func pageHeights(on device: any MTLDevice) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
    let picture = try scalarR16Texture(device: device, width: 256, height: 256, frame: 0)
    let heights = try MipPyramid(width: 256, height: 256, pixelFormat: .rgba16Float, on: device).texture
    return (heights, try VectorDeposit.heights(of: picture, into: heights))
}

private let gaugeValues: [Float] = [0.35, 1.6]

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

private func treemapTiles(_ leaves: Int) -> [TreemapTile] {
    let side = max(1, Int(Double(leaves).squareRoot().rounded(.up)))
    let step = 1 / Float(side)
    let children = (0..<leaves).map { index in
        let (across, up, hue) = (Float(index % side) * step, Float(index / side) * step, Float(index % 17) / 17)
        return TreemapTile(across: across...(across + step), up: up...(up + step), color: SIMD4(0.2 + 0.7 * hue, 0.4 + 0.5 * (1 - hue), 0.75 - 0.5 * hue, 1))
    }
    return [TreemapTile(across: 0...1, up: 0...1, color: SIMD4(0.15, 0.2, 0.28, 1), children: children)]
}

private let unitFrame = ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1))

private func registerChart(
    _ name: String, tags: [String: String], _ prepare: @escaping @Sendable (any MTLDevice) async throws(RenderingError) -> (frame: ChartFrame, layers: [any ChartLayer], inputs: [any MTLAllocation])
) {
    let resolution = Resolution.fullHD
    registerMetalWorkload(name, tags: tags.merging(["resolution": resolution.label]) { _, newest in newest }) { () async throws(RenderingError) in
        let output = try resolution.output()
        let prepared = try await prepare(output.device)
        let session = ComputeEffectSession(device: output.device)
        let size = CGSize(width: output.width, height: output.height)
        return WorkloadDescriptor(label: name, outputTexture: output, inputs: prepared.inputs) { frame, graph throws(RenderingError) in
            try prepared.frame.encode([prepared.layers[frame]], into: output, size: size, in: .extendedLinearSRGB, session: session.instance(frame), graph: &graph)
        }
    }
}

private func places(_ count: Int, salt: UInt32) -> (across: [Float], up: [Float]) {
    var random = DeterministicLCG(seed: workloadSeed ^ salt)
    let points = (0..<count).map { _ in SIMD2(random.nextUnit(), random.nextUnit()) }
    return (points.map(\.x), points.map(\.y))
}

private func samplePlotTracks(_ count: Int, resolution: Resolution, frame: Int) -> [PathVisualization.Track] {
    (0..<count).map { index in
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
            case 1: .pigment(medium: charcoal, color: SIMD4(0.18, 0.14, 0.12, 0.9), pressureRadius: 4, tilt: SIMD2(0.2, -0.15), progress: frame == 0 ? 0.75 : 1)
            default: .link(color: SIMD4(0.95, 0.6, 0.2, 0.9), highlight: SIMD4(1, 0.95, 0.6, 1), spacing: 32, pulseLength: 10, speed: 60, time: Float(frame) * 0.4, arrow: SIMD2(6, 4))
            }
        return PathVisualization.Track(stroke, treatment: treatment)
    }
}

private func interfaceEffects(_ resolution: Resolution) -> KeyValuePairs<String, any DrawnEffect> {
    let extent = CGSize(width: resolution.width, height: resolution.height)
    let center = CGPoint(x: extent.width / 2, y: extent.height / 2)
    let region = { (origin: CGFloat, share: CGFloat) in
        SurfaceRegion(CGRect(x: origin * extent.width, y: origin * extent.height, width: share * extent.width, height: share * extent.height), radius: 12)
    }
    let joined = LayerOutline.joined([region(0.1, 0.3), region(0.3, 0.3)], flow: 64)
    let rim = LayerStyle.stroke(RegionLine(thickness: 1.5), color: .white)
    return [
        "joined": LayerBody(outline: joined, surface: nil, styles: [.fill(regions: [.blue, .red]), rim]), "carried": LayerBody(outline: joined, surface: nil, styles: [.fill(carrying: 64), rim]),
        "pointerLight": InterfaceEffect.PointerLight(pointer: .init(position: center)), "scrim": Scrim(text: .white), "spotlight": InterfaceEffect.Spotlight(regions: [region(0.3, 0.4)]),
        "voiceOrb": InterfaceEffect.VoiceOrb(activity: VoiceOrbActivity(state: .speaking, level: 0.6)),
        "pixelLoupe": PixelLoupe(lenses: [.init(center: .at(center), zoom: 8), .init(center: .at(.zero), zoom: 3, outline: .region(region(0.5, 0.4)))]), "liquidLevel": LiquidLevel(level: 0.55),
        "drawnLevel": LiquidLevel(level: 0.55, vessel: .path(Path(ellipseIn: CGRect(origin: .zero, size: extent))), depth: .round, tilt: .degrees(12)),
        "holdFill": InterfaceEffect.HoldFill(progress: 0.6, press: center)
    ]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum VisualizationSuite {
    internal static func register() {
        let resolution = Resolution.fullHD
        [16_384, 131_072].forEach { sampleCount in
            registerMetalWorkload("ChartVisualization.line", tags: ["samples": "\(sampleCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let ramp = try defaultVisualizationRamp()
                let valuesA = (0..<sampleCount).map { index in sin(Float(index) * 0.01) * 0.7 + cos(Float(index) * 0.037) * 0.3 }
                let valuesB = (0..<sampleCount).map { index in cos(Float(index) * 0.012) * 0.7 + sin(Float(index) * 0.041) * 0.3 }
                let series = try [SeriesSamples(valuesA, on: output.device), SeriesSamples(valuesB, on: output.device)]
                return WorkloadDescriptor(label: "Viz.line", outputTexture: output, inputs: series.map(\.buffer)) { frame, graph throws(RenderingError) in
                    let passes = try ChartVisualization.line(series[frame], into: output, values: -1...1, color: SIMD4(0.2, 0.78, 1, 1), width: 2.5, fill: ramp, load: .clear)
                    try graph.encode(passes)
                }
            }
        }

        waveformForms.forEach { name, form in
            [16_384, 131_072].forEach { sampleCount in
                registerMetalWorkload("ChartVisualization.waveform", tags: ["form": name, "samples": "\(sampleCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let output = try resolution.output()
                    let valuesA = (0..<sampleCount).map { index in sin(Float(index) * 0.015) * (0.4 + 0.5 * abs(cos(Float(index) * 0.002))) }
                    let valuesB = (0..<sampleCount).map { index in cos(Float(index) * 0.018) * (0.4 + 0.5 * abs(sin(Float(index) * 0.003))) }
                    let series: [(samples: SeriesSamples, playhead: Float)] = try [(SeriesSamples(valuesA, on: output.device), 0.35), (SeriesSamples(valuesB, on: output.device), 0.72)]
                    return WorkloadDescriptor(label: "Viz.waveform", outputTexture: output, inputs: series.map { $0.samples.buffer }) { frame, graph throws(RenderingError) in
                        let (samples, playhead) = series[frame]
                        try graph.encode(
                            ChartVisualization.waveform(
                                samples, into: output, peak: 1, form: form, playhead: playhead, played: SIMD4(0.25, 0.85, 0.55, 1), remaining: SIMD4(0.45, 0.48, 0.54, 0.7), load: .clear))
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
                let output = try resolution.output()
                let outlines = sampleGlyphOutlines(atlasGlyphs)
                let built = try GlyphAtlas.build(outlines, tile: SIMD2(64, 64), columns: 8, distanceRange: 6, on: output.device)
                return WorkloadDescriptor(label: "Viz.glyphAtlas", outputTexture: output, inputs: [built.atlas.texture]) { frame, graph throws(RenderingError) in
                    try graph.encode([built.pass, built.atlas.render(glyph: frame % outlines.count, into: output, style: style)])
                }
            }
        }

        [16_384, 131_072].forEach { count in
            registerChart("BinLayer.passes", tags: ["points": "\(count)"]) { device throws(RenderingError) in
                let colors = ColorScale(0...16, colors: try defaultVisualizationRamp().stops)
                let layers = try [UInt32(0x9100), 0x9101].map { salt throws(RenderingError) in
                    let (across, up) = places(count, salt: salt)
                    return BinLayer(across: try ChartColumn(across, on: device), up: try ChartColumn(up, on: device), colors: colors, size: 12)
                }
                return (unitFrame, layers, [])
            }
        }

        [1_024, 16_384].forEach { count in
            registerChart("MarkLayer.passes", tags: ["marks": "\(count)"]) { device throws(RenderingError) in
                let inks = try defaultVisualizationRamp().stops
                let layers = try [UInt32(0x9200), 0x9201].map { salt throws(RenderingError) in
                    let (across, up) = places(count, salt: salt)
                    let categories = try ChartColumn((0..<count).map { index in UInt8(index % 4) }, on: device)
                    let rows = MarkLayer.Rows(across: try ChartColumn(across, on: device), up: try ChartColumn(up, on: device), radius: .number(4), color: .colors(categories, of: inks))
                    return MarkLayer(rows, crowding: MarkLayer.Crowding(.init(handover: .zero, thinning: 0.5), size: 16))
                }
                return (unitFrame, layers, [])
            }
        }

        [64, 1_024].forEach { leaves in
            registerChart("BarLayer.treemap", tags: ["nodes": "\(leaves)"]) { device throws(RenderingError) in
                let layers = try [SIMD3<Float>(0.5, 0.6, 1), SIMD3(-0.5, 0.4, 1)].map { light throws(RenderingError) in
                    var layer = try BarLayer(treemapTiles(leaves), rising: 0.6, light: BarLayer.Cushions([], light: light), on: device)
                    layer.edge.gap = SIMD2(4, 4)
                    return layer
                }
                return (unitFrame, layers, [])
            }
        }

        [64, 512].forEach { glyphCount in
            registerMetalWorkload("GlyphVisualization.draw", tags: ["glyphs": "\(glyphCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let outlines = sampleGlyphOutlines(16)
                let instances = [Float(0), 0.04].map { shift in
                    let cols = outlines.count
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
                return WorkloadDescriptor(label: "Viz.glyphCurves", outputTexture: output) { frame, graph throws(RenderingError) in
                    try graph.encode(try GlyphVisualization.draw(instances[frame], into: output, load: .clear))
                }
            }
        }

        [32, 256].forEach { trackCount in
            registerMetalWorkload("PathVisualization.draw", tags: ["tracks": "\(trackCount)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let tracks = (0...1).map { frame in samplePlotTracks(trackCount, resolution: resolution, frame: frame) }
                return WorkloadDescriptor(label: "Viz.paths", outputTexture: output) { frame, graph throws(RenderingError) in
                    try graph.encode(try PathVisualization.draw(tracks[frame], into: output, page: screenPage, load: .clear))
                }
            }
        }

        gaugeValues.forEach { value in
            registerEffect("RadialGaugeEffect.encode", tags: ["value": "\(value)"]) { _ in
                RadialGaugeEffect(
                    value: value, range: 0...1, width: 0.12, ramp: [.cyan, .blue, .purple], track: .gray.opacity(0.3), tickCount: 24, tickLength: 0.05, glowRadius: 0.05, glowOpacity: 0.5)
            }
        }

        interfaceEffects(resolution).forEach { name, effect in registerEffect("InterfaceEffect.encode", tags: ["variant": name]) { _ in effect } }

        let marker = Image(size: CGSize(width: 1, height: 1)) { _ in }
        let distances: KeyValuePairs<String, (picture: DistancePicture, range: CGFloat)> = ["signed": (.signed, 0), "normalized": (.normalized(range: 8), 8)]
        distances.forEach { name, stated in
            registerEffect(
                "LayerBody.encode", tags: ["variant": "ants", "distance": name],
                reading: { surfaces throws(RenderingError) in try stated.picture.mask(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) }
            ) { _ in LayerBody(outline: .shape(marker, range: stated.range), surface: nil, styles: .ants()) }
        }
        let scan = InterfaceEffect.ScanReveal(progress: 0.5, analysis: marker)
        registerEffect(
            "InterfaceEffect.encode", tags: ["variant": "scanReveal"],
            reading: { surfaces throws(RenderingError) in
                try distanceTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) { distance in
                    SIMD4(Float16(max(0, 1 - abs(distance))), distance < 0 ? 1 : 0, 0, 1)
                }
            }
        ) { _ in scan }

        [false, true].forEach { pictured in
            registerMetalWorkload("VectorDeposit.drawn", tags: ["page": pictured ? "picture" : "felt", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let heights = try pictured ? pageHeights(on: surfaces.device) : nil
                var page = screenPage
                page.picture = pictured ? SIMD2(repeating: 0.02) : .zero
                let deposit = VectorDeposit(medium: charcoal, page: page, heights: heights?.texture, color: SIMD4(0.16, 0.14, 0.12, 0.92))
                return WorkloadDescriptor(label: "Viz.deposit", outputTexture: surfaces.output, inputs: surfaces.natural) { frame, graph throws(RenderingError) in
                    try graph.encode((heights?.passes ?? []) + [deposit.drawn(VectorDeposit.Stroke(coverage: surfaces.natural[frame]), into: surfaces.output)])
                }
            }
        }

        comparisons.forEach { name, mode in
            registerMetalWorkload("RasterVisualization.compare", tags: ["mode": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let ramp = try defaultVisualizationRamp()
                let candidate = try naturalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 2)
                return WorkloadDescriptor(label: "Viz.compare", outputTexture: surfaces.output, inputs: surfaces.natural + [candidate]) { frame, graph throws(RenderingError) in
                    try graph.encode(RasterVisualization.compare(surfaces.natural[0], with: frame == 0 ? surfaces.natural[1] : candidate, into: surfaces.output, mode: mode, ramp: ramp))
                }
            }
        }

        registerChart("PictureLayer.passes", tags: ["cells": "128"]) { device throws(RenderingError) in
            let fields = try Resolution(width: 128, height: 128).textures(on: device, scalarR16Texture)
            var colors = ColorScale(0...1, colors: try defaultVisualizationRamp().stops)
            (colors.scale, colors.smoothing) = (colors.scale.banded(into: 8), 0.3)
            let edge = chart_edge(corners: SIMD4(repeating: 2), gap: SIMD2(1, 1), least: .zero)
            return (unitFrame, fields.map { field in PictureLayer(field, across: 0...1, up: 0...1, colors: colors, edge: edge) }, fields)
        }

        registerMetalWorkload("RasterVisualization.hillshade", tags: ["lights": "\(terrainLights.count)", "resolution": resolution.label]) { () async throws(RenderingError) in
            let output = try resolution.output()
            let ramp = try defaultVisualizationRamp()
            let lights = try terrainLights.map { light throws(RenderingError) in try RasterVisualization.TerrainLight(toward: light.toward, weight: light.weight) }
            let terrains = try resolution.textures(on: output.device, scalarR16Texture)
            return WorkloadDescriptor(label: "Viz.hillshade", outputTexture: output, inputs: terrains) { frame, graph throws(RenderingError) in
                try graph.encode(RasterVisualization.hillshade(terrains[frame], into: output, cellSize: SIMD2(1, 1), exaggeration: 2.5, lights: lights, ramp: ramp))
            }
        }

        registerMetalWorkload("PictureRing.appendAndDraw", tags: ["bins": "\(spectrogramBins)", "resolution": resolution.label]) { () async throws(RenderingError) in
            let output = try resolution.output()
            let device = output.device
            let ring = try PictureRing(columns: 256, rows: spectrogramBins, on: device)
            let columns = try [
                ChartColumn((0..<spectrogramBins).map { index in -60 + 55 * abs(sin(Float(index) * 0.05)) }, on: device),
                ChartColumn((0..<spectrogramBins).map { index in -60 + 55 * abs(cos(Float(index) * 0.07)) }, on: device)
            ]
            let bins = Double(spectrogramBins)
            let frame = ChartFrame(across: ChartAxis(from: 0, to: 256), up: ChartAxis(from: 1, to: bins, transfer: .logarithmic))
            let colors = ColorScale(-80...0, colors: try defaultVisualizationRamp().stops)
            let session = ComputeEffectSession(device: device)
            let full = try await prepareOnGPU(on: device, label: "Spectrogram") { graph throws(RenderingError) in
                try (0..<ring.texture.width).reduce(ring) { current, index throws(RenderingError) in
                    let appended = try current.appending(columns[index % columns.count])
                    try graph.encode(appended.pass)
                    return appended.next
                }
            }
            let cursor = Mutex(full)
            return WorkloadDescriptor(label: "PictureRing.appendAndDraw", outputTexture: output, inputs: [ring.texture]) { index, graph throws(RenderingError) in
                let appended = try cursor.withLock(\.self).appending(columns[index])
                try graph.encode(appended.pass)
                let layer = PictureLayer(appended.next.texture, across: 0...256, up: -0.5...(bins - 0.5), colors: colors, columns: appended.next.columns)
                try frame.encode([layer], into: output, size: CGSize(width: output.width, height: output.height), in: .extendedLinearSRGB, session: session, graph: &graph)
                cursor.withLock { $0 = appended.next }
            }
        }

        [UInt8(8), UInt8(32)].forEach { steps in
            registerMetalWorkload("RasterVisualization.lineConvolution", tags: ["steps": "\(steps)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let ramp = try defaultVisualizationRamp()
                let vectors = try resolution.textures(on: output.device, velocity2DTexture)
                return WorkloadDescriptor(label: "Viz.lic", outputTexture: output, inputs: vectors) { frame, graph throws(RenderingError) in
                    try graph.encode(
                        try RasterVisualization.lineConvolution(
                            vectors[frame], into: output, direction: .vectors, ramp: ramp, magnitude: 0...1, length: 18, noiseScale: 4, steps: steps, phase: Float(frame) * 0.2))
                }
            }
        }
    }
}
