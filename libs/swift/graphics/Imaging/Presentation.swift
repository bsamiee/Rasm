public import CoreGraphics
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImagePresentation: Sendable {
    public struct ColorMapping: Sendable {
        public var source: shading_color_pixel
        public var destination: shading_color_pixel
        public var highlights: HighlightMapping?
        public var frame: UInt32

        public init(from source: shading_color_pixel, to destination: shading_color_pixel, highlights: HighlightMapping? = nil, frame: UInt32 = 0) {
            self.source = source
            self.destination = destination
            self.highlights = highlights
            self.frame = frame
        }

        fileprivate func record(from texture: any MTLTexture, to target: any MTLTexture) throws(RenderingError) -> imaging_present_color {
            let peaks = try highlights?.peaks() ?? (source: 0, destination: 0)
            let stored = target.pixelFormat.layout
            let levels: Float =
                switch (stored.component, target.pixelFormat) {
                case (.uchar, _) where stored.sampled == .float && !stored.srgb: 255
                case (_, .rgb10a2Unorm), (_, .bgr10a2Unorm): 1023
                default: 0
                }
            return imaging_present_color(
                source: source.stored(in: texture.pixelFormat), destination: destination.stored(in: target.pixelFormat), source_peak: peaks.source, destination_peak: peaks.destination, levels: levels,
                frame: frame)
        }
    }

    public static let maximumPlanes = Int(imaging_present_most_sections)

    public var opacity: Float = 1
    public var flipped: Bool = false
    public var softwareInterpolation: Bool = false
    public var blend: PipelineBlendMode = .premultipliedAlpha
    public var halfPlane: imaging_present_half_plane? = nil
    public var clip: SIMD4<Float> = SIMD4(0, 0, 1, 1)

    public func passes(_ source: any MTLTexture, into target: any MTLTexture, at placement: CGRect? = nil, color: ColorMapping? = nil, load: MTLLoadAction = .clear) throws(RenderingError) -> [Pass] {
        let record = try uniforms(for: source, into: target, color: color)
        let corners = placement.map { area in SIMD4<Float>(Float(2 * area.minX - 1), Float(1 - 2 * area.minY), Float(2 * area.maxX - 1), Float(1 - 2 * area.maxY)) }
        try RenderingError.require(corners?.isFinite ?? true, .region)
        let (vertex, count) = corners == nil ? ("imaging_present_vertex", 3) : ("imaging_present_placed_vertex", 6)
        return draw(source, into: target, load: load, record: record, vertex: vertex, count: count, bindings: corners.map { [.buffer(1): .value($0)] } ?? [:])
    }

    public func projected(
        _ source: any MTLTexture, into target: any MTLTexture, projection: imaging_present_projected_uniforms, depth: (any MTLTexture)? = nil, cutBy planes: [SIMD4<Float>] = [],
        color: ColorMapping? = nil, load: MTLLoadAction = .clear
    ) throws(RenderingError) -> [Pass] {
        var record = projection
        let (x, y, z, w) = projection.world_to_clip.rows
        try RenderingError.require([x, y, z, w].allSatisfy(\.isFinite), .parameters)
        let cuts = try Self.cuts(planes, through: projection.world_to_clip)
        record.presentation = try uniforms(for: source, into: target, color: color, sections: cuts.count)
        switch depth {
        case let depth?:
            try RenderingError.require(depth.device === source.device, .sameDevice)
            try RenderingError.require(depth.textureType == .type2D, .textureType(.type2D))
            try RenderingError.requireDisjoint([depth], from: target)
            try RenderingError.require(projection.silhouette_threshold >= 0, .parameters)
            record.worn = 1
        case nil:
            try RenderingError.require(projection.sheet_depth.isFinite && projection.sheet_depth > 0, .parameters)
            (record.columns, record.rows, record.worn) = (1, 1, 0)
        }
        let cells = UInt64(record.columns) * UInt64(record.rows)
        try RenderingError.require(cells > 0 && cells <= UInt64(UInt32.max / 6), .parameters)
        return draw(
            source, into: target, load: load, record: record.presentation, cuts: cuts, vertex: "imaging_present_projected_vertex", count: 6 * Int(cells),
            bindings: Pass.bindings([depth], buffers: [.value(record)]))
    }

    public static func copy(_ source: any MTLTexture, into target: any MTLTexture, color: ColorMapping? = nil) throws(RenderingError) -> [Pass] {
        let record = try color?.record(from: source, to: target)
        let steps = record.map { record in [ImageColorStep.stored(as: record)] } ?? []
        return [.plan(try ImageColorProgram(steps, alpha: record?.source.alpha ?? .premultiplied).plan(of: source, into: target))]
    }

    private func draw(
        _ source: any MTLTexture, into target: any MTLTexture, load: MTLLoadAction, record: imaging_present_uniforms, cuts: [SIMD4<Float>] = [], vertex: String, count: Int,
        bindings: [Pass.Binding: Pass.Argument]
    ) -> [Pass] {
        let fragment = cuts.isEmpty ? "imaging_present_fragment" : "imaging_present_sectioned_fragment"
        let pixels = Pass.bindings([source], buffers: [.value(record), cuts.isEmpty ? nil : .array(cuts)])
        return [
            Pass.render(into: target, load: load) {
                .draw(
                    .functions(vertex: vertex, fragment: fragment, library: .imaging, blendModes: [blend]), .primitives(.triangle, vertexCount: count), vertexBindings: bindings,
                    fragmentBindings: pixels)
            }
        ]
    }

    private static func cuts(_ planes: [SIMD4<Float>], through worldToClip: packed_float4x4) throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.require(planes.count <= maximumPlanes, .capacity(planes.count, limit: maximumPlanes))
        let (x, y, z, w) = worldToClip.rows
        lazy var fromWorld = simd_double4x4(SIMD4<Double>(x), SIMD4<Double>(y), SIMD4<Double>(z), SIMD4<Double>(w)).transpose.inverse
        let clipped = planes.map { plane in SIMD4<Float>(fromWorld * SIMD4<Double>(plane)) }
        try RenderingError.require(clipped.allSatisfy(\.isFinite), .parameters)
        return clipped
    }

    private func uniforms(for source: any MTLTexture, into target: any MTLTexture, color: ColorMapping?, sections: Int = 0) throws(RenderingError) -> imaging_present_uniforms {
        try RenderingError.require(source.device === target.device, .sameDevice)
        try RenderingError.require(source.textureType == .type2D, .textureType(.type2D))
        try RenderingError.requireDisjoint([source], from: target)
        let mapping = try color?.record(from: source, to: target) ?? imaging_present_color()
        try RenderingError.require(blend == .disabled || color == nil || mapping.destination.encoding.transfer == .linear && mapping.destination.alpha == .premultiplied, .parameters)
        let plane = halfPlane ?? imaging_present_half_plane()
        try RenderingError.require(
            (0...1).contains(opacity) && clip.isFinite && clip.x <= clip.z && clip.y <= clip.w && SIMD4(plane.start.x, plane.start.y, plane.end.x, plane.end.y).isFinite, .parameters)
        return imaging_present_uniforms(
            opacity: opacity, flipped: flipped ? 1 : 0, software_linear: softwareInterpolation || !source.pixelFormat.canFilter(on: source.device) ? 1 : 0, sections: UInt32(sections),
            half_plane: plane, clip: clip, color: mapping)
    }
}
