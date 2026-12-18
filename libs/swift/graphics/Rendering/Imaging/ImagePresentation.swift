public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ImagePresentation: Sendable {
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

    public func pass(_ source: any MTLTexture, into target: any MTLTexture, load: MTLLoadAction = .clear) throws(RenderingError) -> Pass {
        try ImageGPU.requireDisjoint([source], from: target)
        let record = try uniforms
        return Pass(
            vertex: "present_vertex", fragment: "present_fragment", into: target, vertexCount: 3, blend: blend, load: load, library: .rendering,
            sharedBindings: Pass.bindings([source], buffers: [.value(record)]))
    }

    public func projected(
        _ source: any MTLTexture, into target: any MTLTexture, projection: ProjectedPresentationUniforms, depth: (any MTLTexture)? = nil, load: MTLLoadAction = .clear
    ) throws(RenderingError) -> Pass {
        try ImageGPU.requireDisjoint([source] + (depth.map { [$0] } ?? []), from: target)
        let grid: (columns: UInt32, rows: UInt32) = depth == nil ? (1, 1) : (projection.columns, projection.rows)
        try RenderingError.require(
            grid.columns > 0 && grid.rows > 0 && UInt64(grid.columns) * UInt64(grid.rows) <= UInt64(UInt32.max / 6)
                && (depth == nil ? projection.sheetDepth.isFinite && projection.sheetDepth > 0 : projection.silhouetteThreshold >= 0), .parameters)
        var record = projection
        record.columns = grid.columns
        record.rows = grid.rows
        record.worn = depth == nil ? 0 : 1
        record.presentation = try uniforms
        return Pass(
            vertex: "present_projected_vertex", fragment: "present_projected_fragment", into: target, vertexCount: 6 * Int(grid.columns) * Int(grid.rows), blend: blend, load: load,
            library: .rendering, vertexBindings: [.texture(0): .texture(depth ?? source)], fragmentBindings: [.texture(0): .texture(source)], sharedBindings: [.buffer(0): .value(record)])
    }

    private var uniforms: PresentationUniforms {
        get throws(RenderingError) {
            let plane = halfPlane ?? HalfPlane()
            try RenderingError.require(
                (0...1).contains(opacity) && (0..<4).allSatisfy { clip[$0].isFinite } && clip.x <= clip.z && clip.y <= clip.w
                    && [plane.start.x, plane.start.y, plane.end.x, plane.end.y].allSatisfy(\.isFinite), .parameters)
            return PresentationUniforms(opacity: opacity, flipped: flipped ? 1 : 0, softwareLinear: softwareInterpolation ? 1 : 0, halfPlane: plane, clip: clip)
        }
    }

    public static func copy(_ source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target)
        return ImageGPU.kernel("present_copy", into: target, reading: [source])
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
        return ImageGPU.kernel("reference_scene", into: target, reading: [table], buffers: [.value(ambient), ImageGPU.origin])
    }
}
