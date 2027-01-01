internal import Algorithms
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorDeposit: Sendable {
    public struct Stroke: Sendable {
        public var coverage: any MTLTexture { didSet { pressed = coverage === oldValue ? pressed : Self.pressed(coverage) } }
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
            let (layout, swizzle) = (coverage.pixelFormat.layout, coverage.swizzle)
            switch (layout.channels, swizzle.red, swizzle.green, swizzle.blue, swizzle.alpha) {
            case (1, .red, .green, .blue, .alpha) where coverage.textureType == .type2D && coverage.allows(.shaderRead) && layout.sampled == .float:
                let view = MTLTextureViewDescriptor()
                (view.pixelFormat, view.textureType, view.minLOD) = (coverage.pixelFormat, coverage.textureType, coverage.minLOD)
                (view.levelRange, view.sliceRange) = (0..<coverage.mipmapLevelCount, 0..<coverage.sliceCount)
                view.swizzle = MTLTextureSwizzleChannels(red: layout.has_alpha ? .alpha : .red, green: .one, blue: .zero, alpha: .zero)
                return coverage.newTextureView(with: view)
            default: return coverage
            }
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
        try RenderingError.require(color.isFinite && [frame.rows.0, frame.rows.1, frame.rows.2].allSatisfy(\.isFinite) && stroke.length >= 0, .parameters)
        try page.requireGeometry()
        let samples = stroke.places != nil && stroke.samples.count > 1 ? stroke.samples : []
        let deposit = vector_deposit_request(frame: frame, color: color, length: stroke.length, stroke: stroke.number, sample_count: try UInt32(rows: samples.count))
        try RenderingError.require(samples.allSatisfy(\.hasFiniteInput) && samples.adjacentPairs().allSatisfy { from, to in from.distance <= to.distance }, .parameters)
        let outputs = results.isEmpty && made.isEmpty ? [.picture] : made.union(results.keys)
        try RenderingError.require(outputs.isSubset(of: [.picture, .deposits, .contacts]), .parameters)
        let sized = results.values.first ?? stroke.places ?? earlier ?? stroke.coverage
        let inputs = [stroke.places, earlier].compactMap(\.self)
        let sampled = [stroke.coverage, heights].compactMap(\.self)
        try RenderingError.requireMatchingExtent(inputs + results.values, sized, sampling: sampled)
        let bound = chain(inputs, sampled)
        try RenderingError.require(bound.allSatisfy { $0.allows(.shaderRead) }, .textureUsage(.shaderRead))
        try RenderingError.require(inputs.allSatisfy { $0.pixelFormat.layout.sampled == .float } && sampled.allSatisfy { $0.pixelFormat.canFilter(on: sized.device) }, .parameters)
        let writing = try outputs.map { role throws(RenderingError) -> (vector_deposit_role, Pass.Plan.Resource) in
            switch results.index(forKey: role) {
            case nil: return (role, .destination(format: .rgba32Float))
            case let index?:
                let output = results.values[index]
                try RenderingError.require(output.allows(.shaderWrite), .textureUsage(.shaderWrite))
                let layout = output.pixelFormat.layout
                try RenderingError.require(layout.sampled == .float && layout.block.width == 1 && layout.block.height == 1, .parameters)
                try RenderingError.require(!chain(bound, results.values[..<index]).contains { StorageIdentity.overlaps($0, output) }, .disjointStorage)
                return (role, .texture(output))
            }
        }
        let strokes = try RenderingError.require(stroke.pressed, or: .unavailable(.texture(width: stroke.coverage.width, height: stroke.coverage.height)))
        let reading: [vector_deposit_role: Pass.Plan.Resource?] = [
            .strokes: .texture(strokes), .places: stroke.places.map { .texture($0) }, .earlier: earlier.map { .texture($0) }, .heights: heights.map { .texture($0) }
        ]
        return Pass.Plan(size: sized.extent, reading: reading, writing: Dictionary(uniqueKeysWithValues: writing), library: .bundle(VectorScene.shaders)) {
            [medium, page] request, storage, bytes, refusal in
            samples.withUnsafeBufferPointer { rows in
                var record = unsafe vector_deposit(medium: medium, page: page, request: deposit, samples: rows.baseAddress)
                return unsafe vector_deposit_plan(&record, request, storage, bytes, refusal)
            }
        }
    }

    public static func heights(of picture: any MTLTexture, into heights: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(heights.mipmapLevelCount == MipPyramid.levelCount(width: heights.width, height: heights.height), .parameters)
        try RenderingError.requireCompatible([picture], heights)
        try RenderingError.require(picture.allows(.shaderRead), .textureUsage(.shaderRead))
        try RenderingError.require(heights.allows(.shaderWrite), .textureUsage(.shaderWrite))
        try RenderingError.require(heights.mipmapLevelCount == 1 || heights.allows(.shaderRead), .textureUsage(.shaderRead))
        let layout = heights.pixelFormat.layout
        try RenderingError.require(picture.pixelFormat.canFilter(on: heights.device), .pixelFormat(picture.pixelFormat))
        try RenderingError.require(layout.channels == SIMD4<Float>.scalarCount && [.half, .float].contains(layout.component), .pixelFormat(heights.pixelFormat))
        try RenderingError.requireDisjoint([picture], from: heights)
        return try MipPyramid(heights).passes { base in Pass("vector_page_heights", bindings: Pass.bindings([base, picture]), library: .bundle(VectorScene.shaders)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension vector_page {
    public init(unit: Float, origin: SIMD3<Float> = .zero, space: vector_page_space = .drawing, tooth: shading_paper_tooth = .copy) {
        self.init(origin: packed_float3(origin), across: packed_float3(x: unit, y: 0, z: 0), down: packed_float3(x: 0, y: unit, z: 0), unit: unit, space: space, tooth: tooth)
    }

    func requireGeometry() throws(RenderingError) {
        try RenderingError.require(unit.isFinite && (space == .stroke ? unit > 0 : unit >= 0), .parameters)
        try RenderingError.require([origin, across, down].allSatisfy { SIMD3<Float>($0).isFinite }, .parameters)
    }
}
