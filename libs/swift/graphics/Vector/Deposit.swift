internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorDeposit: Sendable {
    @MemberwiseInit(.public) public struct Stroke: Sendable {
        public var coverage: any MTLTexture
        public var places: (any MTLTexture)? = nil
        public var samples: [vector_pen_sample] = []
        public var length: Float = .infinity
        public var number: UInt32 = 0
    }

    public var medium: vector_medium
    public var page: vector_page
    public var heights: (any MTLTexture)? = nil
    public var color: SIMD4<Float>
    public var frame: metal_packed_float3x2 = metal_packed_float3x2(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero))

    // --- [PASSES]

    public func drawn(_ stroke: Stroke, over earlier: (any MTLTexture)? = nil, into picture: any MTLTexture, deposits: (any MTLTexture)? = nil) throws(RenderingError) -> Pass {
        try pass(stroke, over: earlier, into: picture, writing: [picture, deposits, nil])
    }

    public func painted(_ stroke: Stroke, over earlier: (any MTLTexture)? = nil, into deposits: any MTLTexture, contacts: any MTLTexture) throws(RenderingError) -> Pass {
        try pass(stroke, over: earlier, into: deposits, writing: [nil, deposits, contacts])
    }

    private func pass(_ stroke: Stroke, over earlier: (any MTLTexture)?, into target: any MTLTexture, writing outputs: [(any MTLTexture)?]) throws(RenderingError) -> Pass {
        let written = outputs.compactMap(\.self)
        let aligned = written + [stroke.places, earlier].compactMap(\.self)
        let read = [stroke.coverage, stroke.places, earlier, heights].compactMap(\.self)
        try RenderingError.require(aligned.allSatisfy { texture in texture.width == target.width && texture.height == target.height }, .matchingExtent)
        try RenderingError.require(!read.contains { input in written.contains { output in StorageIdentity.overlaps(input, output) } }, .disjointStorage)
        let request = vector_deposit_request(frame: frame, color: color, length: stroke.length, stroke: stroke.number, sample_count: UInt32(stroke.samples.count))
        let samples = stroke.samples.isEmpty ? [vector_pen_sample()] : stroke.samples
        let inputs: [(any MTLTexture)?] = [try stroke.pressed(), stroke.places, earlier, heights]
        return Pass(
            "vector_deposit", bindings: Pass.bindings(outputs + inputs, buffers: [.value(medium), .value(page), .value(request), .array(samples)]), library: .bundle(VectorScene.shaders),
            grid: .threads(MTLSize(width: target.width, height: target.height, depth: 1)))
    }

    public static func heights(of picture: any MTLTexture, into heights: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(heights.mipmapLevelCount == Int.bitWidth - max(heights.width, heights.height).leadingZeroBitCount, .parameters)
        try RenderingError.requireDisjoint([picture], from: heights)
        let levels = try (0..<heights.mipmapLevelCount).map { level throws(RenderingError) in
            switch heights.makeTextureView(pixelFormat: heights.pixelFormat, textureType: .type2D, levels: level..<level + 1, slices: 0..<1) {
            case let view?: return view
            case nil: throw .unavailable(.texture(width: max(1, heights.width >> level), height: max(1, heights.height >> level)))
            }
        }
        let measured = Pass("vector_page_heights", bindings: Pass.bindings([levels[0], picture]), library: .bundle(VectorScene.shaders))
        let smaller: [(any MTLTexture)?] = levels.enumerated().map { place, level in place == 0 ? nil : level }
        let reduced = try levels.count > 1 ? ImagePyramid.passes(of: levels[0], into: smaller, reduction: .average) : []
        return [measured] + reduced
    }
}

extension VectorDeposit.Stroke {
    fileprivate func pressed() throws(RenderingError) -> any MTLTexture {
        let channels = MTLTextureSwizzleChannels(red: .red, green: .one, blue: .zero, alpha: .zero)
        let isCoverageAlone = [.r8Unorm, .r16Unorm, .r16Float, .r32Float].contains(coverage.pixelFormat)
        switch isCoverageAlone ? coverage.makeTextureView(pixelFormat: coverage.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1, swizzle: channels) : coverage {
        case let picture?: return picture
        case nil: throw .unavailable(.texture(width: coverage.width, height: coverage.height))
        }
    }
}
