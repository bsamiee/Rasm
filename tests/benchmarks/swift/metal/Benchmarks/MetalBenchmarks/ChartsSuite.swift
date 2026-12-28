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

private let waveformForms: KeyValuePairs<String, (bar: Double, gap: Double)> = ["bars": (3, 1), "envelope": (1, 0)]

private func grays(_ range: ClosedRange<Float>) -> ColorScale {
    var scale = ColorScale(range, colors: [SIMD4(0, 0, 0, 1), .one])
    scale.blend = .linear
    return scale
}

private func compared(on range: ClosedRange<Float>, _ reading: ScaledColors.Reading, _ name: String) -> EffectCase {
    EffectCase(
        ScaledColors(grays(range), reading: reading), ["reading": name],
        reading: { surfaces throws(RenderingError) in try naturalTexture(device: surfaces.device, width: surfaces.output.width, height: surfaces.output.height, frame: 2) },
        answer: { _, output in [Claim("light", output.light, in: 0.005...1), Claim("detail", output.detail, in: 1e-5...1)] })
}

private let scaledColors = [
    EffectCase(ScaledColors(grays(0...1)), ["reading": "light"], answer: grades { color in SIMD3(repeating: simd_dot(color, SIMD3(0.2126, 0.7152, 0.0722))) }),
    compared(on: 0.02...0.52, .distance(to: Image(systemName: "square"), by: .init(reach: 2)), "distance"),
    compared(on: -0.52...0.52, .lightness(to: Image(systemName: "square"), by: .init(reach: 2)), "lightness")
]

private let spectrogramBins = 512

private let linear = EffectContext(destination: .extendedLinearSRGB)

private let unitFrame = ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1))

private func treemapColor(_ leaf: Int) -> SIMD4<Float> {
    let hue = Float(leaf % 17) / 17
    return SIMD4(0.2 + 0.7 * hue, 0.4 + 0.5 * (1 - hue), 0.75 - 0.5 * hue, 1)
}

private func treemapTiles(_ leaves: Int) -> [TreemapTile] {
    let side = max(1, Int(Double(leaves).squareRoot().rounded(.up)))
    let step = 1 / Float(side)
    let children = (0..<leaves).map { index in
        let (across, up) = (Float(index % side) * step, Float(index / side) * step)
        return TreemapTile(across: across...(across + step), up: up...(up + step), color: .light(treemapColor(index)))
    }
    return [TreemapTile(across: 0...1, up: 0...1, color: .light(SIMD4(0.15, 0.2, 0.28, 1)), children: children)]
}

private func places(_ count: Int, salt: UInt32) -> (across: [Float], up: [Float]) {
    var random = DeterministicLCG(seed: workloadSeed ^ salt)
    let points = (0..<count).map { _ in SIMD2(random.nextUnit(), random.nextUnit()) }
    return (points.map(\.x), points.map(\.y))
}

