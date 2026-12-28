internal import Algorithms
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Rendering
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorPaint: Sendable {
    @MemberwiseInit(.public) public struct Gradient: Sendable {
        public var stops: [vector_stop]
        public var across: metal_wrap_mode_code = .clamp
        public var interpolation: vector_interpolation = .oklab
    }

    public enum Style: Sendable {
        case solid
        case linear(Gradient)
        case radial(Gradient, focus: SIMD2<Float> = .zero, focusRadius: Float = 0)
        case conic(Gradient, sweep: Float = 1)
        case mesh(points: [vector_mesh_point], columns: Int, smoothness: Float = 0, interpolation: vector_interpolation = .oklab)
        case image(any MTLTexture, across: metal_wrap_mode_code = .transparentBlack, down: metal_wrap_mode_code = .transparentBlack)
    }

    public let tint: SIMD4<Float>
    public let style: Style
    public let frame: metal_packed_float3x2

    public var image: (any MTLTexture)? {
        switch style {
        case .image(let texture, _, _): texture
        case .solid, .linear, .radial, .conic, .mesh: nil
        }
    }

    public init(_ style: Style, tint: SIMD4<Float> = .one, frame: metal_packed_float3x2 = .init(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero))) {
        self.tint = tint
        self.style = style
        self.frame = frame
    }

    public init(_ tint: SIMD4<Float> = .one, image: (any MTLTexture)? = nil) { self.init(image.map { .image($0) } ?? .solid, tint: tint) }

    public static func linear(_ gradient: Gradient, from start: SIMD2<Float>, to end: SIMD2<Float>, tint: SIMD4<Float> = .one) -> Self {
        let along = end - start
        let unit = along / max((along * along).sum(), .leastNormalMagnitude)
        return Self(.linear(gradient), tint: tint, frame: .init(rows: (SIMD2(unit.x, -unit.y), SIMD2(unit.y, unit.x), SIMD2(-(start * unit).sum(), start.x * unit.y - start.y * unit.x))))
    }

    public static func radial(_ gradient: Gradient, center: SIMD2<Float>, radius: Float, focus: SIMD2<Float>? = nil, focusRadius: Float = 0, tint: SIMD4<Float> = .one) -> Self {
        let scale = 1 / max(radius, .leastNormalMagnitude)
        return Self(
            .radial(gradient, focus: ((focus ?? center) - center) * scale, focusRadius: focusRadius * scale), tint: tint, frame: .init(rows: (SIMD2(scale, 0), SIMD2(0, scale), -center * scale)))
    }

    public static func conic(_ gradient: Gradient, center: SIMD2<Float>, angle: Float = 0, sweep: Float = 1, tint: SIMD4<Float> = .one) -> Self {
        let (cosine, sine) = (cos(angle), sin(angle))
        return Self(
            .conic(gradient, sweep: sweep), tint: tint,
            frame: .init(rows: (SIMD2(cosine, -sine), SIMD2(sine, cosine), SIMD2(-(center.x * cosine + center.y * sine), center.x * sine - center.y * cosine))))
    }

    func record(into tables: inout VectorPaintTables) throws(RenderingError) -> vector_paint {
        var record = vector_paint(
            image: .init(), frame: frame, tint: tint, focus: .zero, focus_radius: 0, sweep: 1, smoothness: 0, first: 0, count: 0, columns: 0, across: .transparentBlack, down: .transparentBlack,
            kind: .solid, interpolation: .oklab, source: 0)
        func ramp(_ gradient: Gradient, _ kind: vector_paint_kind) throws(RenderingError) {
            let count = tables.stops.count + gradient.stops.count
            try RenderingError.require(count <= tables.stopCapacity, .capacity(count, limit: tables.stopCapacity))
            try RenderingError.require(gradient.stops.adjacentPairs().allSatisfy { one, next in one.position <= next.position }, .parameters)
            (record.kind, record.first, record.count) = (kind, UInt32(tables.stops.count), UInt32(gradient.stops.count))
            (record.across, record.interpolation) = (gradient.across, gradient.interpolation)
            tables.stops += gradient.stops
        }
        switch style {
        case .solid: ()
        case .linear(let gradient): try ramp(gradient, .linear)
        case .radial(let gradient, let focus, let focusRadius):
            try ramp(gradient, .radial)
            (record.focus, record.focus_radius) = (focus, focusRadius)
        case .conic(let gradient, let sweep):
            try ramp(gradient, .conic)
            record.sweep = min(max(sweep, 0x1p-20), 1)
        case .mesh(let points, let columns, let smoothness, let interpolation):
            let count = tables.meshPoints.count + points.count
            try RenderingError.require(count <= tables.pointCapacity, .capacity(count, limit: tables.pointCapacity))
            let across = UInt32(exactly: columns) ?? 0
            try RenderingError.require(vector_mesh_drawable(UInt32(points.count), across), .parameters)
            (record.kind, record.first, record.count, record.columns) = (.mesh, UInt32(tables.meshPoints.count), UInt32(points.count), across)
            (record.smoothness, record.interpolation) = (smoothness, interpolation)
            tables.meshPoints += points
        case .image(_, let across, let down): (record.kind, record.across, record.down) = (.image, across, down)
        }
        record.source = record.first
        return Pass.attach(record, [(\.image, image)])
    }

    var resolvesMesh: Bool {
        switch style {
        case .mesh(let points, let columns, _, _): !points.isEmpty && vector_mesh_rounds(UInt32(exactly: points.count) ?? 0, UInt32(exactly: columns) ?? 0) == 0
        case .solid, .linear, .radial, .conic, .image: false
        }
    }
}

struct VectorPaintTables {
    let stopCapacity: Int
    let pointCapacity: Int
    var stops: [vector_stop] = []
    var meshPoints: [vector_mesh_point] = []
}
