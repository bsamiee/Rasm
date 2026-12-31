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
        let waves: KeyValuePairs<String, ChartAxis> = ["bars": running.up, "shifted-bars": ChartAxis(from: 4_096, to: 4_097)]
        waves.map { name, up in
            chart("\(name)-of-\(samples)", in: ChartFrame(across: running.across, up: up)) { stage in
                let values = (0..<samples).map { index -> Float in
                    let place = Float(index)
                    return up == running.up ? sin(0.015 * place) * (0.4 + 0.5 * abs(cos(0.002 * place))) : Float(up.lowest) + (index.isMultiple(of: 2) ? 0.25 : 0.75)
                }
                return WaveformLayer(try ChartColumn(values, on: stage.device), playhead: 0.35, played: .light(SIMD4(0.25, 0.85, 0.55, 1)), remaining: .light(SIMD4(0.45, 0.48, 0.54, 0.7)))
            }
        }
        let stillLines = { @Sendable (device: any MTLDevice) throws(RenderingError) -> [SeriesLayer.Line] in
            try (1..<lineCount).map { line throws(RenderingError) in
                let middle = (2 / Float(lineCount)) * Float(line) - 1
                let values = (0..<(2 * samples)).map { index in middle + 0.02 * sin(0.003 * Float(index)) }
                return SeriesLayer.Line(try ChartColumn(values, on: device), width: 3, medium: .chalk, color: .light(SIMD4(0.9, 0.9, 0.85, 1)))
            }
        }
        let axis = ChartAxis(from: -1.1, to: 1.1)
        let period = Double(samples) / 63
        let chalk = Self(passes: SeriesLayer.self, "\(lineCount)-lines-in-chalk-1-live") { stage in
            let still = try stillLines(stage.device)
            let turn = 2 * Double.pi / period
            let wave = (0..<samples).map { index in Float(-1 + 0.02 * sin(turn * Double(index))) }
            let batches = (0..<(samples / batch)).map { index in Array(wave[(index * batch)..<((index + 1) * batch)]) }
            let (signal, session) = (try ChartSignal<Float>(keeping: samples, on: stage.device), ComputeEffectSession(device: stage.device))
            try signal.append(wave)
            return { step throws(RenderingError) in
                let column = try signal.append(batches[step % batches.count])
                let start = Double(batch * (step + 1) % samples)
                let live = SeriesLayer.Line(column, across: .rows.shifted(by: start - Double(column.firstRow)), width: 3, medium: .chalk, color: .light(SIMD4(1, 0.8, 0.3, 1)))
                let shown = ChartFrame(across: ChartAxis(from: start, to: start + Double(samples)), up: axis)
                let layer = SeriesLayer([live] + still)
                return [.recorded("SeriesLayer") { graph throws(RenderingError) in try shown.encode([layer], into: stage.output, size: stage.canvas, in: linear, session: session, graph: &graph) }]
            }
        }
        chalk.shows(moving: [.timed, .instructions], light: 0.002...2.5, detail: 1e-4...3, changed: 0.8...1) { stage, picture, step in
            func visible(_ picture: Raster<SIMD4<Float16>>, after number: Int) -> Bool {
                let start = Double(batch * number)
                let nearest = ((start + Double(samples) / 2) / period - 0.25).rounded()
                let x = Int(((nearest + 0.25) * period - start) * Double(picture.width) / Double(samples))
                let scale = Double(picture.height) / (axis.highest - axis.lowest)
                let y = Int((axis.highest + 0.98) * scale)
                let mean = Int((axis.highest + 1) * scale)
                return picture[x, mean].w == 0
                    && ((x - 1)...(x + 1)).contains { column in
                        let ink = picture[column, y]
                        return ink.w > 0 && ink.x > ink.z
                    }
            }
            let draw = try await chalk.prepare(stage)
            let wrap = samples / batch
            try (0..<(wrap - 2)).forEach { step in _ = try draw(step) }
            func replay(_ number: Int) async throws(any Error) -> Bool {
                let renderer = number == wrap ? try Renderer(device: stage.device) : stage.renderer
                let passes = try draw(number - 1)
                _ = try await renderer.run(number == wrap ? passes + passes : passes, bundle: EffectLibrary.bundle)
                return try await visible(renderer.reading(stage.output), after: number)
            }
            let observations = try await [replay(wrap - 1), replay(wrap), replay(wrap + 1)]
            return visible(picture, after: step + 1) && observations.allSatisfy { $0 }
        }
        let broken = ChartFrame(across: running.across, up: axis)
        let storage: KeyValuePairs<String, Bool> = ["shared": false, "private": true]
        storage.map { name, isPrivate in
            chart("\(lineCount)-lines-in-chalk-broken-\(name)", in: broken) { stage in
                let split = samples / 2 + samples / (2 * stage.size.x)
                let values = (0..<samples).map { index -> Float in index == split ? .nan : index < split ? -1.02 : -0.98 }
                func uploaded() async throws(any Error) -> ChartColumn {
                    let source = try stage.device.buffer(values)
                    let target =
                        switch stage.device.makeBuffer(length: source.length, options: .storageModePrivate) {
                        case let buffer?: buffer
                        case nil: throw AllocationError.buffer(bytes: source.length)
                        }
                    _ = try await stage.renderer.run([.copy(from: source, to: target, size: source.length)])
                    return try ChartColumn(target, of: Float.self, count: samples)
                }
                let column = isPrivate ? try await uploaded() : try ChartColumn(values, on: stage.device)
                let line = SeriesLayer.Line(column, width: 3, medium: .chalk, color: .light(SIMD4(1, 0.8, 0.3, 1)))
                return try SeriesLayer([line] + stillLines(stage.device))
            }.shows(moving: [.timed, .instructions]) { _, picture, _ in
                let x = picture.width / 2
                let scale = Double(picture.height) / (axis.highest - axis.lowest)
                func alpha(_ level: Double) -> Float16 { picture[x, Int((axis.highest - level) * scale)].w }
                return alpha(-1.02) > 0 && alpha(-0.98) > 0 && alpha(-1) == 0
            }
        }

        // --- [MARKS]

        chart("\(samples)-points") { stage in try MarkLayer(scattered(samples, on: stage.device), shapes: [], cells: ChartCells(colors: ColorScale(0...16, colors: heat))) }
        let marks = 16_384
        chart("\(marks)-marks") { stage in
            var rows = try scattered(marks, on: stage.device)
            let kinds = try ChartColumn((0..<marks).map { index in UInt8(index % heat.count) }, on: stage.device)
            (rows.radius, rows.color) = (.number(4), .colors(kinds, of: heat.map { color in EffectColor.light(color) }))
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
        let (width, bins, interval) = (256, 512, 8)
        let history = { @Sendable (width: Int) in
            Self(PictureRing.self, "\(bins)-bins-a-column") { stage in
                let columns = try [Float(-80), 0].map { level throws(RenderingError) in try ChartColumn([Float](repeating: level, count: bins), on: stage.device) }
                let committed = CommittedRing(try PictureRing(columns: width, rows: bins, on: stage.device))
                let session = ComputeEffectSession(device: stage.device)
                let frame = ChartFrame(across: ChartAxis(from: 0, to: Double(width)), up: ChartAxis(from: 1, to: Double(bins), transfer: .logarithmic))
                let colors = ColorScale(-80...0, colors: heat)
                return { step, graph throws(RenderingError) in
                    let column = columns[step.isMultiple(of: interval) ? 1 : 0]
                    let (next, pass) = try committed.ring.withLock { ring throws(RenderingError) in try ring.appending(column) }
                    try graph.encode(pass)
                    graph.onSubmission(of: next.texture) { committed.ring.withLock { ring in ring = next } }
                    let picture = ChartPicture(next.texture, across: 0...Double(width), up: -0.5...(Double(bins) - 0.5), columns: next.columns, revision: next.revision)
                    try frame.encode([PictureLayer(picture, colors: colors)], into: stage.output, size: stage.canvas, in: linear, session: session, graph: &graph)
                }
            }
        }
        history(width).shows(light: 0.002...2.5, detail: 1e-4...3, changed: 0.8...1) { stage, picture, step in
            func ordered(_ picture: Raster<SIMD4<Float16>>, _ steps: ClosedRange<Int>) -> Bool {
                steps.allSatisfy { number in
                    let x = (2 * (number - steps.lowerBound) + 1) * picture.width / (2 * steps.count)
                    let pixel = picture[x, picture.height / 2]
                    return pixel.w > 0 && (pixel.x > pixel.z) == number.isMultiple(of: interval)
                }
            }
            let draw = try await history(2).prepare(stage)
            _ = try await stage.renderer.run(draw(interval - 1), bundle: EffectLibrary.bundle)
            let discard = Pass.recorded("Discard") { _ throws(RenderingError) in throw .unmet(.requiredInput) }
            let discarded = await Result { () async throws(RenderingError) in try await stage.renderer.run(draw(interval) + [discard], bundle: EffectLibrary.bundle) }
            let refused =
                switch discarded {
                case .failure(.unmet(.requiredInput)): true
                case .failure(let error): throw error
                case .success: false
                }
            func shows(_ steps: ClosedRange<Int>) async throws(any Error) -> Bool {
                _ = try await stage.renderer.run(draw(steps.upperBound), bundle: EffectLibrary.bundle)
                return try await ordered(stage.renderer.reading(stage.output), steps)
            }
            let observed = try await [shows((interval - 1)...interval), shows(interval...(interval + 1))]
            return refused && ordered(picture, max(0, step + 1 - width)...step) && observed.allSatisfy { $0 }
        }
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
