internal import CoreGraphics
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct SimulationSpace: Hashable, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Sides: Hashable, Sendable {
        public static let closed = Self()
        public static let open = Self(lower: .open, upper: .open)
        public static let periodic = Self(lower: .periodic, upper: .periodic)
        public static let floor = Self(lower: .open, upper: .closed)

        public var lower: simulation_side = .closed
        public var upper: simulation_side = .closed

        fileprivate var wrap: shading_texture_wrap { self == .periodic ? .periodic : .clamp }
    }

    public struct Grid: Sendable {
        public let size: SIMD3<Float>
        public let cells: SIMD3<Int>
        fileprivate let space: SimulationSpace

        public var spacing: SIMD3<Float> { size / SIMD3<Float>(cells) }
    }

    public var metersAcross: Float = 1
    public var depth: Float = 0
    public var cells: Int = 256
    public var across: Sides = .closed
    public var down: Sides = .closed
    public var inward: Sides = .closed

    var sides: [Sides] { [across, down, inward] }

    public func grid(in frame: EffectFrame, halving: Bool = false) throws(RenderingError) -> Grid {
        let bounds = frame.bounds.size.extent
        try RenderingError.require(cells > 0 && depth.isFinite && depth >= 0 && bounds.isFinite && bounds.min() > 0, .parameters)
        let cell = metersAcross / Float(cells)
        let size = SIMD3(bounds / bounds.min() * metersAcross, depth > 0 ? depth : cell)
        let counts = (size / cell).rounded(.toNearestOrAwayFromZero)
        try RenderingError.require(size.min() >= .leastNormalMagnitude && counts.isFinite && sides.allSatisfy { ($0.lower == .periodic) == ($0.upper == .periodic) }, .parameters)
        let side = Int(exactly: counts.max()) ?? Int.max
        try RenderingError.require(side <= Int(simulation_most_side), .capacity(side, limit: Int(simulation_most_side)))
        let grid = Grid(size: size, cells: pointwiseMax(SIMD3<Int>(counts), .one), space: self)
        return halving ? grid.with(cells: grid.domain.cells(near: cell)) : grid
    }
}

extension SimulationSpace.Grid {
    var extent: [Int] { [cells.x, cells.y, cells.z] }
    var counts: (UInt32, UInt32, UInt32) { (UInt32(cells.x), UInt32(cells.y), UInt32(cells.z)) }

    public var domain: simulation_domain {
        simulation_domain(
            origin: .init(), size: packed_float3(size), lower: (space.across.lower, space.down.lower, space.inward.lower), upper: (space.across.upper, space.down.upper, space.inward.upper))
    }

    func with(cells: SIMD3<Int>) -> Self { Self(size: size, cells: cells, space: space) }

