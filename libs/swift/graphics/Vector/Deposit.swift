internal import Algorithms
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
internal import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorDeposit: Sendable {
    public struct Stroke: Sendable {
        public var coverage: any MTLTexture { didSet { pressed = Self.pressed(coverage) } }
        public var places: (any MTLTexture)?
        public var samples: [vector_pen_sample]
        public var length: Float
        public var number: UInt32
        fileprivate var pressed: (any MTLTexture)?

        public init(coverage: any MTLTexture, places: (any MTLTexture)? = nil, samples: [vector_pen_sample] = [], length: Float = .infinity, number: UInt32 = 0) {
            (self.coverage, self.places, self.samples, self.length, self.number) = (coverage, places, samples, length, number)
            pressed = Self.pressed(coverage)
        }

        private static func pressed(_ coverage: any MTLTexture) -> (any MTLTexture)? {
            let channels = MTLTextureSwizzleChannels(red: .red, green: .one, blue: .zero, alpha: .zero)
            let single = [.r8Unorm, .r16Unorm, .r16Float, .r32Float].contains(coverage.pixelFormat)
            return single && coverage.textureType == .type2D
                ? coverage.makeTextureView(pixelFormat: coverage.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1, swizzle: channels) : coverage
        }
    }

    public var medium: vector_medium
    public var page: vector_page
    public var heights: (any MTLTexture)? = nil
    public var color: SIMD4<Float>
    public var frame: packed_float3x2 = .identity

    public func plan(
        _ stroke: Stroke, over earlier: (any MTLTexture)? = nil, into results: [vector_deposit_role: any MTLTexture] = [:], making made: Set<vector_deposit_role> = []
    ) throws(RenderingError) -> Pass.Plan {
        let deposit = vector_deposit_request(frame: frame, color: color, length: stroke.length, stroke: stroke.number, sample_count: try UInt32(rows: stroke.samples.count))
        let wanted = results.isEmpty && made.isEmpty ? [.picture] : made
        let fresh = Dictionary(uniqueKeysWithValues: wanted.map { role in (role, Pass.Plan.Resource.destination(format: .rgba32Float)) })
        let sized = [results[.picture], results[.deposits], results[.contacts], stroke.places, earlier].firstNonNil(\.self) ?? stroke.coverage
        let roles: Set<vector_deposit_role> = [.picture, .deposits, .contacts]
        try RenderingError.require(wanted.union(results.keys).isSubset(of: roles), .parameters)
        let inputs = [stroke.places, earlier].compactMap(\.self)
        let sampled = [stroke.coverage, heights].compactMap(\.self)
        try RenderingError.requireMatchingExtent(inputs + results.values, sized, sampling: sampled)
        var bound = inputs + sampled
        try RenderingError.require(bound.allSatisfy { input in input.allows(.shaderRead) }, .textureUsage(.shaderRead))
        try results.values.forEach { output throws(RenderingError) in
            try RenderingError.require(output.allows(.shaderWrite), .textureUsage(.shaderWrite))
            try RenderingError.require(output.pixelFormat.layout.sampled == .float, .parameters)
            try RenderingError.requireDisjoint(bound, from: output)
            bound.append(output)
        }
        let pressed = try RenderingError.require(stroke.pressed, or: .unavailable(.texture(width: stroke.coverage.width, height: stroke.coverage.height)))
        let sources: [vector_deposit_role: (any MTLTexture)?] = [.strokes: pressed, .places: stroke.places, .earlier: earlier, .heights: heights]
        let writing = fresh.merging(results.mapValues { .texture($0) }) { _, supplied in supplied }
        return unsafe Pass.Plan(
            vector_deposit_plan, size: SIMD2(sized.width, sized.height), reading: sources.mapValues { $0.map { .texture($0) } }, writing: writing, library: .bundle(VectorScene.shaders)
        ) { arena in unsafe vector_deposit(medium: medium, page: page, request: deposit, samples: arena.buffer(stroke.samples)) }
    }

    public static func heights(of picture: any MTLTexture, into heights: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(heights.mipmapLevelCount == MipPyramid.levelCount(width: heights.width, height: heights.height), .parameters)
        try RenderingError.requireCompatible([picture], heights)
        try RenderingError.require(picture.allows(.shaderRead), .textureUsage(.shaderRead))
        try RenderingError.require(heights.allows(.shaderWrite), .textureUsage(.shaderWrite))
        try RenderingError.requireDisjoint([picture], from: heights)
        return try MipPyramid(heights).passes { base in Pass("vector_page_heights", bindings: Pass.bindings([base, picture]), library: .bundle(VectorScene.shaders)) }
    }
}
