internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorPaint: Sendable {
    @MemberwiseInit(.public) public struct Gradient: Sendable {
        public var stops: [vector_stop]
        public var across: shading_texture_wrap = .clamp
        public var mixing: shading_color_mixing = .oklab
        public var smoothness: Float = 0

        public func ramp(in encoding: shading_color_encoding = .init()) -> [vector_ramp_stop] {
            unsafe stops.isEmpty
                ? []
                : Array(unsafeUninitializedCapacity: stops.count) { ramp, count in
                    unsafe vector_ramp_write(stops, stops.count, encoding, mixing, smoothness, ramp.baseAddress.unsafelyUnwrapped)
                    count = stops.count
                }
        }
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

    @Init(label: "_") public var style: Style
    public var tint: SIMD4<Float> = .one
    public var frame: packed_float3x2 = .identity
    public var laterInks: [VectorPaint] = []

    public init(_ tint: SIMD4<Float> = .one, image: (any MTLTexture)? = nil, laterInks: [VectorPaint] = []) { self.init(image.map { .image($0) } ?? .solid, tint: tint, laterInks: laterInks) }

    public var image: (any MTLTexture)? {
        switch style {
        case .image(let texture, _, _): texture
        default: nil
        }
    }

    public static func linear(_ gradient: Gradient, from start: SIMD2<Float>, to end: SIMD2<Float>, tint: SIMD4<Float> = .one) -> Self {
        let along = SIMD2<Double>(end) - SIMD2<Double>(start)
        let length = (along * along).sum()
        let unit = length == 0 ? .zero : along / length
        return Self(.linear(gradient), tint: tint, frame: frame(across: SIMD2(unit.x, -unit.y), down: SIMD2(unit.y, unit.x), from: start))
    }

    public static func radial(
        _ gradient: Gradient, center: SIMD2<Float>, radius: Float, focalPoint: SIMD2<Float>? = nil, focalRadius: Float = 0, tint: SIMD4<Float> = .one
    ) throws(RenderingError) -> Self {
        try RenderingError.require(radius.isFinite && radius > 0 && focalRadius >= 0, .parameters)
        let scale = 1 / Double(radius)
        let placed = frame(across: SIMD2(scale, 0), down: SIMD2(0, scale), from: center)
        let focal = SIMD2<Float>((SIMD2<Double>(focalPoint ?? center) - SIMD2<Double>(center)) * scale)
        let normalized = Float(Double(focalRadius) * scale)
        try RenderingError.require(normalized.isFinite && placed.rows.0.isFinite && placed.rows.2.isFinite && focal.isFinite, .parameters)
        return Self(.radial(gradient, focalPoint: focal, focalRadius: normalized), tint: tint, frame: placed)
    }

    public static func conic(_ gradient: Gradient, center: SIMD2<Float>, angle: Float = 0, sweep: Float = 1, tint: SIMD4<Float> = .one) -> Self {
        let (cosine, sine) = (cos(Double(angle)), sin(Double(angle)))
        return Self(.conic(gradient, sweep: sweep), tint: tint, frame: frame(across: SIMD2(cosine, -sine), down: SIMD2(sine, cosine), from: center))
    }

    private static func frame(across: SIMD2<Double>, down: SIMD2<Double>, from origin: SIMD2<Float>) -> packed_float3x2 {
        packed_float3x2(rows: (SIMD2(across), SIMD2(down), SIMD2(-(Double(origin.x) * across + Double(origin.y) * down))))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension vector_color_site {
    public init(_ color: SIMD4<Float>, at start: SIMD2<Float>, to end: SIMD2<Float>? = nil, endColor: SIMD4<Float>? = nil, spread: Float = 1) {
        self.init(start: start, end: end ?? start, color: color, end_color: endColor ?? color, spread: spread)
    }
}
