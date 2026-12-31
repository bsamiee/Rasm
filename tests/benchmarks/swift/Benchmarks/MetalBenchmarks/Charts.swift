internal import BenchmarkSupport
internal import ChartsLayout
internal import Darwin
internal import Effects
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Synchronization
internal import Vector
internal import VectorLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

let heat: [SIMD4<Float>] = [SIMD4(0.08, 0.14, 0.36, 1), SIMD4(0.18, 0.62, 0.72, 1), SIMD4(0.95, 0.84, 0.32, 1), SIMD4(0.94, 0.26, 0.18, 1)]

private let linear = EffectContext(destination: .extendedLinearSRGB)
private let unit = ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1))

private final class CommittedRing: Sendable {
    let ring: Mutex<PictureRing>

    init(_ ring: PictureRing) { self.ring = Mutex(ring) }
}

private func scattered(_ count: Int, on device: any MTLDevice) throws(RenderingError) -> ChartRows {
    var random = SeededGenerator(seed: UInt64(count))
    func column() throws(RenderingError) -> ChartColumn { try ChartColumn((0..<count).map { _ in Float.random(in: 0..<1, using: &random) }, on: device) }
    return try ChartRows(across: column(), up: column())
}

private func treemap(_ leaves: Int, on device: any MTLDevice) throws(RenderingError) -> BarLayer {
    let side = Int(Double(leaves).squareRoot())
    let step = 1 / Float(side)
    let children = (0..<leaves).map { index in
        let (across, up, hue) = (step * Float(index % side), step * Float(index / side), Float(index % 17) / 17)
        return TreemapTile(across: across...(across + step), up: up...(up + step), color: .light(SIMD4(0.2 + 0.7 * hue, 0.9 - 0.5 * hue, 0.75 - 0.5 * hue, 1)))
    }
    let root = TreemapTile(across: 0...1, up: 0...1, color: .light(SIMD4(0.15, 0.2, 0.28, 1)), children: children)
    var layer = try BarLayer([root], rising: 0.6, light: BarLayer.Cushions([], light: SIMD3(0.5, 0.6, 1)), on: device)
    layer.edge.gap = SIMD2(4, 4)
    return layer
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

extension Workload {
    @ListBuilder<Workload> static var charts: [Self] {

        // --- [SERIES]

        let (samples, lineCount, batch) = (131_072, 40, 512)
        let running = ChartFrame(across: ChartAxis(from: 0, to: Double(samples)), up: ChartAxis(from: -1, to: 1))
        chart("\(lineCount)-lines-of-\(samples)", in: running) { stage in
            let wave = (0..<samples).map { index -> Float in
                let place = Float(index)
                return 0.6 * sin(0.01 * place) + 0.2 * cos(0.037 * place)
            }
            let lines = try (0..<lineCount).map { line throws(RenderingError) in
                let offset: Float = 0.2 * (Float(line) / Float(lineCount))
                let values = wave.map { $0 + offset }
                return SeriesLayer.Line(try ChartColumn(values, on: stage.device), width: 2.5, color: .light(SIMD4(0.2, 0.78, 1, 1)))
            }
            return SeriesLayer(lines, bands: [SeriesLayer.Band(upper: 0, colors: ColorScale(-1...1, colors: heat))])
        }.shows(moving: [.timed, .instructions])
        chart("bars-of-\(samples)", in: running) { stage in
            let values = (0..<samples).map { index -> Float in
                let place = Float(index)
                return sin(0.015 * place) * (0.4 + 0.5 * abs(cos(0.002 * place)))
            }
            return WaveformLayer(try ChartColumn(values, on: stage.device), playhead: 0.35, played: .light(SIMD4(0.25, 0.85, 0.55, 1)), remaining: .light(SIMD4(0.45, 0.48, 0.54, 0.7)))
        }
        Self(passes: SeriesLayer.self, "\(lineCount)-lines-in-chalk-1-live") { stage in
            let level = { @Sendable (line: Int, count: Int) -> [Float] in
                let middle = (2 / Float(lineCount)) * Float(line) - 1
                return (0..<count).map { index in middle + 0.02 * sin(0.003 * Float(index)) }
            }
            let still = try (1..<lineCount).map { line throws(RenderingError) in
                SeriesLayer.Line(try ChartColumn(level(line, 2 * samples), on: stage.device), width: 3, medium: .chalk, color: .light(SIMD4(0.9, 0.9, 0.85, 1)))
            }
            let turn = 2 * Double.pi * 63 / Double(samples)
            let wave = (0..<samples).map { index in Float(-1 + 0.02 * sin(turn * Double(index))) }
            let batches = (0..<(samples / batch)).map { index in Array(wave[(index * batch)..<((index + 1) * batch)]) }
            let (signal, session) = (try ChartSignal<Float>(keeping: samples, on: stage.device), ComputeEffectSession(device: stage.device))
            try signal.append(wave)
            return { step throws(RenderingError) in
                let column = try signal.append(batches[step % batches.count])
                let start = Double(batch * (step + 1) % samples)
                let live = SeriesLayer.Line(column, across: .rows.shifted(by: start - Double(column.firstRow)), width: 3, medium: .chalk, color: .light(SIMD4(1, 0.8, 0.3, 1)))
                let shown = ChartFrame(across: ChartAxis(from: start, to: start + Double(samples)), up: ChartAxis(from: -1.1, to: 1.1))
                return [
                    .recorded("SeriesLayer") { graph throws(RenderingError) in
                        try shown.encode([SeriesLayer([live] + still)], into: stage.output, size: stage.canvas, in: linear, session: session, graph: &graph)
                    }
                ]
            }
        }.shows(moving: [.timed, .instructions], light: 0.002...2.5, detail: 1e-4...3, changed: 0.8...1)

        // --- [MARKS]

        chart("\(samples)-points") { stage in try MarkLayer(scattered(samples, on: stage.device), shapes: [], cells: ChartCells(colors: ColorScale(0...16, colors: heat))) }
        let marks = 16_384
        chart("\(marks)-marks") { stage in
            var rows = try scattered(marks, on: stage.device)
            let kinds = try ChartColumn((0..<marks).map { index in UInt8(index % heat.count) }, on: stage.device)
            (rows.radius, rows.color) = (.number(4), .colors(kinds, of: heat.map(EffectColor.light)))
            return MarkLayer(rows, cells: ChartCells(size: 16), crowding: chart_crowding(handover: .zero, thinning: 0.5))
        }.shows(moving: [.timed, .instructions])
        let spans: KeyValuePairs<String, Double> = ["cells": 1, "marks": 0.002]
        spans.map { name, span in
            chart("10-million-as-\(name)", in: ChartFrame(across: ChartAxis(from: 0.3, to: 0.3 + span), up: ChartAxis(from: 0.3, to: 0.3 + span))) { stage in
                var rows = try scattered(10_000_000, on: stage.device)
                (rows.radius, rows.color) = (.number(2), .color(.light(SIMD4(0.2, 0.78, 1, 1))))
                return MarkLayer(rows, cells: ChartCells(colors: ColorScale(0...4_000, colors: heat)), crowding: chart_crowding(handover: SIMD2(8, 64), thinning: 0))
            }
        }
        chart("treemap-of-1024") { stage in try treemap(1_024, on: stage.device) }
        Self(RadialGauge.self, "24-ticks-and-a-glow") { stage in
            let gauge = RadialGauge(
                0.35, width: 0.12, ramp: [.light(SIMD4(0, 1, 1, 1)), .light(SIMD4(0, 0, 1, 1)), .light(SIMD4(0.2, 0, 0.2, 1))], track: .light(SIMD4(0.2, 0.2, 0.2, 0.3)),
                ticks: .init(count: 24, length: 0.05, color: .white), glow: .init(radius: 24, strength: 0.5), margin: 0.05)
            let session = ComputeEffectSession(device: stage.device)
            return { _, graph throws(RenderingError) in try gauge.frame.encode(gauge.layers, into: stage.output, size: stage.canvas, in: linear, session: session, graph: &graph) }
        }.shows(moving: [.timed, .instructions], light: 0.005...1, detail: 1e-3...1, changed: 0.9...1)

        // --- [PICTURES]

        chart("128-cells") { stage in
            var colors = ColorScale(0...1, colors: heat)
            (colors.scale, colors.smoothing) = (colors.scale.banded(into: 8), 0.3)
            let field = try await stage.waves(SIMD2(128, 128))
            return PictureLayer(ChartPicture(field, across: 0...1, up: 0...1), colors: colors, edge: chart_edge(corners: SIMD4(repeating: 2), gap: SIMD2(1, 1), least: .zero))
        }
        let (width, bins) = (256, 512)
        Self(PictureRing.self, "\(bins)-bins-a-column") { stage in
            let columns = try [Float(-80), 0].map { level throws(RenderingError) in try ChartColumn([Float](repeating: level, count: bins), on: stage.device) }
            let committed = CommittedRing(try PictureRing(columns: width, rows: bins, on: stage.device))
            let session = ComputeEffectSession(device: stage.device)
            let frame = ChartFrame(across: ChartAxis(from: 0, to: Double(width)), up: ChartAxis(from: 1, to: Double(bins), transfer: .logarithmic))
            return { step, graph throws(RenderingError) in
                let (next, pass) = try committed.ring.withLock(\.self).appending(columns[step.isMultiple(of: 8) ? 1 : 0])
                try graph.encode(pass)
                graph.onSubmission(of: next.texture) { committed.ring.withLock { ring in ring = next } }
                let picture = ChartPicture(next.texture, across: 0...Double(width), up: -0.5...(Double(bins) - 0.5), columns: next.columns)
                try frame.encode([PictureLayer(picture, colors: ColorScale(-80...0, colors: heat))], into: stage.output, size: stage.canvas, in: linear, session: session, graph: &graph)
            }
        }.shows(light: 0.002...2.5, detail: 1e-4...3, changed: 0.8...1)
        chart("8-points-apart") { stage in
            let flow = FlowField(ChartPicture(try await stage.vortex(), across: 0...1, up: 0...1), second: .down)
            return TrailLayer(flow, time: 0.5, speed: 0.1, spacing: 8, colors: ColorScale(0...1, colors: heat))
        }
        chart("32-steps") { stage in
            let flow = FlowField(ChartPicture(try await stage.vortex(), across: 0...1, up: 0...1), second: .down)
            return StreakLayer(flow, colors: ColorScale(0...1, colors: heat), length: 18, grain: 4, steps: 32)
        }
        Self(ScaledColors(ColorScale(0...1, colors: heat)), "by-light").shows(light: 0.3...2.5, detail: 0.2...4, changed: 0.8...1)
        Self("by-distance") { stage in ScaledColors(ColorScale(0.02...0.52, colors: heat), reading: .distance(to: .texture(stage.photograph(at: 1)), by: .init(reach: 2))) }.shows(
            light: 0.1...3, detail: 1e-3...5, changed: 0.8...1)
    }

    private static func chart<Layer: ChartLayer>(_ regime: String, in frame: ChartFrame = unit, _ layer: @escaping @Sendable (Stage) async throws(any Error) -> Layer) -> Self {
        Self(Layer.self, regime) { stage in
            let (layer, session) = (try await layer(stage), ComputeEffectSession(device: stage.device))
            return { _, graph throws(RenderingError) in try frame.encode([layer], into: stage.output, size: stage.canvas, in: linear, session: session, graph: &graph) }
        }.shows(light: 0.002...2.5, detail: 1e-4...3, changed: 0.8...1)
    }
}
