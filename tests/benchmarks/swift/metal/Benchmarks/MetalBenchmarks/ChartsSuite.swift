internal import ChartsLayout
internal import Effects
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let waveformForms: KeyValuePairs<String, ChartVisualization.WaveformStyle> = ["bars": .bars(width: 3, gap: 1), "envelope": .envelope]

private let comparisons: KeyValuePairs<String, RasterVisualization.Comparison> = [
    "split": .split(location: 0.5, along: .vertical), "blink": .blink(showSecond: true), "perceptual": .perceptual(tolerance: 0.02, gain: 2, alignmentRadius: 2),
    "signedLightness": .signedLightness(tolerance: 0.02, gain: 2, alignmentRadius: 2)
]

private let spectrogramBins = 512

private let unitFrame = ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1))

private func treemapTiles(_ leaves: Int) -> [TreemapTile] {
    let side = max(1, Int(Double(leaves).squareRoot().rounded(.up)))
    let step = 1 / Float(side)
    let children = (0..<leaves).map { index in
        let (across, up, hue) = (Float(index % side) * step, Float(index / side) * step, Float(index % 17) / 17)
        return TreemapTile(across: across...(across + step), up: up...(up + step), color: SIMD4(0.2 + 0.7 * hue, 0.4 + 0.5 * (1 - hue), 0.75 - 0.5 * hue, 1))
    }
    return [TreemapTile(across: 0...1, up: 0...1, color: SIMD4(0.15, 0.2, 0.28, 1), children: children)]
}

private func places(_ count: Int, salt: UInt32) -> (across: [Float], up: [Float]) {
    var random = DeterministicLCG(seed: workloadSeed ^ salt)
    let points = (0..<count).map { _ in SIMD2(random.nextUnit(), random.nextUnit()) }
    return (points.map(\.x), points.map(\.y))
}

