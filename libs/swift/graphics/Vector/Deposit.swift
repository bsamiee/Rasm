internal import Algorithms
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
    public var frame: packed_float3x2 = .identity

    // --- [PASSES]

    public func plan(
        _ stroke: Stroke, over earlier: (any MTLTexture)? = nil, into results: [vector_deposit_role: any MTLTexture] = [:], making made: Set<vector_deposit_role> = []
    ) throws(RenderingError) -> Pass.Plan {
        let sources: [vector_deposit_role: (any MTLTexture)?] = [.strokes: try stroke.pressed(), .places: stroke.places, .earlier: earlier, .heights: heights]
        let deposit = vector_deposit_request(frame: frame, color: color, length: stroke.length, stroke: stroke.number, sample_count: UInt32(clamping: stroke.samples.count))
        let wanted = results.isEmpty && made.isEmpty ? [.picture] : made
        let fresh = Dictionary(uniqueKeysWithValues: wanted.map { role in (role, Pass.Plan.Resource.destination(format: .rgba32Float)) })
        let sized = [results[.picture], results[.deposits], results[.contacts], stroke.places, earlier].firstNonNil(\.self) ?? stroke.coverage
        let writing = fresh.merging(results.mapValues { .texture($0) }) { _, supplied in supplied }
        return unsafe Pass.Plan(
            vector_deposit_plan, size: SIMD2(sized.width, sized.height), reading: sources.mapValues { $0.map { .texture($0) } }, writing: writing, library: .bundle(VectorScene.shaders)
        ) { arena in unsafe vector_deposit(medium: medium, page: page, request: deposit, samples: arena.buffer(stroke.samples)) }
    }

    public static func heights(of picture: any MTLTexture, into heights: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(heights.mipmapLevelCount == MipPyramid.levelCount(width: heights.width, height: heights.height), .parameters)
        try RenderingError.requireDisjoint([picture], from: heights)
        return try MipPyramid(heights).passes { base in Pass("vector_page_heights", bindings: Pass.bindings([base, picture]), library: .bundle(VectorScene.shaders)) }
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
