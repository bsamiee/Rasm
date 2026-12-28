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
        let extent = bounds / bounds.min() * metersAcross
        let cell = max(extent.max(), depth) / Float(min(max(cells, 1), Int(simulation_most_side)))
        try RenderingError.require(cell.isFinite && cell > 0, .parameters)
        let size = SIMD3(extent, depth > 0 ? depth : cell)
        return Grid(size: size, cells: pointwiseMax(SIMD3<Int>(size / cell, rounding: .toNearestOrAwayFromZero), .one), space: self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SimulationSpace.Grid {
    internal var extent: [Int] { [cells.x, cells.y, cells.z] }

    internal var domain: simulation_domain {
        var domain = simulation_domain()
        domain.size = packed_float3(x: size.x, y: size.y, z: size.z)
        domain.lower = (space.across.lower, space.down.lower, space.inward.lower)
        domain.upper = (space.across.upper, space.down.upper, space.inward.upper)
        return domain
    }

    internal func volumes<Role: Hashable>(
        _ fields: [(role: Role, field: Field, format: MTLPixelFormat)], at step: SimulationStep, into graph: inout PassGraph
    ) throws(RenderingError) -> [Role: Pass.Plan.Resource?] {
        let targets = try fields.map { followed throws(RenderingError) in
            (role: followed.role, target: FieldTarget(followed.field, into: try graph.texture(descriptor(followed.format), label: "Effects.Simulation.Field")))
        }
        try graph.encode(Pass.fields(targets.map(\.target), over: FieldBox(size), time: step.time, shutter: step.seconds).passes)
        return Dictionary(uniqueKeysWithValues: targets.map { role, target in (role, .texture(target.texture)) })
    }

    internal func field(of pair: (before: any MTLTexture, after: any MTLTexture), share: Double, lanes: Range<Int>, unit: parameter_unit) -> Field {
        func shown(_ texture: any MTLTexture) -> Field {
            .picture(.texture(texture), extent: SIMD3(1, 1, size.z), across: space.across.wrap, down: space.down.wrap, through: space.inward.wrap, unit: unit, lanes: lanes)
        }
        return share < 1 ? shown(pair.before).combined(.over, with: shown(pair.after), share: Float(share)) : shown(pair.after)
    }

    private func descriptor(_ format: MTLPixelFormat) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat) = (.type3D, format)
        (descriptor.width, descriptor.height, descriptor.depth) = (cells.x, cells.y, cells.z)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
        return descriptor
    }
}