    func evolve<Role: Hashable>(
        _ owner: Any.Type, as id: Int, of solver: ComputeEffectSession.Identity, by clock: SimulationClock, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph,
        raising initial: (role: Role, field: Field?, format: MTLPixelFormat), reading fields: [(role: Role, field: Field?, format: MTLPixelFormat)],
        begins: (SimulationStep) -> Bool = { $0.index == 0 }, plan: (SimulationStep, Pass.Plan.Stream, [Role: Pass.Plan.Resource?], Bool) -> Pass.Plan
    ) throws(RenderingError) -> Evolved<Pass.Plan.Stream> {
        let all = [initial] + fields
        let content = try textures.content(for: all.map(\.field), in: frame, into: &graph)
        return try textures.session.solver(owner, as: id, of: solver, in: &graph).evolve(
            owner, for: .init(space.sides), over: extent, clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.stream { stream in plan(.first, stream, [:], true) } },
            step: { stream, step, graph throws(RenderingError) in
                let start = begins(step)
                let supplied = try volumes(start ? all : fields, at: step, showing: content, of: textures, in: frame, into: &graph)
                return [.plan(plan(step, stream, supplied, start))]
            })
    }

    func volumes<Role: Hashable>(
        _ fields: [(role: Role, field: Field?, format: MTLPixelFormat)], at step: SimulationStep? = nil, showing content: FieldPicture? = nil, of textures: EffectTextures, in frame: EffectFrame,
        into graph: inout PassGraph
    ) throws(RenderingError) -> [Role: Pass.Plan.Resource?] {
        let followed = fields.lazy.compactMap { role, field, format in field.map { field in (role: role, field: field, format: format) } }
        let targets = try followed.map { followed throws(RenderingError) in
            (role: followed.role, target: FieldTarget(followed.field, into: try graph.texture(.volume(followed.format, of: cells), label: "Effects.Simulation.Field")))
        }
        try graph.write(targets.map(\.target), over: FieldBox(size), at: step, showing: content, of: textures, in: frame)
        return Dictionary(uniqueKeysWithValues: targets.lazy.map { role, target in (role, .texture(target.texture)) })
    }

    func field(_ texture: any MTLTexture, lanes: Range<Int>, unit: parameter_unit, scale: Float = 1, offset: Float = 0, weight: Int? = nil, isStaggered: Bool = false) -> Field {
        .picture(
            .texture(texture), extent: SIMD3(1, 1, size.z), across: space.across.wrap, down: space.down.wrap, through: space.inward.wrap, unit: unit, scale: scale, offset: offset, lanes: lanes,
            weight: weight, isStaggered: isStaggered)
    }

    func field(
        of pair: (before: any MTLTexture, after: any MTLTexture), share: Double, lanes: Range<Int>, unit: parameter_unit, scale: Float = 1, offset: Float = 0, weight: Int? = nil,
        isStaggered: Bool = false
    ) -> Field {
        func shown(_ texture: any MTLTexture) -> Field { field(texture, lanes: lanes, unit: unit, scale: scale, offset: offset, weight: weight, isStaggered: isStaggered) }
        return share < 1 ? shown(pair.before).combined(.over, with: shown(pair.after), share: Float(share)) : shown(pair.after)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension simulation_domain {
    func cells(near side: Float) -> SIMD3<Int> {
        var counts: [3 of UInt32] = .init(repeating: 0)
        withUnsafePointer(to: self) { domain in
            withUnsafeMutablePointer(to: &counts) { storage in
                unsafe storage.withMemoryRebound(to: UInt32.self, capacity: SIMD3<UInt32>.scalarCount) { cells in unsafe simulation_domain_cells_read(domain, side, cells) }
            }
        }
        return SIMD3(Int(counts[0]), Int(counts[1]), Int(counts[2]))
    }
}

extension MTLTextureDescriptor {
    static func volume(_ format: MTLPixelFormat, of cells: SIMD3<Int>, storage: MTLStorageMode = .private) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat) = (.type3D, format)
        (descriptor.width, descriptor.height, descriptor.depth) = (cells.x, cells.y, cells.z)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], storage)
        return descriptor
    }
}

extension EffectTextures {
    func inked(
        opacity: CGFloat = 1, in frame: EffectFrame, label: String, into graph: inout PassGraph, _ pigment: (_ ink: (EffectColor) -> Field, inout PassGraph) throws(RenderingError) -> Field
    ) throws(RenderingError) {
        let space = frame.context.working(for: destination)
        try lit(in: space.displayEncoding, of: frame, label: label, into: &graph) { light, picture, graph throws(RenderingError) in
            let paint = try pigment({ color in .value(frame.context.light(color.opacity(opacity), in: space)) }, &graph)
            try graph.write([FieldTarget(paint.covering(light), into: picture)], over: FieldBox(SIMD2(1, 1)), of: self, in: frame)
        }
    }

    func content(for fields: [Field?], in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> FieldPicture? {
        switch (source, fields.contains { field in field?.readsContent == true }) {
        case (let source?, true): .texture(try graph.lightened(source, in: frame.context), holds: .color)
        case (nil, _), (_, false): nil
        }
    }
}

extension Field {
    static func laid(_ picture: any MTLTexture, over size: SIMD2<Float>, from corner: SIMD2<Float> = .zero, scale: Float = 1, lanes: Range<Int> = 0..<4) -> Self {
        .picture(.texture(picture), at: field_placement(basis: .site, origin: packed_float3(SIMD3(corner, 0)), turn: .init()), extent: SIMD3(size, 0), scale: scale, lanes: lanes)
    }

    func covering(_ light: (any MTLTexture)?) -> Self {
        light.map { light in combined(.sum, with: .picture(.texture(light), sampling: .nearest).combined(.product, with: inverted, lanes: (.each, .w))) } ?? self
    }

    func beside(_ second: Self?) -> Self {
        let first = combined(.product, with: .value(SIMD4(1, 0, 0, 0)), lanes: (.x, .each))
        return second.map { second in first.combined(.sum, with: second.combined(.product, with: .value(SIMD4(0, 1, 0, 0)), lanes: (.x, .each))) } ?? first
    }
}
