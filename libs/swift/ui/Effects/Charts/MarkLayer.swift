public import ChartsLayout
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
    public var outline: EffectColor = .light(.zero)
    public var outlineWidth: Float = 0
}

private struct MarkPosition: Sendable {
    let shares: SIMD2<Double>
    let radius: Double
    let turn: Double
    let opacity: Double
    let shape: Int

    static func between(_ old: Self?, _ new: Self?, progress: Double) -> Self? {
        let shown = old == nil ? progress : new == nil ? 1 - progress : 1
        return (old ?? new).flatMap { first -> Self? in
            let last = new ?? first
            let size = first.radius + progress * (last.radius - first.radius)
            let ink = first.opacity + progress * (last.opacity - first.opacity)
            return shown > 0 && size > 0 && ink > 0
                ? Self(
                    shares: first.shares + progress * (last.shares - first.shares), radius: size, turn: first.turn + progress * (last.turn - first.turn), opacity: ink,
                    shape: progress > 0 || old == nil ? last.shape : first.shape) : nil
        }
    }
}

// --- [MARKS]

extension MarkLayer {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let numbers = chart_marks.refusals(of: outlineWidth, at: \.outline_width) + chart_marks.refusals(of: progress, at: \.progress)
        let parts: [[RenderingError.Refusal]] = [rows.refusals, earlier.refusals, shapes.refusals, cells.refusals, crowding.refusals, numbers]
        return Array(parts.joined())
    }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        try RenderingError.require(shapes.allSatisfy { shape in shape.ink <= 0 || atlas?.shapes.contains { $0.tile == shape.tile } == true }, .parameters)
        let binned = try cells.flatMap { cells throws(RenderingError) in try cells.binned(rows, giving: crowding, on: page, graph: &graph) }
        let table = page.table(of: [rows, earlier ?? rows].map { rows in rows.joined() })
        let record = chart_marks(
            frame: page.geometry, page: page.placement, rows: table.rows[0], earlier: table.rows[1], lattice: binned?.lattice ?? chart_lattice(), crowding: crowding,
            outline: outline.sRGB(in: page.context), outline_width: outlineWidth, progress: earlier == nil ? 1 : progress, shapes: UInt32(shapes.count)
        ).held
        let reading: [chart_ink_role: Pass.Plan.Resource?] = [
            .shapes: .array(shapes.map(\.held), accesses: []), .bins: binned.map { binned in .buffer(binned.bins) }, .atlas: atlas.map { .texture($0.texture) }
        ]
        let beneath: [Pass] = binned?.beneath ?? []
        return shapes.isEmpty || table.isEmpty ? beneath : beneath + [page.drawn(unsafe chart_marks_plan, record, by: table, reading: reading)]
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let (geometry, drawn) = (pointer.geometry, rows.joined())
        let cell = try await cells?.hit(rows, by: pointer)
        let hasGivenWay = cells.map { cells in
            let lattice = cells.lattice(on: geometry)
            let joined = Float(lattice.columns / lattice.seen.columns * (lattice.rows / lattice.seen.rows))
            return crowding.share(ofRows: Float(cell?.rows ?? 0) / (lattice.area * joined)) >= 1
        }
        let now = try await drawn.marks(on: pointer)
        let prior = earlier?.joined()
        let before = try await prior?.marks(on: pointer)
        let share = Double(earlier == nil ? 1 : min(max(progress, 0), 1))
        let marked = 0..<(shapes.isEmpty || hasGivenWay == true ? 0 : max(drawn.count ?? 0, prior?.count ?? 0))
        let row = try await pointer.nearest(in: marked) { [shapes, atlas, outlineWidth] row in
            let old = before?(row)
            let new = now(row)
            let point = MarkPosition.between(old, new, progress: share)
            return point.flatMap { point -> Double? in
                let shape = shapes[point.shape % shapes.count]
                let center = geometry.point(across: Float(point.shares.x), up: Float(point.shares.y))
                let offset = CGPoint(x: pointer.place.x - Double(center.x), y: pointer.place.y - Double(center.y))
                return shape.ink > 0
                    ? atlas?.distance(to: shape, at: offset, radius: point.radius, turn: point.turn, outline: Double(outlineWidth), reach: pointer.reach)
                    : max(hypot(Double(offset.x), Double(offset.y)) - point.radius - Double(outlineWidth) / 2, 0)
            }
        }
        return switch row {
        case let row?: try await (now(row) == nil ? prior ?? drawn : drawn).hit(row: row, on: pointer.renderer)
        case nil: cells?.colors == nil ? nil : cell
        }
    }
}

