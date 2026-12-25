public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImagePresentation: Sendable {
    public struct ColorMapping: Sendable {
        public var source: PixelEncoding
        public var destination: PixelEncoding
        public var highlights: HighlightMapping?
        public var frame: UInt32

        public init(from source: PixelEncoding, to destination: PixelEncoding, highlights: HighlightMapping? = nil, frame: UInt32 = 0) {
            self.source = source
            self.destination = destination
            self.highlights = highlights
            self.frame = frame
        }

        fileprivate func record(from texture: any MTLTexture, to target: any MTLTexture) throws(RenderingError) -> PresentationColor {
            let allowed: ClosedRange<Float> = 1...Float.greatestFiniteMagnitude
            let peaks: (source: Float, destination: Float) =
                switch highlights {
                case nil: (0, 0)
                case .clip(let peak): (0, peak ?? 1)
                case .compress(let source?, let peak) where allowed.contains(source): (source, peak ?? 1)
                case .compress(nil, _): throw RenderingError(.unmet(.requiredInput))
                case .compress: throw RenderingError(.unmet(.headroom(allowed)))
                }
            try RenderingError.require(highlights == nil || allowed.contains(peaks.destination) && (peaks.source == 0 || allowed.contains(peaks.source)), .headroom(allowed))
            let peak = peaks.source == 0 || peaks.source > peaks.destination ? peaks.destination : 0
            let levels: Float =
                switch target.pixelFormat {
                case .rgba8Unorm, .bgra8Unorm: 255
                case .rgb10a2Unorm, .bgr10a2Unorm: 1023
                default: 0
                }
            return PresentationColor(
                source: source.stored(in: texture.pixelFormat), destination: destination.stored(in: target.pixelFormat), sourcePeak: peaks.source, destinationPeak: peak, levels: levels, frame: frame)
        }
    }

    public var opacity: Float
    public var flipped: Bool
    public var softwareInterpolation: Bool
    public var blend: PipelineBlendMode
    public var halfPlane: HalfPlane?
    public var clip: SIMD4<Float>

    public init(
        opacity: Float = 1, flipped: Bool = false, softwareInterpolation: Bool = false, blend: PipelineBlendMode = .premultipliedAlpha, halfPlane: HalfPlane? = nil,
        clip: SIMD4<Float> = SIMD4(0, 0, 1, 1)
    ) {
        self.opacity = opacity
        self.flipped = flipped
        self.softwareInterpolation = softwareInterpolation
        self.blend = blend
        self.halfPlane = halfPlane
        self.clip = clip
    }

    public func pass(_ source: any MTLTexture, into target: any MTLTexture, color: ColorMapping? = nil, load: MTLLoadAction = .clear) throws(RenderingError) -> Pass {
        let conversion = try colorRecord(color, from: source, to: target)
        return Pass(
            vertex: "present_vertex", fragment: "present_fragment", into: target, vertexCount: 3, blend: blend, load: load, library: .rendering,
            fragmentBindings: Pass.bindings([source], buffers: [.value(try uniforms(for: source, color: conversion))]))
    }

    public func projected(
        _ source: any MTLTexture, into target: any MTLTexture, projection: ProjectedPresentationUniforms, depth: (any MTLTexture)? = nil, color: ColorMapping? = nil, load: MTLLoadAction = .clear
    ) throws(RenderingError) -> Pass {
        let conversion = try colorRecord(color, from: source, to: target)
        switch depth {
        case let depth?:
            try RenderingError.require(depth.device === source.device, .sameDevice)
            try RenderingError.require(depth.textureType == .type2D, .textureType(.type2D))
            try ImageGPU.requireDisjoint([depth], from: target)
        case nil: ()
        }
        let grid: (columns: UInt32, rows: UInt32) = depth == nil ? (1, 1) : (projection.columns, projection.rows)
        try RenderingError.require(
            grid.columns > 0 && grid.rows > 0 && UInt64(grid.columns) * UInt64(grid.rows) <= UInt64(UInt32.max / 6)
                && (depth == nil ? projection.sheetDepth.isFinite && projection.sheetDepth > 0 : projection.silhouetteThreshold >= 0), .parameters)
        var record = projection
        record.columns = grid.columns
        record.rows = grid.rows
        record.worn = depth == nil ? 0 : 1
        record.presentation = try uniforms(for: source, color: conversion)
        return Pass(
            vertex: "present_projected_vertex", fragment: "present_fragment", into: target, vertexCount: 6 * Int(grid.columns) * Int(grid.rows), blend: blend, load: load, library: .rendering,
            vertexBindings: Pass.bindings([depth ?? source], buffers: [.value(record)]), fragmentBindings: Pass.bindings([source], buffers: [.value(record.presentation)]))
    }

    private func colorRecord(_ mapping: ColorMapping?, from source: any MTLTexture, to target: any MTLTexture) throws(RenderingError) -> PresentationColor? {
        try RenderingError.require(source.device === target.device, .sameDevice)
        try RenderingError.require(source.textureType == .type2D, .textureType(.type2D))
        try ImageGPU.requireDisjoint([source], from: target)
        return try mapping.map { color throws(RenderingError) in
            let record = try color.record(from: source, to: target)
            let encoding = record.destination.encoding
            try RenderingError.require(blend == .disabled || encoding == encoding.linear && record.destination.alpha == .premultiplied, .parameters)
            return record
        }
    }

    private func uniforms(for source: any MTLTexture, color: PresentationColor?) throws(RenderingError) -> PresentationUniforms {
        let plane = halfPlane ?? HalfPlane()
        try RenderingError.require(
            (0...1).contains(opacity) && (0..<4).allSatisfy { clip[$0].isFinite } && clip.x <= clip.z && clip.y <= clip.w
                && [plane.start.x, plane.start.y, plane.end.x, plane.end.y].allSatisfy(\.isFinite), .parameters)
        let filterable = source.device.supports32BitFloatFiltering || ![.r32Float, .rg32Float, .rgba32Float].contains(source.pixelFormat)
        return PresentationUniforms(opacity: opacity, flipped: flipped ? 1 : 0, softwareLinear: softwareInterpolation || !filterable ? 1 : 0, sections: 0, halfPlane: plane, clip: clip,
            color: color ?? PresentationColor())
    }

    public static func copy(_ source: any MTLTexture, into target: any MTLTexture, color: ColorMapping? = nil) throws(RenderingError) -> Pass {
        let array = target.textureType == .type2DArray
        try ImageGPU.match([source], target, type: array ? .type2DArray : .type2D)
        return switch color {
        case let mapping?: ImageGPU.kernel(array ? "present_convert_array" : "present_convert", into: target, reading: [source], buffers: [.value(try mapping.record(from: source, to: target))])
        case nil: ImageGPU.kernel(array ? "present_copy_array" : "present_copy", into: target, reading: [source])
        }
    }
}

