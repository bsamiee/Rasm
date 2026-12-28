public import CoreGraphics
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImagePresentation: Sendable {
    public struct ColorMapping: Sendable {
        public var source: metal_pixel_encoding
        public var destination: metal_pixel_encoding
        public var highlights: HighlightMapping?
        public var frame: UInt32

        public init(from source: metal_pixel_encoding, to destination: metal_pixel_encoding, highlights: HighlightMapping? = nil, frame: UInt32 = 0) {
            self.source = source
            self.destination = destination
            self.highlights = highlights
            self.frame = frame
        }

        fileprivate func record(from texture: any MTLTexture, to target: any MTLTexture) throws(RenderingError) -> Present_color {
            let allowed: ClosedRange<Float> = 1...Float.greatestFiniteMagnitude
            let peaks: (source: Float, destination: Float) =
                switch highlights {
                case nil: (0, 0)
                case .clip(let peak): (0, peak ?? 1)
                case .compress(let source?, let peak) where allowed.contains(source): (source, peak ?? 1)
                case .compress(nil, _): throw RenderingError.unmet(.requiredInput)
                case .compress: throw RenderingError.unmet(.headroom(allowed))
                }
            try RenderingError.require(highlights == nil || allowed.contains(peaks.destination) && (peaks.source == 0 || allowed.contains(peaks.source)), .headroom(allowed))
            let peak = peaks.source == 0 || peaks.source > peaks.destination ? peaks.destination : 0
            let levels: Float =
                switch target.pixelFormat {
                case .rgba8Unorm, .bgra8Unorm: 255
                case .rgb10a2Unorm, .bgr10a2Unorm: 1023
                default: 0
                }
            return Present_color(
                source: source.stored(in: texture.pixelFormat), destination: destination.stored(in: target.pixelFormat), source_peak: peaks.source, destination_peak: peak, levels: levels, frame: frame
            )
        }
    }

    public static let maximumPlanes = Int(present_most_sections)

    public var opacity: Float = 1
    public var flipped: Bool = false
    public var softwareInterpolation: Bool = false
    public var blend: PipelineBlendMode = .premultipliedAlpha
    public var halfPlane: Present_half_plane? = nil
    public var clip: SIMD4<Float> = SIMD4(0, 0, 1, 1)

    public func passes(_ source: any MTLTexture, into target: any MTLTexture, at placement: CGRect? = nil, color: ColorMapping? = nil, load: MTLLoadAction = .clear) throws(RenderingError) -> [Pass] {
        let conversion = try colorRecord(color, from: source, to: target)
        let corners = placement.map { area in SIMD4<Float>(Float(2 * area.minX - 1), Float(1 - 2 * area.minY), Float(2 * area.maxX - 1), Float(1 - 2 * area.maxY)) }
        try RenderingError.require(corners.map { edges in edges.indices.allSatisfy { edges[$0].isFinite } } ?? true, .region)
        let (vertex, count) = corners == nil ? ("present_vertex", 3) : ("present_placed_vertex", 6)
        let bindings = Pass.bindings([source], buffers: [.value(try uniforms(for: source, color: conversion))])
        return [
            Pass.render(into: target, load: load) {
                .draw(
                    .functions(vertex: vertex, fragment: "present_fragment", library: .imaging, blendModes: [blend]), .primitives(.triangle, vertexCount: count),
                    vertexBindings: corners.map { [.buffer(1): .value($0)] } ?? [:], fragmentBindings: bindings)
            }
        ]
    }

    public func projected(
        _ source: any MTLTexture, into target: any MTLTexture, projection: Present_projected_uniforms, depth: (any MTLTexture)? = nil, cutBy planes: [SIMD4<Float>] = [], color: ColorMapping? = nil,
        load: MTLLoadAction = .clear
    ) throws(RenderingError) -> [Pass] {
        let conversion = try colorRecord(color, from: source, to: target)
        let cuts = try Self.cuts(planes, through: projection.world_to_clip)
        switch depth {
        case let depth?:
            try RenderingError.require(depth.device === source.device, .sameDevice)
            try RenderingError.require(depth.textureType == .type2D, .textureType(.type2D))
            try RenderingError.requireDisjoint([depth], from: target)
        case nil: ()
        }
        let grid: (columns: UInt32, rows: UInt32) = depth == nil ? (1, 1) : (projection.columns, projection.rows)
        try RenderingError.require(
            grid.columns > 0 && grid.rows > 0 && UInt64(grid.columns) * UInt64(grid.rows) <= UInt64(UInt32.max / 6)
                && (depth == nil ? projection.sheet_depth.isFinite && projection.sheet_depth > 0 : projection.silhouette_threshold >= 0), .parameters)
        var record = projection
        record.columns = grid.columns
        record.rows = grid.rows
        record.worn = depth == nil ? 0 : 1
        record.presentation = try uniforms(for: source, color: conversion, sections: cuts.count)
        let fragmentBindings = Pass.bindings([source], buffers: [.value(record.presentation), cuts.isEmpty ? nil : .array(cuts)])
        return [
            Pass.render(into: target, load: load) {
                .draw(
                    .functions(vertex: "present_projected_vertex", fragment: cuts.isEmpty ? "present_fragment" : "present_sectioned_fragment", library: .imaging, blendModes: [blend]),
                    .primitives(.triangle, vertexCount: 6 * Int(grid.columns) * Int(grid.rows)), vertexBindings: Pass.bindings([depth ?? source], buffers: [.value(record)]),
                    fragmentBindings: fragmentBindings)
            }
        ]
    }

    private static func cuts(_ planes: [SIMD4<Float>], through worldToClip: metal_packed_float4x4) throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.require(planes.count <= maximumPlanes, .capacity(planes.count, limit: maximumPlanes))
        let (x, y, z, w) = worldToClip.rows
        let fromWorld = simd_double4x4(SIMD4<Double>(x), SIMD4<Double>(y), SIMD4<Double>(z), SIMD4<Double>(w)).transpose.inverse
        let clipped = planes.map { plane in SIMD4<Float>(fromWorld * SIMD4<Double>(plane)) }
        try RenderingError.require(clipped.allSatisfy { plane in plane.indices.allSatisfy { plane[$0].isFinite } }, .parameters)
        return clipped
    }

    private func colorRecord(_ mapping: ColorMapping?, from source: any MTLTexture, to target: any MTLTexture) throws(RenderingError) -> Present_color? {
        try RenderingError.require(source.device === target.device, .sameDevice)
        try RenderingError.require(source.textureType == .type2D, .textureType(.type2D))
        try RenderingError.requireDisjoint([source], from: target)
        return try mapping.map { color throws(RenderingError) in
            let record = try color.record(from: source, to: target)
            let encoding = record.destination.encoding
            try RenderingError.require(blend == .disabled || encoding == encoding.linear && record.destination.alpha == .premultiplied, .parameters)
            return record
        }
    }

    private func uniforms(for source: any MTLTexture, color: Present_color?, sections: Int = 0) throws(RenderingError) -> Present_uniforms {
        let plane = halfPlane ?? Present_half_plane()
        try RenderingError.require(
            (0...1).contains(opacity) && (0..<4).allSatisfy { clip[$0].isFinite } && clip.x <= clip.z && clip.y <= clip.w
                && [plane.start.x, plane.start.y, plane.end.x, plane.end.y].allSatisfy(\.isFinite), .parameters)
        let filterable = source.device.supports32BitFloatFiltering || ![.r32Float, .rg32Float, .rgba32Float].contains(source.pixelFormat)
        return Present_uniforms(
            opacity: opacity, flipped: flipped ? 1 : 0, software_linear: softwareInterpolation || !filterable ? 1 : 0, sections: UInt32(sections), half_plane: plane, clip: clip,
            color: color ?? Present_color())
    }

    public static func copy(_ source: any MTLTexture, into target: any MTLTexture, color: ColorMapping? = nil) throws(RenderingError) -> [Pass] {
        let array = target.textureType == .type2DArray
        try ImageGPU.match([source], target, type: array ? .type2DArray : .type2D)
        return switch color {
        case let mapping?: [ImageGPU.kernel(array ? "present_convert_array" : "present_convert", into: target, reading: [source], buffers: [.value(try mapping.record(from: source, to: target))])]
        case nil: [ImageGPU.kernel(array ? "present_copy_array" : "present_copy", into: target, reading: [source])]
        }
    }
}