// --- [BARS]

extension BarLayer {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let numbers = chart_bars.refusals(of: outlineWidth, at: \.outline_width) + chart_bars.refusals(of: progress, at: \.progress)
        let shaded = cushions.map { cushions in chart_bars.refusals(of: cushions.ambient, at: \.ambient) } ?? []
        let parts: [[RenderingError.Refusal]] = [rows.refusals, earlier.refusals, edge.refusals, glow.refusals, numbers, shaded]
        return Array(parts.joined())
    }

    public func passes(on page: ChartPage, graph _: inout PassGraph) throws(RenderingError) -> [Pass] {
        let table = page.table(of: [rows, earlier ?? rows].map { rows in rows.joined() })
        let record = chart_bars(
            frame: page.geometry, page: page.placement, rows: table.rows[0], earlier: table.rows[1], edge: edge, light: packed_float3(simd_normalize(cushions?.light ?? SIMD3(0, 0, 1))),
            ambient: cushions?.ambient ?? 1, outline: outline.sRGB(in: page.context), outline_width: outlineWidth, progress: earlier == nil ? 1 : progress, follow: follow, glow: glow
        ).held
        let reading: [chart_ink_role: Pass.Plan.Resource?] = [.cushions: cushions.map { cushions in .array(cushions.rows, accesses: []) }]
        return table.isEmpty ? [] : [page.drawn(unsafe chart_bars_plan, record, by: table, reading: reading)]
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let (geometry, frame, rows) = (pointer.geometry, pointer.frame, rows.joined())
        let (place, opacity) = (try await rows.reader(on: pointer.renderer), try await rows.opacity.reader(on: pointer.renderer))
        let row = try await pointer.nearest(in: 0..<(rows.count ?? 0)) { row in
            opacity(row) > 0 ? place(row).map { low, high in geometry.distance(from: pointer.place, to: SIMD2<Float>(low - frame.origin), SIMD2<Float>(high - frame.origin)) } : nil
        }
        return switch row {
        case let row?: try await rows.hit(row: row, on: pointer.renderer)
        case nil: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartRows {
    fileprivate func marks(on pointer: ChartPointer) async throws(RenderingError) -> @Sendable (Int) -> MarkPosition? {
        let (geometry, origin, renderer) = (pointer.geometry, pointer.frame.origin, pointer.renderer)
        let (place, size, ink) = (try await reader(on: renderer), try await radius.reader(on: renderer), try await opacity.reader(on: renderer))
        let (angle, index) = (try await turn.reader(on: renderer), try await shape.reader(on: renderer))
        return { [count] row in
            row < (count ?? 0)
                ? place(row).map { values, _ in
                    let at = SIMD2<Float>(values - origin)
                    let shares = SIMD2(Double(geometry.across.share(of: at.x)), Double(geometry.up.share(of: at.y)))
                    let figure = Int(exactly: max(index(row) ?? 0, 0).rounded(.towardZero)) ?? 0
                    return MarkPosition(shares: shares, radius: size(row), turn: angle(row), opacity: ink(row), shape: figure)
                } : nil
        }
    }
}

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

extension chart_frame {
    func distance(from place: CGPoint, to values: SIMD2<Float>) -> Double { Double(simd_distance(SIMD2(Float(place.x), Float(place.y)), self.place(across: values.x, up: values.y))) }

    func distance(from place: CGPoint, to low: SIMD2<Float>, _ high: SIMD2<Float>) -> Double {
        let shares = shares(right: Float(place.x), down: Float(place.y))
        let (one, other) = (SIMD2(across.share(of: low.x), up.share(of: low.y)), SIMD2(across.share(of: high.x), up.share(of: high.y)))
        let beside = simd_max(simd_max(simd_min(one, other) - shares, shares - simd_max(one, other)), .zero)
        return Double(simd_length(beside * lengths))
    }
}
