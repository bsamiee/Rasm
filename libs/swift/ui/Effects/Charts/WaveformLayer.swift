internal import Algorithms
internal import ChartsLayout
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WaveformLayer: ChartLayer {
    @Init(label: "_") public var samples: ChartColumn
    public var bar: Double = 3
    public var gap: Double = 1
    public var playhead: Float = 0
    public var played: EffectColor
    public var remaining: EffectColor
    public var contrast: Float = 0.35
}

extension WaveformLayer {
    public var authoredColors: [EffectColor] { [played, remaining] }

    private var isDrawable: Bool { bar >= 0 && gap >= 0 && Float(bar + gap).isNormal && (0...1).contains(playhead) && (0...1).contains(contrast) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        isDrawable ? [] : [.init(.invalid, stating: "Waveform bars need a positive finite pitch and playhead and contrast between zero and one")]
    }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        switch try window(on: page.frame, over: page.geometry) {
        case let window?:
            let (buckets, stride) = (try graph.buffer(of: UInt8.self, count: window.plan.size(count: 1, role: .waveform), label: "Chart.Waveform"), MemoryLayout<chart_bucket>.stride)
            let summary = Pass.Plan.Resource.buffer(buckets, offset: stride * window.shown.lowerBound, length: stride * window.shown.count)
            try graph.encode(window.reduction(in: page.context, on: page.frame, over: page.geometry, into: buckets))
            return try bars(over: window, in: buckets, on: page.frame, pixel: page.pixelSize, in: page.context).map { bar, frame throws(RenderingError) -> [Pass] in
                try bar.drawn(on: page.holding(frame), over: summary)
            }.flatMap(\.self)
        case nil: return []
        }
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        switch try window(on: pointer.frame, over: pointer.geometry) {
        case let window?:
            let buckets = try await pointer.filled(window.plan.size(count: 1, role: .waveform), of: UInt8.self) { buckets, graph throws(RenderingError) in
                try graph.encode(window.reduction(in: pointer.context, on: pointer.frame, over: pointer.geometry, into: buckets))
            }
            let drawn = try bars(over: window, in: buckets, on: pointer.frame, pixel: pointer.pixelSize, in: pointer.context)
            let touched = try await drawn.concurrentMap { bar, frame async throws(RenderingError) in try await bar.hit(by: pointer.holding(frame), isClipped: true) }
            let frame = pointer.geometry
            let share = frame.shares(right: Float(pointer.place.x), down: Float(pointer.place.y)).x
            let row = try touched.reversed().firstNonNil(\.self).flatMap { hit throws(RenderingError) -> Int? in
                let slot = window.shown.lowerBound + hit.row
                let bucket = try unsafe buckets.withRows(of: chart_bucket.self, offset: slot * MemoryLayout<chart_bucket>.stride, count: 1) { $0[0] }
                let edge = window.plan.first + Float(slot)
                return [bucket.first, bucket.least, bucket.most, bucket.last].compactMap { sample -> (row: Int, away: Float)? in
                    let position = frame.across.coordinate(of: sample.across) / window.plan.size
                    let away = abs(chart_frame.share(on: frame.across, of: sample.across) - share)
                    return sample.up.isFinite && Int(sample.row) < window.rows.range.count && (edge..<(edge + 1)).contains(position) && away.isFinite ? (Int(sample.row), away) : nil
                }.min { one, other in (one.away, other.row) < (other.away, one.row) }?.row
            }
            switch row {
            case nil: return nil
            case let row?:
                let at = window.rows.range.lowerBound + row
                return try await ChartHit(row: at, across: Double(at), up: window.rows.up.offset(at: row, from: 0, using: pointer.ring))
            }
        case nil: return nil
        }
    }
}

extension WaveformLayer {
    private struct Window {
        let rows: ChartRows
        let plan: chart_buckets
        let across: shading_value_scale
        let shown: Range<Int>
        let start: Double

        func reduction(in context: EffectContext, on frame: ChartFrame, over geometry: chart_frame, into buckets: any MTLBuffer) throws(RenderingError) -> Pass.Plan {
            let table = try frame.table(of: [rows], in: context)
            let record = table.rows[0].with { record in record.up_end = rows.up.measured() }
            return Pass.Plan(
                unsafe chart_series_plan, chart_series_drawing(frame: geometry, buckets: plan, count: 1), size: .one, reading: [chart_series_role.rows: .array([record], accesses: table.reads)],
                writing: [.waveform: .buffer(buckets)], library: EffectLibrary.planLibrary)
        }
    }

