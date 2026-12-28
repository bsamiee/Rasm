internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
internal import Rendering
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorPaint: Sendable {
    @MemberwiseInit(.public) public struct Gradient: Sendable {
        public var stops: [vector_stop]
        public var across: shading_texture_wrap = .clamp
        public var mixing: shading_color_mixing = .oklab
        public var smoothness: Float = 0
    }

    public enum Style: Sendable {
        case solid
        case linear(Gradient)
        case radial(Gradient, focalPoint: SIMD2<Float> = .zero, focalRadius: Float = 0)
        case conic(Gradient, sweep: Float = 1)
        case mesh(points: [vector_mesh_point], columns: Int, smoothness: Float = 0, mixing: shading_color_mixing = .oklab)
        case freeform(sites: [vector_color_site], mixing: shading_color_mixing = .oklab)
        case image(any MTLTexture, across: shading_texture_wrap = .transparent_black, down: shading_texture_wrap = .transparent_black)
    }

    public var tint: SIMD4<Float>
    public var style: Style
    public var frame: packed_float3x2
    public var laterInks: [VectorPaint]

    public var image: (any MTLTexture)? {
        switch style {
        case .image(let texture, _, _): texture
        case .solid, .linear, .radial, .conic, .mesh, .freeform: nil
        }
    }

    public init(_ style: Style, tint: SIMD4<Float> = .one, frame: packed_float3x2 = .unplaced, laterInks: [VectorPaint] = []) {
        self.tint = tint
        self.style = style
        self.frame = frame
        self.laterInks = laterInks
    }

    public init(_ tint: SIMD4<Float> = .one, image: (any MTLTexture)? = nil, laterInks: [VectorPaint] = []) { self.init(image.map { .image($0) } ?? .solid, tint: tint, laterInks: laterInks) }

    public static func linear(_ gradient: Gradient, from start: SIMD2<Float>, to end: SIMD2<Float>, tint: SIMD4<Float> = .one) -> Self {
        let along = end - start
        let unit = along / max((along * along).sum(), .leastNormalMagnitude)
        return Self(.linear(gradient), tint: tint, frame: .init(rows: (SIMD2(unit.x, -unit.y), SIMD2(unit.y, unit.x), SIMD2(-(start * unit).sum(), start.x * unit.y - start.y * unit.x))))
    }

    public static func radial(_ gradient: Gradient, center: SIMD2<Float>, radius: Float, focalPoint: SIMD2<Float>? = nil, focalRadius: Float = 0, tint: SIMD4<Float> = .one) -> Self {
        let scale = 1 / max(radius, .leastNormalMagnitude)
        return Self(
            .radial(gradient, focalPoint: ((focalPoint ?? center) - center) * scale, focalRadius: focalRadius * scale), tint: tint,
            frame: .init(rows: (SIMD2(scale, 0), SIMD2(0, scale), -center * scale)))
    }

    public static func conic(_ gradient: Gradient, center: SIMD2<Float>, angle: Float = 0, sweep: Float = 1, tint: SIMD4<Float> = .one) -> Self {
        let (cosine, sine) = (cos(angle), sin(angle))
        return Self(
            .conic(gradient, sweep: sweep), tint: tint,
            frame: .init(rows: (SIMD2(cosine, -sine), SIMD2(sine, cosine), SIMD2(-(center.x * cosine + center.y * sine), center.x * sine - center.y * cosine))))
    }

    func record(into tables: inout VectorPaintTables) -> vector_paint {
        var record = vector_paint()
        (record.frame, record.tint, record.sweep) = (frame, tint, 1)
        func ramp(_ gradient: Gradient, _ kind: vector_paint_kind) {
            (record.kind, record.first, record.count) = (kind, UInt32(tables.stops.count), UInt32(gradient.stops.count))
            (record.across, record.mixing, record.smoothness) = (gradient.across, gradient.mixing, gradient.smoothness)
            tables.stops += gradient.stops
        }
        switch style {
        case .solid: ()
        case .linear(let gradient): ramp(gradient, .linear)
        case .radial(let gradient, let focalPoint, let focalRadius):
            ramp(gradient, .radial)
            (record.focal_point, record.focal_radius) = (focalPoint, focalRadius)
        case .conic(let gradient, let sweep):
            ramp(gradient, .conic)
            record.sweep = min(max(sweep, 0x1p-20), 1)
        case .mesh(let points, let columns, let smoothness, let mixing):
            (record.kind, record.first, record.count, record.columns) = (.mesh, UInt32(tables.meshPoints.count), UInt32(points.count), UInt16(clamping: columns))
            (record.smoothness, record.mixing) = (smoothness, mixing)
            tables.meshPoints += points
        case .freeform(let sites, let mixing):
            (record.kind, record.first, record.count, record.mixing) = (.freeform, UInt32(tables.sites.count), UInt32(sites.count), mixing)
            tables.sites += sites
        case .image(_, let across, let down): (record.kind, record.across, record.down) = (.image, across, down)
        }
        return Pass.attach(record, [(\.image, image)])
    }
}

struct VectorPaintTables {
    var stops: [vector_stop] = []
    var meshPoints: [vector_mesh_point] = []
    var sites: [vector_color_site] = []
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension vector_color_site {
    public init(_ color: SIMD4<Float>, at start: SIMD2<Float>, to end: SIMD2<Float>? = nil, endColor: SIMD4<Float>? = nil, spread: Float = 1) {
        self.init(start: start, end: end ?? start, color: color, end_color: endColor ?? color, spread: spread)
    }
}

extension packed_float3x2 { public static var unplaced: Self { Self(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero)) } }
