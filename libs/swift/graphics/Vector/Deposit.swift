internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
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
    public var frame: packed_float3x2 = packed_float3x2(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero))

    // --- [PASSES]

    public func plan(
        _ stroke: Stroke, over earlier: (any MTLTexture)? = nil, into results: [vector_deposit_role: any MTLTexture], making made: Set<vector_deposit_role> = []
    ) throws(RenderingError) -> Pass.Plan {
        let sources: [vector_deposit_role: (any MTLTexture)?] = [.strokes: try stroke.pressed(), .places: stroke.places, .earlier: earlier, .heights: heights]
        let deposit = vector_deposit_request(frame: frame, color: color, length: stroke.length, stroke: stroke.number, sample_count: UInt32(stroke.samples.count))
        return Pass.Plan(reading: sources.mapValues { $0.map { .texture($0) } }, writing: results.mapValues { .texture($0) }, making: made, library: .bundle(VectorScene.shaders)) {
            [medium, page] request, storage, size, refusal in
            stroke.samples.withUnsafeBufferPointer { samples in
                let record = unsafe vector_deposit(medium: medium, page: page, request: deposit, samples: samples.baseAddress)
                return unsafe withUnsafePointer(to: record) { value in unsafe vector_deposit_plan(value, request, storage, size, refusal) }
            }
        }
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
