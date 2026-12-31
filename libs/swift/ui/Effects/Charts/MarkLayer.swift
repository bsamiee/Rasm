internal import Algorithms
public import ChartsLayout
internal import Concurrency
internal import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MarkLayer: ChartLayer {
    @Init(label: "_") public var rows: ChartRows
    public var earlier: ChartRows? = nil
    public var progress: Float = 1
    public var shapes: [chart_shape] = [.disk]
    public var atlas: MarkAtlas? = nil
    public var cells: ChartCells? = nil
    public var crowding: chart_crowding = chart_crowding()
    public var outline: EffectColor = .light(.zero)
    public var outlineWidth: Float = 0
}

@MemberwiseInit(.public) public struct BarLayer: ChartLayer {
    @MemberwiseInit(.public) public struct Cushions: Equatable, Sendable {
        @Init(label: "_") public var rows: [chart_cushion]
        public var light: SIMD3<Float> = SIMD3(0.09, 0.19, 0.98)
        public var ambient: Float = 0.3
    }

    @Init(label: "_") public var rows: ChartRows
    public var earlier: ChartRows? = nil
    public var progress: Float = 1
    public var follow: chart_follow = .row
    public var cushions: Cushions? = nil
    public var edge: chart_edge = chart_edge()
    public var glow: chart_glow = chart_glow()
    public var reach: Double? = nil
    public var outline: EffectColor = .light(.zero)
    public var outlineWidth: Float = 0
}

private struct MarkPosition: Sendable {
    let shares: SIMD4<Float>
    let look: SIMD4<Float>
    let shape: Int
    let hit: ChartHit

    var radius: Float { look.x }
    var turn: Float { look.y }

    static func between(_ old: Self?, _ new: Self?, progress: Float) -> Self? {
        (old ?? new).flatMap { first in
            let last = new ?? first
            var look = first.look + progress * (last.look - first.look)
            look.z = min(look.z, 1) * (old == nil ? progress : new == nil ? 1 - progress : 1)
            return look.x > 0 && look.z > 0 ? Self(shares: first.shares + progress * (last.shares - first.shares), look: look, shape: progress > 0 ? last.shape : first.shape, hit: last.hit) : nil
        }
    }

    func distance(_ signed: Float, outline: Float) -> Double? {
        let rim = look.w > 0 ? signed - outline / 2 : outline > 0 ? abs(signed) - outline / 2 : .infinity
        return rim.isFinite ? Double(max(rim, 0)) : nil
    }
}

// --- [MARKS]

extension MarkLayer {
    public var authoredColors: [EffectColor] { rows.authoredColors + (earlier?.authoredColors ?? []) + (cells?.authoredColors ?? []) + [outline] }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let numbers = chart_marks.refusals(of: outlineWidth, at: \.outline_width) + chart_marks.refusals(of: progress, at: \.progress)
        let layers: [RenderingError.Refusal] = rows.refusals + earlier.refusals + shapes.refusals
        return layers + cells.refusals + crowding.refusals + numbers
    }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        try RenderingError.require(shapes.allSatisfy { shape in shape.ink <= 0 || atlas?.shapes.contains { $0.tile == shape.tile } == true }, .parameters)
        let binned = try cells.flatMap { cells throws(RenderingError) in try cells.binned(rows, giving: crowding, on: page, graph: &graph) }
        let reading: [chart_ink_role: Pass.Plan.Resource?] = [
            .shapes: .array(shapes.map(\.held), accesses: []), .bins: binned.map { binned in .buffer(binned.bins) }, .atlas: atlas.map { .texture($0.texture) }
        ]
        let marked = try (shapes.isEmpty ? [] : rows.spans(since: earlier)).map { span throws(RenderingError) -> Pass in
            let table = try page.frame.table(of: [span.current, span.earlier], in: page.context)
            let record = chart_marks(
                frame: page.geometry, page: page.placement, rows: table.rows[0], earlier: table.rows[1], lattice: binned?.lattice ?? chart_lattice(),
                crowding: binned == nil ? chart_crowding() : crowding, outline: outline.sRGB(in: page.context), outline_width: outlineWidth, progress: earlier == nil ? 1 : progress,
                shapes: UInt32(shapes.count)
            ).held
            return page.drawn(unsafe chart_marks_plan, record, by: table, reading: reading)
        }
        return (binned?.beneath ?? []) + marked
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let (geometry, shapes, place) = (pointer.geometry, shapes.map(\.held), SIMD2(Float(pointer.place.x), Float(pointer.place.y)))
        let width = outline.sRGB(in: pointer.context).w > 0 ? max(outlineWidth, 0) : 0
        let counted = try await cells?.counted(rows, giving: crowding, by: pointer)
        let marked =
            try await shapes.isEmpty
            ? nil
            : rows.hit(since: earlier, progress: progress, by: pointer) { [atlas] point in
                let (shape, center) = (shapes[point.shape % shapes.count], SIMD2<Float>(geometry.point(across: point.shares.x, up: point.shares.y)))
                let isHidden = counted?.givesWay(to: SIMD2<Float>(geometry.values(right: center.x, down: center.y))) == true
                let away =
                    shape.ink > 0
                    ? atlas?.distance(
                        to: shape, at: CGPoint(x: Double(place.x - center.x), y: Double(place.y - center.y)), radius: Double(point.radius), turn: Double(point.turn), outline: Double(width),
                        reach: pointer.reach, isFilled: point.look.w > 0) : point.distance(shape.distance(at: place - center, radius: point.radius, turned: point.turn), outline: width)
                return isHidden ? nil : away
            }
        return marked ?? counted?.hit
    }
}

