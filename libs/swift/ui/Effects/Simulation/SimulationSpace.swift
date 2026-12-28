internal import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
public import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SimulationSpace: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Sides: Hashable, Sendable {
        public var lower: simulation_side = .closed
        public var upper: simulation_side = .closed

        public static let closed = Self()
        public static let open = Self(lower: .open, upper: .open)
        public static let periodic = Self(lower: .periodic, upper: .periodic)

        fileprivate var wrap: metal_wrap_mode_code { self == .periodic ? .periodic : .clamp }
    }

    internal struct Grid: Sendable {
        let size: SIMD3<Float>
        let cells: SIMD3<Int>
        fileprivate let space: SimulationSpace
    }

    public var metersAcross: Float = 1
    public var depth: Float = 0
    public var cells: Int = 256
    public var across: Sides = .closed
    public var down: Sides = .closed
    public var inward: Sides = .closed

    internal func grid(in frame: EffectFrame) throws(RenderingError) -> Grid {
        let bounds = SIMD2(Float(frame.bounds.width), Float(frame.bounds.height))
        let cell = metersAcross / Float(max(cells, 1))
        let size = SIMD3(bounds / bounds.min() * metersAcross, depth > 0 ? depth : cell)
        let counts = size / cell
        try RenderingError.require(cell > 0 && counts.max().isFinite, .parameters)
        try RenderingError.require(counts.max() < Float(simulation_most_side) + 0.5, .capacity(Int(min(counts.max(), 1e9)), limit: Int(simulation_most_side)))
        return Grid(size: size, cells: pointwiseMax(SIMD3<Int>(counts, rounding: .toNearestOrAwayFromZero), .one), space: self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SimulationSpace.Grid {
    internal func with(cells: SIMD3<Int>) -> Self { Self(size: size, cells: cells, space: space) }

    internal func laid(
        _ field: Field, cells: SIMD3<Int>, at step: SimulationStep, showing content: FieldPicture?, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> Field {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: cells.x, height: cells.y, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
        let picture = try graph.texture(descriptor, label: "Effects.Simulation.Laid")
        let side = SIMD2(size.x, size.y)
        let passes = try Pass.fields([FieldTarget(field, into: picture)], over: FieldBox(side), time: frame.context.looped(step).time, shutter: step.seconds, content: content) { made throws(RenderingError) in
            try graph.standing(for: made, in: textures, of: frame.at(step.time))
        }.passes
        try graph.encode(passes)
        return .picture(.texture(picture), at: field_placement(basis: .site, origin: .init(), turn: .init()), extent: SIMD3(side, 0))
    }

    internal var extent: [Int] { [cells.x, cells.y, cells.z] }

    internal var domain: simulation_domain {
        var domain = simulation_domain()
        domain.size = packed_float3(x: size.x, y: size.y, z: size.z)
        domain.lower = (space.across.lower, space.down.lower, space.inward.lower)
        domain.upper = (space.across.upper, space.down.upper, space.inward.upper)
        return domain
    }

    internal func volumes<Role: Hashable>(
        _ fields: [(role: Role, field: Field?, format: MTLPixelFormat)], at step: SimulationStep, showing content: FieldPicture?, of textures: EffectTextures, in frame: EffectFrame,
        into graph: inout PassGraph
    ) throws(RenderingError) -> [Role: Pass.Plan.Resource?] {
        let followed = fields.compactMap { role, field, format in field.map { field in (role: role, field: field, format: format) } }
        let targets = try followed.map { followed throws(RenderingError) in
            (role: followed.role, target: FieldTarget(followed.field, into: try graph.texture(descriptor(followed.format), label: "Effects.Simulation.Field")))
        }
        let passes = try Pass.fields(targets.map(\.target), over: FieldBox(size), time: frame.context.looped(step).time, shutter: step.seconds, content: content) { made throws(RenderingError) in
            try graph.standing(for: made, in: textures, of: frame.at(step.time))
        }.passes
        try graph.encode(passes)
        return Dictionary(uniqueKeysWithValues: targets.map { role, target in (role, .texture(target.texture)) })
    }

    internal func field(_ texture: any MTLTexture, lanes: Range<Int>, unit: parameter_unit, scale: Float = 1, offset: Float = 0, weight: Int? = nil, isStaggered: Bool = false) -> Field {
        .picture(
            .texture(texture), extent: SIMD3(1, 1, size.z), across: space.across.wrap, down: space.down.wrap, through: space.inward.wrap, unit: unit, scale: scale, offset: offset, lanes: lanes,
            weight: weight, isStaggered: isStaggered)
    }

    internal func field(
        of pair: (before: any MTLTexture, after: any MTLTexture), share: Double, lanes: Range<Int>, unit: parameter_unit, scale: Float = 1, offset: Float = 0
    ) -> Field {
        let after = field(pair.after, lanes: lanes, unit: unit, scale: scale, offset: offset)
        return share < 1 ? field(pair.before, lanes: lanes, unit: unit, scale: scale, offset: offset).combined(.over, with: after, share: Float(share)) : after
    }

    internal func descriptor(_ format: MTLPixelFormat, storage: MTLStorageMode = .private) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat) = (.type3D, format)
        (descriptor.width, descriptor.height, descriptor.depth) = (cells.x, cells.y, cells.z)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], storage)
        return descriptor
    }
}

extension EffectTextures {
    internal func content(for fields: [Field?], in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> FieldPicture? {
        switch (source, fields.contains { field in field?.readsContent == true }) {
        case (let source?, true): .texture(try graph.lightened(source, in: frame.context), holds: .color)
        case (nil, _), (_, false): nil
        }
    }
}

extension Field {
    internal func beside(_ second: Self?) -> Self {
        let first = combined(.product, with: .value(SIMD4(1, 0, 0, 0)), lanes: (.x, .each))
        return second.map { second in first.combined(.sum, with: second.combined(.product, with: .value(SIMD4(0, 1, 0, 0)), lanes: (.x, .each))) } ?? first
    }
}