private func registerLayers(
    _ name: String, tags: [String: String], in frame: ChartFrame = unitFrame, _ prepare: @escaping @Sendable (any MTLDevice) throws(RenderingError) -> [any ChartLayer],
    answer: @escaping @Sendable (_ step: Int, _ size: SIMD2<Float>, _ picture: Picture) -> [Claim]
) {
    registerMetalWorkload(name, tags: tags) { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let layers = try prepare(output.device)
        let session = ComputeEffectSession(device: output.device)
        let size = CGSize(width: output.width, height: output.height)
        return Workload(into: output) { step, graph throws(RenderingError) in
            try frame.encode([layers[cycling: step]], into: output, size: size, in: linear, session: session.instance(step % layers.count), graph: &graph)
        } answer: { step, picture in
            answer(step, SIMD2(Float(resolution.width), Float(resolution.height)), picture)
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
    [16_384, 131_072].forEach { count in
        let frame = ChartFrame(across: ChartAxis(from: 0, to: Double(count)), up: ChartAxis(from: -1, to: 1))
        [1, 40].forEach { lines in
            let samples = { @Sendable (step: Int, line: Int) -> [Float] in
                let (rate, level) = (Float(0.01) + 0.002 * Float(step % 2), Float(line) / Float(lines))
                return (0..<count).map { index in 0.6 * sin(Float(index) * rate) + 0.2 * cos(Float(index) * 0.037) + 0.2 * level }
            }
            registerLayers("SeriesLayer.passes", tags: ["samples": "\(count)", "lines": "\(lines)"], in: frame) { device throws(RenderingError) in
                let bands = [SeriesLayer.Band(upper: 0, colors: ColorScale(-1...1, colors: visualizationColors))]
                return try [0, 1].map { step throws(RenderingError) in
                    let drawn = try (0..<lines).map { line throws(RenderingError) in SeriesLayer.Line(try ChartColumn(samples(step, line), on: device), width: 2.5, color: .light(SIMD4(0.2, 0.78, 1, 1))) }
                    return SeriesLayer(drawn, bands: bands)
                }
            } answer: { step, size, picture in
                let last = samples(step, lines - 1)
                let columns = Array(stride(from: 60, to: Int(size.x), by: 120))
                let traced = columns.count { x in
                    let row = (1 - last[(2 * x + 1) * count / (2 * Int(size.x))]) / 2 * size.y
                    return simd_distance(picture[x, min(max(Int(row), 0), Int(size.y) - 1)], SIMD4(0.2, 0.78, 1, 1)) < 0.35
                }
                return [Claim("share of probed columns whose topmost line passes through the sample", Float(traced) / Float(columns.count), in: 0.85...1)]
            }
        }

        waveformForms.forEach { name, form in
            let playheads: [Float] = [0.35, 0.72]
            registerLayers("WaveformLayer.passes", tags: ["form": name, "samples": "\(count)"], in: frame) { device throws(RenderingError) in
                try zip([Float(0.015), 0.018], playheads).map { rate, playhead throws(RenderingError) in
                    let samples = (0..<count).map { index in sin(Float(index) * rate) * (0.4 + 0.5 * abs(cos(Float(index) * 0.002))) }
                    return WaveformLayer(
                        try ChartColumn(samples, on: device), bar: form.bar, gap: form.gap, playhead: playhead, played: .light(SIMD4(0.25, 0.85, 0.55, 1)), remaining: .light(SIMD4(0.45, 0.48, 0.54, 0.7)))
                }
            } answer: { step, size, picture in
                let playhead = Int(playheads[cycling: step] * size.x)
                let (played, remaining) = (picture.mean(across: 0..<(playhead - 4)), picture.mean(across: (playhead + 4)..<Int(size.x)))
                return [
                    Claim("green over blue before the playhead", played.y / played.z, in: 1.53...1.56), Claim("green over blue after the playhead", remaining.y / remaining.z, in: 0.88...0.9),
                    Claim("mean coverage", picture.mean().w, in: 0.02...0.95)
                ]
            }
        }
    }

    registerMetalWorkload("SeriesLayer.liveChalk", tags: ["samples": "131072", "lines": "40"]) { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let (device, count, lines) = (output.device, 131_072, 40)
        let still = try (1..<lines).map { line throws(RenderingError) in
            let level = 2 * Float(line) / Float(lines) - 1
            return SeriesLayer.Line(try ChartColumn((0..<2 * count).map { index in level + 0.02 * sin(Float(index) * 0.003) }, on: device), width: 3, medium: .chalk, color: .light(SIMD4(0.9, 0.9, 0.85, 1)))
        }
        let signal = try ChartSignal<Float>(keeping: count, on: device)
        try signal.append((0..<count).map { index in -1 + 0.02 * sin(Float(index) * 0.003) })
        let session = ComputeEffectSession(device: device)
        let size = CGSize(width: output.width, height: output.height)
        let step = 512
        return Workload(into: output) { frame, graph throws(RenderingError) in
            let start = Double((frame + 1) * step % count)
            let live = SeriesLayer.Line(try signal.append([Float](repeating: -1, count: step)), width: 3, medium: .chalk, color: .light(SIMD4(1, 0.8, 0.3, 1)))
            let shown = ChartFrame(across: ChartAxis(from: start, to: start + Double(count)), up: ChartAxis(from: -1.1, to: 1.1))
            try shown.encode([SeriesLayer([live] + still)], into: output, size: size, in: linear, session: session, graph: &graph)
        } answer: { _, picture in
            [Claim("light", picture.light, in: 0.001...1), Claim("detail", picture.detail, in: 1e-5...0.5)]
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
        let colors = ColorScale(quiet...loud, colors: visualizationColors)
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
            let layer = PictureLayer(ChartPicture(appended.next.texture, across: 0...256, up: -0.5...(bins - 0.5), columns: appended.next.columns), colors: colors)
            try frame.encode([layer], into: output, size: size, in: linear, session: session, graph: &graph)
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
            let colors = ColorScale(0...16, colors: visualizationColors)
            return try [UInt32(0x9100), 0x9101].map { salt throws(RenderingError) in
                let (across, up) = places(count, salt: salt)
                return BinLayer(across: try ChartColumn(across, on: device), up: try ChartColumn(up, on: device), colors: colors)
            }
        } answer: { _, _, picture in
            [Claim("light", picture.light, in: 0.01...1), Claim("detail", picture.detail, in: 1e-4...0.5)]
        }
    }

    [1_024, 16_384].forEach { count in
        let radius: Float = 4
        registerLayers("MarkLayer.passes", tags: ["marks": "\(count)"]) { device throws(RenderingError) in
            let inks = visualizationColors.map(EffectColor.light)
            return try [UInt32(0x9200), 0x9201].map { salt throws(RenderingError) in
                let (across, up) = places(count, salt: salt)
                let categories = try ChartColumn((0..<count).map { index in UInt8(index % 4) }, on: device)
                let rows = MarkLayer.Rows(across: try ChartColumn(across, on: device), up: try ChartColumn(up, on: device), radius: .number(Double(radius)), color: .colors(categories, of: inks))
                return MarkLayer(rows, crowding: MarkLayer.Crowding(.init(handover: .zero, thinning: 0.5), cells: ChartCells(size: 16)))
            }
        } answer: { _, size, picture in
            let covered = 1 - exp(-Float(count) * Float.pi * radius * radius / (size.x * size.y))
            return [Claim("coverage against that of disks placed at random", picture.mean().w / covered, in: 0.2...1.1)]
        }
    }

    let crowd = 10_000_000
    [("cells", 1.0), ("between", 0.04), ("marks", 0.002)].forEach { name, span in
        let frames = [0, 1].map { step in
            let low = 0.3 + 0.01 * span * Double(step)
            return ChartFrame(across: ChartAxis(from: low, to: low + span), up: ChartAxis(from: low, to: low + span))
        }
        registerMetalWorkload("MarkLayer.zoom", tags: ["points": "\(crowd)", "shows": name]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let (across, up) = places(crowd, salt: 0x9300)
            let rows = MarkLayer.Rows(across: try ChartColumn(across, on: output.device), up: try ChartColumn(up, on: output.device), radius: .number(2), color: .color(.light(SIMD4(0.2, 0.78, 1, 1))))
            let colors = ColorScale(0...4_000, colors: visualizationColors)
            let layer = MarkLayer(rows, crowding: MarkLayer.Crowding(.init(handover: SIMD2(8, 64), thinning: 0), colors: colors))
            let session = ComputeEffectSession(device: output.device)
            let size = CGSize(width: output.width, height: output.height)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try frames[cycling: step].encode([layer], into: output, size: size, in: linear, session: session, graph: &graph)
            } answer: { _, picture in
                [Claim("light", picture.light, in: 1e-4...1), Claim("detail", picture.detail, in: 1e-5...0.5)]
            }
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
        } answer: { _, size, picture in
            [0, leaves / 3, leaves - 1].map { leaf in
                let tile = tiles[0].children[leaf]
                let middle = SIMD2(tile.across.lowerBound + tile.across.upperBound, 2 - tile.up.lowerBound - tile.up.upperBound) / 2 * size
                let (texel, own) = (picture[Int(middle.x), Int(middle.y)], treemapColor(leaf))
                return Claim("red over green in leaf \(leaf) against its own", texel.x / texel.y / (own.x / own.y), in: 0.97...1.03)
            }
        }
    }
}

private func registerRasters() {
    registerEffects(scaledColors)

    let gauges = [0.35, 1.6].map { value in
        RadialGauge(
            value, width: 0.12, ramp: [.light(SIMD4(0, 1, 1, 1)), .light(SIMD4(0, 0, 1, 1)), .light(SIMD4(0.2, 0, 0.2, 1))], track: .light(SIMD4(0.2, 0.2, 0.2, 0.3)), ticks: .init(count: 24, length: 0.05, color: .light(.one)),
            glow: .init(radius: 24, strength: 0.5), margin: 0.05)
    }
    registerMetalWorkload("RadialGauge.layers", tags: [:]) { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let session = ComputeEffectSession(device: output.device)
        let size = CGSize(width: output.width, height: output.height)
        return Workload(into: output) { step, graph throws(RenderingError) in
            let gauge = gauges[cycling: step]
            try gauge.frame.encode(gauge.layers, into: output, size: size, in: linear, session: session, graph: &graph)
        } answer: { step, picture in
            let (side, value) = (Double(min(size.width, size.height)) / 2, step.isMultiple(of: 2) ? 0.35 : 1)
            let ring = value * .pi * (0.9 * 0.9 - 0.78 * 0.78) * side * side / Double(size.width * size.height)
            return [Claim("share of texels a full color covers against the ring", Float(Double(picture.share { texel in texel.w > 0.99 }) / ring), in: 0.9...1.8)]
        }
    }

    registerLayers("PictureLayer.passes", tags: ["cells": "128"]) { device throws(RenderingError) in
        var colors = ColorScale(0...1, colors: visualizationColors)
        (colors.scale, colors.smoothing) = (colors.scale.banded(into: 8), 0.3)
        let edge = chart_edge(corners: SIMD4(repeating: 2), gap: SIMD2(1, 1), least: .zero)
        return try Resolution(width: 128, height: 128).textures(on: device, scalarR16Texture).map { field in PictureLayer(ChartPicture(field, across: 0...1, up: 0...1), colors: colors, edge: edge) }
    } answer: { _, size, picture in
        let cell = size / 128
        let filled = (cell.x - 1) * (cell.y - 1) / (cell.x * cell.y)
        return [Claim("coverage against cells less their gaps", picture.mean().w / filled, in: 0.8...1.15), Claim("light", picture.light, in: 0.05...1)]
    }

    [8.0, 24].forEach { spacing in
        registerLayers("TrailLayer.passes", tags: ["spacing": "\(Int(spacing))"]) { device throws(RenderingError) in
            let colors = ColorScale(0...1, colors: visualizationColors)
            return try Resolution.fullHD.textures(on: device, velocity2DTexture).enumerated().map { index, vectors in
                TrailLayer(FlowField(ChartPicture(vectors, across: 0...1, up: 0...1), second: .down), time: Double(index) * 0.5, speed: 0.1, spacing: spacing, colors: colors)
            }
        } answer: { _, _, picture in
            [picture.drawn(on: 1e-3...0.98)]
        }
    }

    [8, 32].forEach { steps in
        registerLayers("StreakLayer.passes", tags: ["steps": "\(steps)"]) { device throws(RenderingError) in
            let colors = ColorScale(0...1, colors: visualizationColors)
            return try Resolution.fullHD.textures(on: device, velocity2DTexture).enumerated().map { index, vectors in
                StreakLayer(FlowField(ChartPicture(vectors, across: 0...1, up: 0...1), second: .down), colors: colors, length: 18, grain: 4, steps: steps, phase: Float(index) * 0.2)
            }
        } answer: { _, _, picture in
            [Claim("light", picture.light, in: 0.01...1), Claim("detail", picture.detail, in: 1e-4...0.5)]
        }
    }
}