public enum ImageGuide: Sendable {
    case depth(shading_camera_depth)
    case normals

    public static func depth(metersPerUnit scale: Float) -> Self { .depth(shading_camera_depth(scale: scale, offset: 0, empty: .infinity, reciprocal: 0)) }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        switch self {
        case .depth(let coding):
            try RenderingError.require(coding.scale.isFinite && coding.scale != 0 && coding.offset.isFinite && !coding.empty.isNaN, .parameters)
            return [ImageGPU.kernel("depth_meters", into: target, reading: [source], buffers: [.value(coding)])]
        case .normals: return [ImageGPU.kernel("unit_normals", into: target, reading: [source])]
        }
    }
}

@MemberwiseInit(.public) public struct ImageStudioLight: Sendable {
    @MemberwiseInit(.public) public struct Highlight: Sendable {
        public var center: SIMD2<Float>
        public var sharpness: Float
        public var intensity: Float
        public var color: SIMD3<Float>
    }

    public var ambient: Reference_scene
    public var highlights: [Highlight] = []

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let samples = highlights.flatMap { light in [SIMD4(light.center.x, light.center.y, light.sharpness, light.intensity), SIMD4(light.color.x, light.color.y, light.color.z, 0)] } + [.zero]
        let table = try ImageGPU.table(samples, on: target.device, rowWidth: samples.count)
        return [ImageGPU.kernel("reference_scene", into: target, reading: [table], buffers: [.value(ambient)])]
    }
}