private func registerLayers(
    _ name: String, tags: [String: String], _ prepare: @escaping @Sendable (any MTLDevice) throws(RenderingError) -> [any ChartLayer],
    answer: @escaping @Sendable (_ size: SIMD2<Float>, _ picture: Picture) -> [Claim]
) {
    registerMetalWorkload(name, tags: tags) { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let layers = try prepare(output.device)
        let session = ComputeEffectSession(device: output.device)
        let size = CGSize(width: output.width, height: output.height)
        return Workload(into: output) { step, graph throws(RenderingError) in
            try unitFrame.encode([layers[cycling: step]], into: output, size: size, in: .extendedLinearSRGB, session: session.instance(step % layers.count), graph: &graph)
        } answer: { _, picture in
            answer(SIMD2(Float(resolution.width), Float(resolution.height)), picture)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerCharts() {
    registerSeries()
    registerMarks()
    registerRasters()
}

private func registerSeries() {
    [16_384, 131_072].forEach { sampleCount in
        registerMetalWorkload("ChartVisualization.line", tags: ["samples": "\(sampleCount)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let ramp = try defaultVisualizationRamp()
            let values: [[Float]] = [
                (0..<sampleCount).map { index in sin(Float(index) * 0.01) * 0.7 + cos(Float(index) * 0.037) * 0.3 },
                (0..<sampleCount).map { index in cos(Float(index) * 0.012) * 0.7 + sin(Float(index) * 0.041) * 0.3 }
            ]
            let series = try values.map { values throws(RenderingError) in try SeriesSamples(values, on: output.device) }
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(ChartVisualization.line(series[cycling: step], into: output, values: -1...1, color: SIMD4(0.2, 0.78, 1, 1), width: 2.5, fill: ramp, load: .clear))
            } answer: { step, picture in
                let columns = Array(stride(from: 60, to: resolution.width, by: 120))
                let traced = columns.count { x in
                    let sample = values[cycling: step][(2 * x + 1) * sampleCount / (2 * resolution.width)]
                    let y = min(max(Int((1 - sample) / 2 * Float(resolution.height)), 0), resolution.height - 1)
                    return simd_distance(picture[x, y], SIMD4(0.2, 0.78, 1, 1)) < 0.35
                }
                return [Claim("share of probed columns whose line passes through the sample", Float(traced) / Float(columns.count), in: 0.85...1)]
            }
        }
    }

    waveformForms.forEach { name, form in
        [16_384, 131_072].forEach { sampleCount in
            registerMetalWorkload("ChartVisualization.waveform", tags: ["form": name, "samples": "\(sampleCount)"]) { resolution async throws(RenderingError) in
                let output = try resolution.output()
                let valuesA = (0..<sampleCount).map { index in sin(Float(index) * 0.015) * (0.4 + 0.5 * abs(cos(Float(index) * 0.002))) }
                let valuesB = (0..<sampleCount).map { index in cos(Float(index) * 0.018) * (0.4 + 0.5 * abs(sin(Float(index) * 0.003))) }
                let series = try [SeriesSamples(valuesA, on: output.device), SeriesSamples(valuesB, on: output.device)]
                let playheads: [Float] = [0.35, 0.72]
                return Workload(into: output) { step, graph throws(RenderingError) in
                    try graph.encode(
                        ChartVisualization.waveform(
                            series[cycling: step], into: output, peak: 1, form: form, playhead: playheads[cycling: step], played: SIMD4(0.25, 0.85, 0.55, 1), remaining: SIMD4(0.45, 0.48, 0.54, 0.7),
                            load: .clear))
                } answer: { step, picture in
                    let playhead = Int(playheads[cycling: step] * Float(resolution.width))
                    let (played, remaining) = (picture.mean(across: 0..<(playhead - 2)), picture.mean(across: (playhead + 2)..<resolution.width))
                    return [
                        Claim("green over blue before the playhead", played.y / played.z, in: 1.53...1.56), Claim("green over blue after the playhead", remaining.y / remaining.z, in: 0.88...0.9),
                        Claim("mean coverage", picture.mean().w, in: 0.02...0.95)
                    ]
                }
            }
        }
    }

    registerMetalWorkload("PictureRing.appendAndDraw", tags: ["bins": "\(spectrogramBins)"]) { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let device = output.device
        let ring = try PictureRing(columns: 256, rows: spectrogramBins, on: device)
        let (quiet, loud) = (Float(-80), Float(0))
        let columns = try [quiet, loud].map { level throws(RenderingError) in try ChartColumn(Array(repeating: level, count: spectrogramBins), on: device) }
        let bins = Double(spectrogramBins)
        let frame = ChartFrame(across: ChartAxis(from: 0, to: 256), up: ChartAxis(from: 1, to: bins, transfer: .logarithmic))
        let colors = ColorScale(quiet...loud, colors: try defaultVisualizationRamp().stops)
        let session = ComputeEffectSession(device: device)
        let size = CGSize(width: output.width, height: output.height)
        let period = 64
        let full = try await prepareOnGPU(on: device, label: "Spectrogram") { graph throws(RenderingError) in
            try (0..<ring.texture.width).reduce(ring) { current, index throws(RenderingError) in
                let appended = try current.appending(columns[index % period == 0 ? 1 : 0])
                try graph.encode(appended.pass)
                return appended.next
            }
        }
        return Workload { step, last, graph throws(RenderingError) -> PictureRing in
            let appended = try (last ?? full).appending(columns[step % period == 0 ? 1 : 0])
            try graph.encode(appended.pass)
            let layer = PictureLayer(appended.next.texture, across: 0...256, up: -0.5...(bins - 0.5), colors: colors, columns: appended.next.columns)
            try frame.encode([layer], into: output, size: size, in: .extendedLinearSRGB, session: session, graph: &graph)
            return appended.next
        } answer: { step, ring, read in
            let picture = try await read(output)
            let width = Float(resolution.width) / Float(ring.texture.width)
            let red = { (age: Int) in picture[resolution.width - 1 - Int((Float(age) + 0.5) * width), resolution.height / 2].x }
            let since = step % period
            return [
                Claim("red of the loud column \(since) columns back", red(since), in: 0.7...1), Claim("red of the quiet column \(since + 8) columns back", red(since + 8), in: 0...0.3),
                Claim("red of the loud column one period further back", red(since + period), in: 0.7...1)
            ]
        }
    }
}

private func registerMarks() {
    [16_384, 131_072].forEach { count in
        registerLayers("BinLayer.passes", tags: ["points": "\(count)"]) { device throws(RenderingError) in
            let colors = ColorScale(0...16, colors: try defaultVisualizationRamp().stops)
            return try [UInt32(0x9100), 0x9101].map { salt throws(RenderingError) in
                let (across, up) = places(count, salt: salt)
                return BinLayer(across: try ChartColumn(across, on: device), up: try ChartColumn(up, on: device), colors: colors, size: 12)
            }
        } answer: { _, picture in
            [Claim("light", picture.light, in: 0.01...1), Claim("detail", picture.detail, in: 1e-4...0.5)]
        }
    }

    [1_024, 16_384].forEach { count in
        let radius: Float = 4
        registerLayers("MarkLayer.passes", tags: ["marks": "\(count)"]) { device throws(RenderingError) in
            let inks = try defaultVisualizationRamp().stops
            return try [UInt32(0x9200), 0x9201].map { salt throws(RenderingError) in
                let (across, up) = places(count, salt: salt)
                let categories = try ChartColumn((0..<count).map { index in UInt8(index % 4) }, on: device)
                let rows = MarkLayer.Rows(across: try ChartColumn(across, on: device), up: try ChartColumn(up, on: device), radius: .number(radius), color: .colors(categories, of: inks))
                return MarkLayer(rows, crowding: MarkLayer.Crowding(.init(handover: .zero, thinning: 0.5), size: 16))
            }
        } answer: { size, picture in
            let covered = 1 - exp(-Float(count) * Float.pi * radius * radius / (size.x * size.y))
            return [Claim("coverage against that of disks placed at random", picture.mean().w / covered, in: 0.2...1.1)]
        }
    }

    [64, 1_024].forEach { leaves in
        let tiles = treemapTiles(leaves)
        registerLayers("BarLayer.treemap", tags: ["nodes": "\(leaves)"]) { device throws(RenderingError) in
            try [SIMD3<Float>(0.5, 0.6, 1), SIMD3(-0.5, 0.4, 1)].map { light throws(RenderingError) in
                var layer = try BarLayer(tiles, rising: 0.6, light: BarLayer.Cushions([], light: light), on: device)
                layer.edge.gap = SIMD2(4, 4)
                return layer
            }
        } answer: { size, picture in
            [0, leaves / 3, leaves - 1].map { leaf in
                let tile = tiles[0].children[leaf]
                let middle = SIMD2(tile.across.lowerBound + tile.across.upperBound, 2 - tile.up.lowerBound - tile.up.upperBound) / 2 * size
                let texel = picture[Int(middle.x), Int(middle.y)]
                return Claim("red over green in leaf \(leaf) against its own", texel.x / texel.y / (tile.color.x / tile.color.y), in: 0.97...1.03)
            }
        }
    }
}

private func registerRasters() {
    comparisons.forEach { name, mode in
        registerMetalWorkload("RasterVisualization.compare", tags: ["mode": name]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let ramp = try defaultVisualizationRamp()
            let candidates = try [surfaces.natural[1], naturalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 2)]
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                try graph.encode(RasterVisualization.compare(surfaces.natural[0], with: candidates[cycling: step], into: surfaces.output, mode: mode, ramp: ramp))
            } answer: { step, picture in
                let candidate = try Picture(candidates[cycling: step])
                return switch mode {
                case .split: [Claim("share of texels taken from the candidate", 1 - picture.share(differingFrom: candidate, by: 0.002), in: 0.45...0.55)]
                case .blink: [Claim("share of texels taken from the candidate", 1 - picture.share(differingFrom: candidate, by: 0.002), in: 0.999...1)]
                default: [Claim("light", picture.light, in: 0.005...1), Claim("detail", picture.detail, in: 1e-5...1)]
                }
            }
        }
    }

    registerLayers("PictureLayer.passes", tags: ["cells": "128"]) { device throws(RenderingError) in
        var colors = ColorScale(0...1, colors: try defaultVisualizationRamp().stops)
        (colors.scale, colors.smoothing) = (colors.scale.banded(into: 8), 0.3)
        let edge = chart_edge(corners: SIMD4(repeating: 2), gap: SIMD2(1, 1), least: .zero)
        return try Resolution(width: 128, height: 128).textures(on: device, scalarR16Texture).map { field in PictureLayer(field, across: 0...1, up: 0...1, colors: colors, edge: edge) }
    } answer: { size, picture in
        let cell = size / 128
        let filled = (cell.x - 1) * (cell.y - 1) / (cell.x * cell.y)
        return [Claim("coverage against cells less their gaps", picture.mean().w / filled, in: 0.8...1.15), Claim("light", picture.light, in: 0.05...1)]
    }

    [UInt8(8), 32].forEach { steps in
        registerMetalWorkload("RasterVisualization.lineConvolution", tags: ["steps": "\(steps)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let ramp = try defaultVisualizationRamp()
            let vectors = try resolution.textures(on: output.device, velocity2DTexture)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(
                    RasterVisualization.lineConvolution(
                        vectors[cycling: step], into: output, direction: .vectors, ramp: ramp, magnitude: 0...1, length: 18, noiseScale: 4, steps: steps, phase: Float(step % 2) * 0.2))
            } answer: { _, picture in
                [Claim("light", picture.light, in: 0.01...1), Claim("detail", picture.detail, in: 1e-4...0.5)]
            }
        }
    }
}