// --- [BARS]

extension BarLayer {
    public var authoredColors: [EffectColor] { rows.authoredColors + (earlier?.authoredColors ?? []) + [outline] }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let numbers = chart_bars.refusals(of: outlineWidth, at: \.outline_width) + chart_bars.refusals(of: progress, at: \.progress)
        let layers: [RenderingError.Refusal] = rows.refusals + earlier.refusals + edge.refusals
        return layers + glow.refusals + numbers + chart_bars.refusals(of: cushions?.ambient ?? 1, at: \.ambient)
    }

    public func passes(on page: ChartPage, graph _: inout PassGraph) throws(RenderingError) -> [Pass] { try drawn(on: page) }

    func drawn(on page: ChartPage, over summary: Pass.Plan.Resource? = nil) throws(RenderingError) -> [Pass] {
        let spans = rows.spans(since: earlier)
        let ends = spans.map { span in max(span.current.range.count, span.earlier.range.count) }.reductions(0, +)
        try RenderingError.require(cushions.map { cushions in cushions.rows.count >= ends.last ?? 0 } ?? true, .parameters)
        return try zip(spans, ends.adjacentPairs()).map { span, bars throws(RenderingError) -> Pass in
            let table = try page.frame.table(of: [span.current, span.earlier], in: page.context)
            let record = chart_bars(
                frame: page.geometry, page: page.placement, rows: table.rows[0], earlier: table.rows[1], edge: edge, light: packed_float3(simd_normalize(cushions?.light ?? SIMD3(0, 0, 1))),
                ambient: cushions?.ambient ?? 1, outline: outline.sRGB(in: page.context), outline_width: outlineWidth, progress: earlier == nil ? 1 : progress, follow: follow, glow: glow
            ).held
            let shaded = cushions.map { cushions in Pass.Plan.Resource.array(Array(cushions.rows[bars.0..<bars.1]), accesses: []) }
            return page.drawn(unsafe chart_bars_plan, record, by: table, reading: [.cushions: shaded, .buckets: summary])
        }
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? { try await hit(by: pointer, isClipped: false) }

    func hit(by pointer: ChartPointer, isClipped: Bool) async throws(RenderingError) -> ChartHit? {
        let (pointer, geometry, edge) = (pointer.holding(pointer.frame, reach: reach), pointer.geometry, edge.held)
        let width = outline.sRGB(in: pointer.context).w > 0 ? max(outlineWidth, 0) : 0
        return try await rows.hit(since: earlier, progress: progress, by: pointer, follow: follow, isClipped: isClipped) { point in
            let interval = chart_interval(low: point.shares.lowHalf, high: point.shares.highHalf)
            return point.distance(geometry.distance(right: Float(pointer.place.x), down: Float(pointer.place.y), to: interval, edge: edge), outline: width)
        }
    }
}

// --- [READING]

extension ChartRows {
    fileprivate func hit(
        since earlier: Self?, progress: Float, by pointer: ChartPointer, follow: chart_follow? = nil, isClipped: Bool = false, measuring away: @escaping @Sendable (MarkPosition) -> Double?
    ) async throws(RenderingError) -> ChartHit? {
        let progress = earlier == nil ? 1 : min(max(progress, 0), 1)
        let found = try await spans(since: earlier).concurrentMap { span async throws(RenderingError) -> (away: Double, hit: ChartHit)? in
            let now = try await span.current.marks(by: pointer, follow: follow, isClipped: isClipped)
            let prior = try await progress < 1 ? span.earlier.marks(by: pointer, follow: follow, isClipped: isClipped) : nil
            @Sendable func place(_ row: Int) -> MarkPosition? { MarkPosition.between(prior?(row), now(row), progress: progress) }
            let row = try await pointer.nearest(in: 0..<max(span.current.range.count, span.earlier.range.count)) { row in place(row).flatMap(away) }
            return row.flatMap(place).flatMap { place in away(place).map { away in (away, place.hit) } }
        }
        return found.compactMap(\.self).min { one, other in (one.away, -one.hit.row) < (other.away, -other.hit.row) }?.hit
    }