public enum ImageGuide: Sendable {
    case depth(metersPerUnit: Float)
    case normals

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target)
        switch self {
        case .depth(let meters):
            try RenderingError.require(meters.isFinite && meters > 0, .parameters)
            return ImageGPU.kernel("depth_meters", into: target, reading: [source], buffers: [.value(DepthMeters(meters: meters))])
        case .normals: return ImageGPU.kernel("unit_normals", into: target, reading: [source])
        }
    }
}

public struct ImageStudioLight: Sendable {
    public struct Highlight: Sendable {
        public var center: SIMD2<Float>
        public var sharpness: Float
        public var intensity: Float
        public var color: SIMD3<Float>

        public init(center: SIMD2<Float>, sharpness: Float, intensity: Float, color: SIMD3<Float>) {
            self.center = center
            self.sharpness = sharpness
            self.intensity = intensity
            self.color = color
        }
    }

    public var ambient: ReferenceScene
    public var highlights: [Highlight]

    public init(ambient: ReferenceScene, highlights: [Highlight] = []) {
        self.ambient = ambient
        self.highlights = highlights
    }

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        let samples = highlights.flatMap { light in [SIMD4(light.center.x, light.center.y, light.sharpness, light.intensity), SIMD4(light.color.x, light.color.y, light.color.z, 0)] } + [.zero]
        let table = try ImageGPU.table(samples, on: target.device, rowWidth: samples.count)
        return ImageGPU.kernel("reference_scene", into: target, reading: [table], buffers: [.value(ambient)])
    }
}