    private func window(on frame: ChartFrame, over geometry: chart_frame) throws(RenderingError) -> Window? {
        let (scale, pitch, rows) = (geometry.across, Float(bar + gap), ChartRows(up: samples).joined())
        try RenderingError.require(isDrawable, .parameters)
        let plan = chart_buckets(over: geometry, page: pitch, most: chart_most_buckets, from: frame.across.origin)
        try RenderingError.require(plan.count > 0, .parameters)
        func bucket(_ value: Float) -> Float { scale.coordinate(of: value) / plan.size - plan.first }
        let (middle, half) = (Int(plan.count / 2), geometry.lengths.x / pitch / 2)
        let isBent = (scale.middle - scale.lowest) * (scale.middle - scale.highest) < 0
        let across = shading_value_scale(from: bucket(scale.lowest), to: bucket(scale.highest)).with { local in local.middle = isBent ? bucket(scale.middle) : local.middle }
        let row = Int(exactly: frame.across.lowest).flatMap { row in rows.range.contains(row) ? row : nil }
        return scale.lowest == scale.highest
            ? row.map { row in Window(rows: rows.sliced(to: row..<(row + 1)), plan: plan, across: shading_value_scale(from: -half, to: half), shown: middle..<(middle + 1), start: -0.5) }
            : Window(rows: rows, plan: plan, across: across, shown: 0..<Int(plan.count), start: 0)
    }

    private func bars(over window: Window, in buckets: any MTLBuffer, on frame: ChartFrame, pixel: CGSize, in context: EffectContext) throws(RenderingError) -> [(bar: BarLayer, frame: ChartFrame)] {
        func column(_ member: PartialKeyPath<chart_bucket>) throws(RenderingError) -> ChartColumn {
            try ChartColumn(buckets, member: member, count: window.shown.count, first: window.shown.lowerBound)
        }
        let (origin, head, quiet) = (frame.up.origin, playhead, 1 - contrast)
        let (past, ahead) = (played.sRGB(in: context), remaining.sRGB(in: context))
        func layer(from low: ChartColumn, to high: ChartColumn, colored colors: (SIMD4<Float>) -> SIMD4<Float>) -> BarLayer {
            let ends: [(share: Float, color: SIMD4<Float>)] = [(0, past), (head, past), (head, ahead), (1, ahead)]
            let stops = ends.map { end in ColorScale.Stop(share: end.share, color: .light(colors(end.color))) }
            let start = ChartColumn.rows.shifted(by: window.start)
            let rows = ChartRows(
                across: start, up: low, acrossEnd: start.shifted(by: 1), upEnd: high, color: ChartChannel(.number(0), on: ColorScale(scale: window.across, stops: stops, blend: .linear)))
            return BarLayer(rows, follow: .across, edge: chart_edge(corners: SIMD4(repeating: Float(bar) / 2), gap: SIMD2(Float(gap), 0), least: SIMD2(0, Float(pixel.height))))
        }
        func loud(_ color: SIMD4<Float>) -> SIMD4<Float> {
            let open: Float = 1 - color.w * quiet
            return color.faded(by: open > 0 ? (1 - quiet) / open : 0)
        }
        func lying(on up: shading_value_scale) -> ChartFrame { ChartFrame(across: ChartAxis(window.across), up: ChartAxis(up), layout: frame.layout) }
        let (scale, level) = (frame.up.scale, try column(\.root_mean_square))
        let turned = scale.with { scale in (scale.lowest, scale.highest, scale.middle) = (-scale.lowest, -scale.highest, -scale.middle) }
        return [
            (layer(from: try column(\.least.up), to: try column(\.most.up)) { color in color.faded(by: quiet) }, lying(on: scale)),
            (layer(from: .number(-origin), to: level.shifted(by: abs(origin) - origin), colored: loud), lying(on: scale)),
            (layer(from: .number(origin), to: level.shifted(by: abs(origin) + origin), colored: loud), lying(on: turned))
        ]
    }
}