    private func marks(by pointer: ChartPointer, follow: chart_follow?, isClipped: Bool) async throws(RenderingError) -> @Sendable (Int) -> MarkPosition? {
        let (range, geometry, origin, isMark) = (range, pointer.geometry, pointer.frame.origin, follow == nil)
        let (place, alpha) = (try await reader(by: pointer), try await alpha(by: pointer, follow: follow))
        let (opacity, radius, turn) = (try await opacity.reader(by: pointer), try await radius.reader(by: pointer), try await turn.reader(by: pointer))
        let (figure, measure) = (try await shape.reader(using: pointer.ring), try await color.column.reader(using: pointer.ring))
        let isMeasured = color.column.count != nil
        @Sendable func shares(_ low: SIMD2<Float>, _ high: SIMD2<Float>) -> SIMD4<Float> {
            let up = isClipped ? SIMD2<Float>(geometry.heights(from: low.y, to: high.y)) : SIMD2(chart_value_share(geometry.up, low.y), chart_value_share(geometry.up, high.y))
            return SIMD4(chart_value_share(geometry.across, low.x), up.x, chart_value_share(geometry.across, high.x), up.y)
        }
        return { row in
            place(row).flatMap { low, high in
                let shares = shares(SIMD2<Float>(low), SIMD2<Float>(high))
                let (first, last, angle) = (pointwiseMin(low, high) + origin, pointwiseMax(low, high) + origin, turn(row)?.x ?? 0)
                let look = SIMD4(isMark ? radius(row)?.x ?? 0 : 1, angle, opacity(row)?.x ?? 0, alpha(row, Float(high.y - low.y)))
                let hit = ChartHit(row: range.lowerBound + row, across: first.x...last.x, up: first.y...last.y, value: isMeasured ? measure(row) : nil, turn: isMark ? .radians(Double(angle)) : nil)
                return shares.x.isFinite && shares.y.isFinite && shares.z.isFinite && shares.w.isFinite
                    ? MarkPosition(shares: shares, look: look, shape: Int(exactly: max(figure(row) ?? 0, 0).rounded(.towardZero)) ?? 0, hit: hit) : nil
            }
        }
    }

    private func alpha(by pointer: ChartPointer, follow: chart_follow?) async throws(RenderingError) -> @Sendable (_ row: Int, _ rise: Float) -> Float {
        let (geometry, scale) = (pointer.geometry, color.scale)
        func constant(_ axis: shading_value_scale, _ share: Float) -> @Sendable (Int, Float) -> Float {
            let alpha = scale.map { scale in scale.answer(in: pointer.context, from: axis)(share)?.w ?? 0 } ?? 1
            return { _, _ in alpha }
        }
        let shares = geometry.shares(right: Float(pointer.place.x), down: Float(pointer.place.y))
        switch follow {
        case .across?: return constant(geometry.across, shares.x)
        case .up?: return constant(geometry.up, shares.y)
        case .rise?:
            let answer = scale?.answer(in: pointer.context)
            return { _, rise in answer.map { answer in answer(rise)?.w ?? 0 } ?? rise }
        case .row?, nil:
            let ink = try await color.reader(by: pointer)
            return { row, _ in ink(row)?.w ?? 0 }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension chart_shape {
    public static let disk = polygon(0)
    public static let square = polygon(4, turn: .degrees(45))
    public static let diamond = polygon(4)
    public static let triangle = polygon(3)
    public static let plus = Self(corners: 0, inset: 0, roundness: 0, arm: 0.3, aspect: 1, turn: 0, tile: .zero, ink: 0)
    public static let cross = Self(corners: 0, inset: 0, roundness: 0, arm: 0.3, aspect: 1, turn: .pi / 4, tile: .zero, ink: 0)

    public static func polygon(_ corners: Int, inset: Float = 0, roundness: Float = 0, turn: Angle = .zero) -> Self {
        Self(corners: Float(corners), inset: inset, roundness: roundness, arm: 0, aspect: 1, turn: Float(turn.radians), tile: .zero, ink: 0)
    }
}
